//go:build integration

package main

// Ingest against a real Redis and a real Postgres (make ingest-integration starts both). Each test has its own
// database, made by the validator's migrations as migrate makes it, its own writer role, granted the way
// migrate grants it (ADR 0177), and its own stream, fed the game's events.

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"maps"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/testutil"
	"github.com/redis/go-redis/v9"
)

// set reports whether an environment variable is set to something other than off.
func set(name string) bool {
	switch strings.ToLower(strings.TrimSpace(os.Getenv(name))) {
	case "", "0", "false", "no":
		return false
	}
	return true
}

// TestMain fails a run that needs these tests and has no Redis or Postgres: CI (GitHub Actions sets CI) or make
// ingest-integration (RAREBIT_REQUIRE_INTEGRATION=1), so a renamed variable or target can't pass with every
// test skipped (ADR 0133). A local run without Docker skips them, and says so.
func TestMain(m *testing.M) {
	if os.Getenv("INGEST_TEST_DATABASE_URL") == "" || os.Getenv("INGEST_TEST_REDIS_URL") == "" {
		if set("CI") || set("RAREBIT_REQUIRE_INTEGRATION") {
			fmt.Fprintln(os.Stderr, "INGEST_TEST_DATABASE_URL or INGEST_TEST_REDIS_URL isn't set, and this run needs the integration tests (CI or RAREBIT_REQUIRE_INTEGRATION): run make ingest-integration")
			os.Exit(1)
		}
		fmt.Fprintln(os.Stderr, "\n*** SKIPPED: ingest's Redis and Postgres tests. INGEST_TEST_DATABASE_URL and INGEST_TEST_REDIS_URL aren't set; make ingest-integration runs them (Docker). ***")
	}
	os.Exit(m.Run())
}

func randomHex(t *testing.T, n int) string {
	t.Helper()
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		t.Fatal(err)
	}
	return hex.EncodeToString(b)
}

// as returns the URL with another user and database.
func as(t *testing.T, raw, user, password, db string) string {
	t.Helper()
	u, err := url.Parse(raw)
	if err != nil {
		t.Fatal(err)
	}
	if user != "" {
		u.User = url.UserPassword(user, password)
	}
	u.Path = "/" + db
	return u.String()
}

type env struct {
	t        *testing.T
	admin    *pgxpool.Pool // the superuser, in the test's database
	rdb      *redis.Client
	dbURL    string // the writer role's
	ownerURL string // the database owner's, as migrate has it
	writer   string // the writer role's name
	migrated string // the last migration applied, "0006"
	redisURL string
	stream   string
}

// newEnv has every migration applied; newEnvAt, those up to last ("0005"), as before an image that brings the next.
func newEnv(t *testing.T) *env {
	t.Helper()
	return newEnvAt(t, "9999")
}

func newEnvAt(t *testing.T, last string) *env {
	t.Helper()
	adminURL, redisURL := os.Getenv("INGEST_TEST_DATABASE_URL"), os.Getenv("INGEST_TEST_REDIS_URL")
	if adminURL == "" || redisURL == "" {
		t.Skip("INGEST_TEST_DATABASE_URL and INGEST_TEST_REDIS_URL aren't set")
	}
	ctx := context.Background()
	root, err := pgx.Connect(ctx, adminURL)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close(ctx)
	suffix := randomHex(t, 6)
	db, owner, writer := "ingest_"+suffix, "own_"+suffix, "w_"+suffix
	ownerPW, writerPW := randomHex(t, 16), randomHex(t, 16)
	for _, stmt := range []string{
		// The roles as each environment's Postgres has them (ADR 0155): the database's owner (migrate), and a
		// plain login role for ingest
		fmt.Sprintf("CREATE ROLE %s LOGIN PASSWORD '%s'", owner, ownerPW),
		fmt.Sprintf("CREATE DATABASE %s OWNER %s", db, owner),
		fmt.Sprintf("CREATE ROLE %s LOGIN PASSWORD '%s'", writer, writerPW),
	} {
		if _, err := root.Exec(ctx, stmt); err != nil {
			t.Fatal(err)
		}
	}
	t.Cleanup(func() {
		ctx := context.Background()
		c, err := pgx.Connect(ctx, adminURL)
		if err != nil {
			t.Error(err)
			return
		}
		defer c.Close(ctx)
		for _, stmt := range []string{"DROP DATABASE " + db + " WITH (FORCE)", "DROP ROLE " + writer, "DROP ROLE " + owner} {
			if _, err := c.Exec(ctx, stmt); err != nil {
				t.Error(err)
			}
		}
	})

	e := &env{t: t, dbURL: as(t, adminURL, writer, writerPW, db), ownerURL: as(t, adminURL, owner, ownerPW, db),
		writer: writer, redisURL: redisURL, stream: "test:" + suffix + ":answers"}
	e.migrate(last)

	e.admin, err = pgxpool.New(ctx, as(t, adminURL, "", "", db))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(e.admin.Close)
	opt, err := redis.ParseURL(redisURL)
	if err != nil {
		t.Fatal(err)
	}
	e.rdb = redis.NewClient(opt)
	t.Cleanup(func() {
		_ = e.rdb.Del(context.Background(), e.stream).Err()
		_ = e.rdb.Close()
	})
	return e
}

// migrate applies the validator's migrations that aren't applied yet, up to last, each in a transaction, as the
// database's owner, then grants the writer role and keeps the partitions: as migrate does on every run.
func (e *env) migrate(last string) {
	e.t.Helper()
	ctx := context.Background()
	own, err := pgx.Connect(ctx, e.ownerURL)
	if err != nil {
		e.t.Fatal(err)
	}
	defer own.Close(ctx)
	files, err := filepath.Glob("../validator/internal/migrate/migrations/*.sql")
	if err != nil || len(files) == 0 {
		e.t.Fatalf("no migrations found: %v", err)
	}
	slices.Sort(files)
	for _, f := range files {
		number, _, _ := strings.Cut(filepath.Base(f), "_")
		if number <= e.migrated || number > last {
			continue
		}
		sql, err := os.ReadFile(f)
		if err != nil {
			e.t.Fatal(err)
		}
		if err := pgx.BeginFunc(ctx, own, func(tx pgx.Tx) error {
			_, err := tx.Exec(ctx, string(sql))
			return err
		}); err != nil {
			e.t.Fatalf("%s: %v", filepath.Base(f), err)
		}
		e.migrated = number
	}
	for _, stmt := range []string{"SELECT ingest.grant_writer('" + e.writer + "')", "SELECT * FROM ingest.maintain_partitions()"} {
		if _, err := own.Exec(ctx, stmt); err != nil {
			e.t.Fatalf("%s: %v", stmt, err)
		}
	}
}

// consumer makes a consumer of the test's stream, as main does.
func (e *env) consumer(name string, claimIdle time.Duration) (*consumer, *metrics, *redisStream, *pgSink) {
	e.t.Helper()
	return e.consumerOn(e.redisURL, name, claimIdle, 100*time.Millisecond)
}

// consumerOn is consumer, reaching Redis at redisURL and waiting up to readBlock for new entries.
func (e *env) consumerOn(redisURL, name string, claimIdle, readBlock time.Duration) (*consumer, *metrics, *redisStream, *pgSink) {
	e.t.Helper()
	cfg := config{Stream: e.stream, Group: "ingest", Consumer: name, BatchSize: 10,
		ReadBlock: readBlock, ClaimIdle: claimIdle, MaintainEvery: time.Hour}
	rs, err := openRedis(redisURL, cfg)
	if err != nil {
		e.t.Fatal(err)
	}
	e.t.Cleanup(func() { _ = rs.close() })
	db, err := openPostgres(e.dbURL, discard())
	if err != nil {
		e.t.Fatal(err)
	}
	e.t.Cleanup(db.close)
	m := newMetrics(prometheus.NewRegistry())
	return newConsumer(cfg, rs, db, m, discard()), m, rs, db
}

type published struct{ answerID, at, streamID string }

// publish adds n of the game's answer events (its sample, with answer ids of their own and the time now) to the
// stream, as the game's XADD does; change, if any, edits event i first.
func (e *env) publish(n int, change func(i int, v map[string]any)) []published {
	e.t.Helper()
	var out []published
	for i := range n {
		v := maps.Clone(sample(e.t))
		v["answer_id"] = fmt.Sprintf("K7MPQ2:3:player-%s", randomHex(e.t, 8))
		v["at"] = time.Now().UTC().Format(time.RFC3339Nano)
		if change != nil {
			change(i, v)
		}
		id, err := e.rdb.XAdd(context.Background(), &redis.XAddArgs{Stream: e.stream, Values: v}).Result()
		if err != nil {
			e.t.Fatal(err)
		}
		out = append(out, published{answerID: v["answer_id"].(string), at: v["at"].(string), streamID: id})
	}
	return out
}

// group returns the group's lag and pending entries, or -1, -1 when there's no group.
func (e *env) group() (lag, pending int64) {
	e.t.Helper()
	groups, err := e.rdb.XInfoGroups(context.Background(), e.stream).Result()
	if err != nil {
		return -1, -1
	}
	for _, g := range groups {
		if g.Name == "ingest" {
			return g.Lag, g.Pending
		}
	}
	return -1, -1
}

func (e *env) rows() int {
	e.t.Helper()
	var n int
	if err := e.admin.QueryRow(context.Background(), "SELECT count(*) FROM ingest.answers").Scan(&n); err != nil {
		e.t.Fatal(err)
	}
	return n
}

func (e *env) waitFor(what string, cond func() bool) {
	e.t.Helper()
	deadline := time.Now().Add(20 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			e.t.Fatalf("after 20 s: %s", what)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func (e *env) allAcked() bool {
	lag, pending := e.group()
	return lag == 0 && pending == 0
}

// start runs c; the returned stop ends it (a drain) and waits until it returned.
func start(t *testing.T, c *consumer) (stop func()) {
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { defer close(done); c.run(ctx) }()
	return func() {
		cancel()
		select {
		case <-done:
		case <-time.After(20 * time.Second):
			t.Fatal("the consumer didn't stop")
		}
	}
}

// runUntilKilled runs c until something it calls ends its goroutine (runtime.Goexit), as a killed process
// stops: no deferred ack, no leaving the group.
func runUntilKilled(t *testing.T, c *consumer) {
	done := make(chan struct{})
	go func() { defer close(done); c.run(context.Background()) }()
	select {
	case <-done:
	case <-time.After(20 * time.Second):
		t.Fatal("the consumer wasn't killed")
	}
}

// dyingSink is a pod killed while its batch is on the way to Postgres: nothing is committed.
type dyingSink struct{ sink }

func (dyingSink) insert(context.Context, []row) (int, int, error) {
	runtime.Goexit()
	return 0, 0, nil
}

func count(m *metrics, result string) int {
	return int(testutil.ToFloat64(m.entries.WithLabelValues(result)))
}

func TestTheGamesEventsBecomeRows(t *testing.T) {
	e := newEnv(t)
	events := e.publish(5, func(i int, v map[string]any) {
		switch i {
		case 1:
			v["key"] = "~ישראל" // the game scored it with the filter's fallback: the validator was down
		case 2:
			v["verdict"], v["answer"], v["key"] = "blocked", "", ""
		case 3:
			v["key"] = "יש\x00ראל" // Postgres refuses a NUL in text (22021): the batch falls back to one row at a time
		case 4:
			v["verdict"], v["key"] = "invalid", "0521234567" // the player's own text, not Hebrew letters: no key kept
		}
	})
	e.publish(1, func(_ int, v map[string]any) { v["letter"] = "x" })
	e.publish(1, func(_ int, v map[string]any) { v["at"] = "2020-01-01T00:00:00Z" })
	c, m, _, _ := e.consumer("pod-a", time.Minute)
	stop := start(t, c)
	e.waitFor("every entry acked", e.allAcked)
	stop()

	if got := e.rows(); got != 4 {
		t.Fatalf("rows = %d, want 4", got)
	}
	for result, want := range map[string]int{resultStored: 4, resultMalformed: 1, resultOutOfWindow: 1, resultDuplicate: 0, resultRejected: 1} {
		if got := count(m, result); got != want {
			t.Errorf("%s = %d, want %d", result, got, want)
		}
	}
	wantKey := []string{"ישראל", "", "", "", ""}
	wantVerdict := []string{"valid", "valid", "blocked", "", "invalid"}
	for i, ev := range events {
		if i == 3 {
			continue // refused: no row, counted rejected
		}
		hash := sha256.Sum256([]byte(ev.answerID))
		var at time.Time
		var category, letter, key, verdict string
		err := e.admin.QueryRow(context.Background(),
			"SELECT answered_at, category, letter, answer_key, verdict FROM ingest.answers WHERE answer_hash = $1", hash[:]).
			Scan(&at, &category, &letter, &key, &verdict)
		if err != nil {
			t.Fatalf("event %d's row: %v", i, err)
		}
		sent, _ := time.Parse(time.RFC3339Nano, ev.at)
		if !at.Equal(sent.Truncate(time.Hour)) || category != "country" || letter != "י" || key != wantKey[i] || verdict != wantVerdict[i] {
			t.Errorf("event %d's row = %s %s %s %q %s", i, at, category, letter, key, verdict)
		}
	}
	// Nothing about the room, the player or the time past the hour can be kept: the table has no column for it
	var columns []string
	rows, err := e.admin.Query(context.Background(),
		"SELECT column_name FROM information_schema.columns WHERE table_schema = 'ingest' AND table_name = 'answers' ORDER BY ordinal_position")
	if err != nil {
		t.Fatal(err)
	}
	columns, err = pgx.CollectRows(rows, pgx.RowTo[string])
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{"answered_at", "answer_hash", "category", "letter", "answer_key", "verdict", "typed"}; !slices.Equal(columns, want) {
		t.Errorf("columns = %v, want %v", columns, want)
	}
	if typed := e.typed(); len(typed) != 0 {
		t.Errorf("typed answers kept: %v, want none: no room voted for one", typed)
	}
}

// typed is every answer kept as typed: category → words, sorted.
func (e *env) typed() map[string][]string {
	e.t.Helper()
	rows, err := e.admin.Query(context.Background(), "SELECT category, typed FROM ingest.answers WHERE typed IS NOT NULL ORDER BY 1, 2")
	if err != nil {
		e.t.Fatal(err)
	}
	out := map[string][]string{}
	var category, typed string
	if _, err := pgx.ForEachRow(rows, []any{&category, &typed}, func() error {
		out[category] = append(out[category], typed)
		return nil
	}); err != nil {
		e.t.Fatal(err)
	}
	return out
}

// A word a room voted in is kept as it was typed (ADR 0195), and the table itself holds the rule: a row that breaks
// it is refused, whoever writes it.
func TestTheTypedWordIsStored(t *testing.T) {
	e := newEnv(t)
	voted := []map[string]any{
		{"category": "city", "key": "כפרהימ", "answer": "כפר הים"},
		{"category": "object", "key": "ציפס", "answer": "צ'יפס"},
		{"category": "object", "key": "סנדוויצ", "answer": "סנדוויץ׳"},
		{"category": "object", "key": "0521234567", "answer": "052-1234567"},
		{"category": "famous", "key": "ישראלישראלי", "answer": "ישראל ישראלי"},
		{"category": "historical-figure", "key": "ישראלישראלי", "answer": "ישראל ישראלי"},
	}
	e.publish(len(voted), func(i int, v map[string]any) {
		v["verdict"] = "accepted"
		maps.Copy(v, voted[i])
	})
	e.publish(1, func(_ int, v map[string]any) { v["verdict"] = "rejected" })
	c, m, _, _ := e.consumer("pod-a", time.Minute)
	stop := start(t, c)
	e.waitFor("every entry acked", e.allAcked)
	stop()
	if got := count(m, resultStored); got != 7 || e.rows() != 7 {
		t.Fatalf("stored %d, rows %d; want 7: an answer whose text isn't kept is still an answer", got, e.rows())
	}
	want := map[string][]string{"city": {"כפר הים"}, "object": {"סנדוויץ׳", "צ'יפס"}}
	if got := e.typed(); !maps.EqualFunc(got, want, slices.Equal) {
		t.Errorf("typed = %v, want %v", got, want)
	}

	// The writer role, past ingest's own rule: Postgres refuses each
	for _, tt := range []struct{ name, category, key, verdict, typed string }{
		{"a valid answer", "object", "כפרהימ", "valid", "כפר הים"},
		{"a rejected answer", "object", "כפרהימ", "rejected", "כפר הים"},
		{"a well-known person", "famous", "כפרהימ", "accepted", "כפר הים"},
		{"a historical figure", "historical-figure", "כפרהימ", "accepted", "כפר הים"},
		{"another word's key", "object", "כפרהיממ", "accepted", "כפר הים"},
		{"digits", "object", "כפרהימ", "accepted", "כפר הים 2"},
		{"Latin letters", "object", "כפרהימ", "accepted", "כפר הים x"},
		{"two spaces", "object", "כפרהימ", "accepted", "כפר  הים"},
		{"a space at the end", "object", "כפרהימ", "accepted", "כפר הים "},
		{"a newline at the end", "object", "כפרהימ", "accepted", "כפר הים\n"},
		{"a right-to-left mark", "object", "כפרהימ", "accepted", "\u200fכפר הים"},
		{"one letter", "object", "א", "accepted", "א"},
		{"31 letters", "object", strings.Repeat("א", 31), "accepted", strings.Repeat("א", 31)},
		{"empty text", "object", "", "accepted", ""},
	} {
		err := e.insertAsWriter(tt.category, tt.key, tt.verdict, tt.typed)
		var pg *pgconn.PgError
		if !errors.As(err, &pg) || pg.Code != "23514" || pg.ConstraintName != "answers_typed_only_what_players_voted_in" {
			t.Errorf("%s: %v, want the check to refuse it", tt.name, err)
		}
	}
	if err := e.insertAsWriter("object", "כפרהימ", "accepted", "כפר הים"); err != nil {
		t.Errorf("the same row with nothing wrong in it: %v", err)
	}
}

// insertAsWriter writes one row past ingest's own code, with the writer role's login.
func (e *env) insertAsWriter(category, key, verdict, typed string) error {
	e.t.Helper()
	ctx := context.Background()
	conn, err := pgx.Connect(ctx, e.dbURL)
	if err != nil {
		e.t.Fatal(err)
	}
	defer conn.Close(ctx)
	hash := sha256.Sum256([]byte(randomHex(e.t, 8)))
	_, err = conn.Exec(ctx, insertSQL, []time.Time{time.Now().UTC().Truncate(time.Hour)}, [][]byte{hash[:]},
		[]string{category}, []string{"כ"}, []string{key}, []string{verdict}, []string{typed})
	return err
}

// A rollout in either order (ADR 0195). This ingest on a database from before migration 0006 isn't ready, says why,
// and reads nothing, so every entry is left to the pods before it; once migrate has run, it starts by itself. The
// ingest before it, on the new database, goes on writing rows, with no typed word.
func TestIngestBeforeItsMigration(t *testing.T) {
	e := newEnvAt(t, "0005")
	e.publish(3, func(_ int, v map[string]any) {
		v["verdict"], v["category"], v["key"], v["answer"] = "accepted", "city", "כפרהימ", "כפר הים"
	})
	ctx := context.Background()
	c, _, _, db := e.consumer("pod-new", time.Minute)
	if err := db.ready(ctx); err == nil || !strings.Contains(err.Error(), "has no column typed: has this version's migrate run?") {
		t.Fatalf("ready on the older table: %v", err)
	}
	stop := start(t, c)
	time.Sleep(time.Second) // the entries have been there all along: a consumer that reads takes them at once
	if lag, pending := e.group(); lag != 3 || pending != 0 {
		t.Fatalf("lag %d, pending %d; want 3 and 0: nothing read before migrate", lag, pending)
	}
	if err := c.ready(ctx); err == nil {
		t.Error("the consumer says it started")
	}
	e.migrate("0006")
	e.waitFor("every entry acked after migrate", e.allAcked)
	stop()
	if got := e.typed()["city"]; !slices.Equal(got, []string{"כפר הים", "כפר הים", "כפר הים"}) {
		t.Errorf("typed = %v, want the three words", got)
	}

	conn, err := pgx.Connect(ctx, e.dbURL)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close(ctx)
	hash := sha256.Sum256([]byte("an older ingest"))
	// The statement ingest had before migration 0006
	if _, err := conn.Exec(ctx, `INSERT INTO ingest.answers (answered_at, answer_hash, category, letter, answer_key, verdict)
		SELECT * FROM unnest($1::timestamptz[], $2::bytea[], $3::text[], $4::text[], $5::text[], $6::text[]) ON CONFLICT DO NOTHING`,
		[]time.Time{time.Now().UTC().Truncate(time.Hour)}, [][]byte{hash[:]}, []string{"city"}, []string{"כ"}, []string{"כפרהימ"}, []string{"accepted"}); err != nil {
		t.Fatalf("the older ingest on the new table: %v", err)
	}
	if e.rows() != 4 || len(e.typed()["city"]) != 3 {
		t.Errorf("%d rows, %d typed; want 4 and 3", e.rows(), len(e.typed()["city"]))
	}
}

// A pod killed mid-batch: another pod takes its entries over after CLAIM_IDLE, and every answer is stored once,
// whether the dead pod's commit happened or not.
func TestAKilledPodsBatch(t *testing.T) {
	for _, tt := range []struct {
		name        string
		afterCommit bool
	}{
		{"killed before the commit", false},
		{"killed after the commit, before the ack", true},
	} {
		t.Run(tt.name, func(t *testing.T) {
			e := newEnv(t)
			e.publish(5, nil)
			a, _, _, _ := e.consumer("pod-a", time.Minute)
			if tt.afterCommit {
				a.afterStore = runtime.Goexit
			} else {
				a.db = dyingSink{a.db}
			}
			runUntilKilled(t, a)
			stored := 0
			if tt.afterCommit {
				stored = 5
			}
			if _, pending := e.group(); pending != 5 || e.rows() != stored {
				t.Fatalf("after the kill: pending %d, rows %d; want 5 and %d", pending, e.rows(), stored)
			}

			b, m, _, _ := e.consumer("pod-b", 300*time.Millisecond)
			stop := start(t, b)
			e.waitFor("the dead pod's entries taken over and acked", e.allAcked)
			stop()
			if got := e.rows(); got != 5 {
				t.Fatalf("rows = %d, want 5: each answer once", got)
			}
			if count(m, resultStored) != 5-stored || count(m, resultDuplicate) != stored {
				t.Errorf("stored %d, duplicates %d; want %d and %d", count(m, resultStored), count(m, resultDuplicate), 5-stored, stored)
			}
			if got := testutil.ToFloat64(m.redelivered); got < 5 {
				t.Errorf("redelivered = %v, want 5", got)
			}
		})
	}
}

// A container restarted in its pod comes back under the same name: it stores its own unacked entries first,
// and an entry trimmed from the stream meanwhile is never stored, nor left pending. The claim pass at start drops
// it before the pod reads its own entries (XAUTOCLAIM takes a deleted entry out of the pending list whatever its
// idle time), and it counts as gone once.
func TestARestartedPodsOwnEntries(t *testing.T) {
	e := newEnv(t)
	events := e.publish(3, nil)
	a, _, _, _ := e.consumer("pod-a", time.Minute)
	a.db = dyingSink{a.db}
	runUntilKilled(t, a)
	if err := e.rdb.XDel(context.Background(), e.stream, events[0].streamID).Err(); err != nil {
		t.Fatal(err)
	}
	again, m, _, _ := e.consumer("pod-a", time.Minute)
	stop := start(t, again)
	e.waitFor("its own entries acked", e.allAcked)
	stop()
	if e.rows() != 2 || count(m, resultStored) != 2 || count(m, resultGone) != 1 {
		t.Fatalf("rows %d, stored %d, gone %d; want 2, 2 and 1", e.rows(), count(m, resultStored), count(m, resultGone))
	}
}

// Redis lost the stream (a restart without its data): the group is made again, and the events the game adds
// next are stored.
func TestTheStreamIsMadeAgain(t *testing.T) {
	e := newEnv(t)
	e.publish(2, nil)
	c, m, _, _ := e.consumer("pod-a", time.Minute)
	stop := start(t, c)
	defer stop()
	e.waitFor("the first events stored", func() bool { return e.rows() == 2 })
	if err := e.rdb.Del(context.Background(), e.stream).Err(); err != nil {
		t.Fatal(err)
	}
	e.publish(3, nil) // the game's XADD makes the stream again, with no group
	e.waitFor("the events after the loss stored", func() bool { return e.rows() == 5 })
	if got := testutil.ToFloat64(m.errors.WithLabelValues(opRead)); got < 1 {
		t.Errorf("read errors = %v, want the NOGROUP answer counted", got)
	}
}

// SIGTERM while a batch is being stored: the batch is still acked, then the pod leaves the group.
func TestTheDrainFinishesTheBatch(t *testing.T) {
	e := newEnv(t)
	e.publish(4, nil)
	c, _, _, _ := e.consumer("pod-a", time.Minute)
	ctx, cancel := context.WithCancel(context.Background())
	c.afterStore = cancel // the drain starts after the commit, before the ack
	done := make(chan struct{})
	go func() { defer close(done); c.run(ctx) }()
	select {
	case <-done:
	case <-time.After(20 * time.Second):
		t.Fatal("the consumer didn't stop")
	}
	if _, pending := e.group(); pending != 0 || e.rows() != 4 {
		t.Fatalf("pending %d, rows %d; want 0 and 4", pending, e.rows())
	}
	consumers, err := e.rdb.XInfoConsumers(context.Background(), e.stream, "ingest").Result()
	if err != nil {
		t.Fatal(err)
	}
	if len(consumers) != 0 {
		t.Fatalf("consumers = %+v, want none: a pod with nothing pending leaves", consumers)
	}
}

func TestReadiness(t *testing.T) {
	e := newEnv(t)
	ctx := context.Background()
	_, _, rs, db := e.consumer("pod-a", time.Minute)
	if err := db.ready(ctx); err != nil {
		t.Errorf("postgres: %v", err)
	}
	if err := rs.ready(ctx); err != nil {
		t.Errorf("redis: %v", err)
	}

	// A database migrate never ran on: the superuser's own
	plain, err := openPostgres(os.Getenv("INGEST_TEST_DATABASE_URL"), discard())
	if err != nil {
		t.Fatal(err)
	}
	defer plain.close()
	if err := plain.ready(ctx); err == nil || !strings.Contains(err.Error(), "has migrate run?") {
		t.Errorf("no table: %v", err)
	}

	// A role migrate didn't grant
	u, _ := url.Parse(e.dbURL)
	stranger, pw := "s_"+randomHex(t, 6), randomHex(t, 16)
	if _, err := e.admin.Exec(ctx, fmt.Sprintf("CREATE ROLE %s LOGIN PASSWORD '%s'", stranger, pw)); err != nil {
		t.Fatal(err)
	}
	defer func() { _, _ = e.admin.Exec(context.Background(), "DROP ROLE "+stranger) }()
	other, err := openPostgres(as(t, e.dbURL, stranger, pw, strings.TrimPrefix(u.Path, "/")), discard())
	if err != nil {
		t.Fatal(err)
	}
	defer other.close()
	if err := other.ready(ctx); err == nil || !strings.Contains(err.Error(), "has migrate granted it?") {
		t.Errorf("no grant: %v", err)
	}

	// Redis down
	down, err := openRedis("redis://127.0.0.1:1", config{Stream: e.stream, Group: "ingest", Consumer: "pod-a"})
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = down.close() }()
	if err := down.ready(ctx); err == nil {
		t.Error("a Redis that isn't there is ready")
	}
}

// A pod killed with entries pending, one of them trimmed from the stream before another pod takes them over:
// XAUTOCLAIM drops it from the pending list and returns its id apart, and it counts as gone. The other pod
// never reads the dead pod's own entries, so this is the takeover's path alone.
func TestATakenOverEntryTrimmedFirst(t *testing.T) {
	e := newEnv(t)
	events := e.publish(3, nil)
	a, _, _, _ := e.consumer("pod-a", time.Minute)
	a.db = dyingSink{a.db}
	runUntilKilled(t, a)
	if err := e.rdb.XDel(context.Background(), e.stream, events[0].streamID).Err(); err != nil {
		t.Fatal(err)
	}
	b, m, _, _ := e.consumer("pod-b", 300*time.Millisecond)
	stop := start(t, b)
	e.waitFor("the dead pod's entries taken over and acked", e.allAcked)
	stop()
	if e.rows() != 2 || count(m, resultStored) != 2 || count(m, resultGone) != 1 {
		t.Fatalf("rows %d, stored %d, gone %d; want 2, 2 and 1", e.rows(), count(m, resultStored), count(m, resultGone))
	}
}

// tcpProxy stands between a consumer and Redis, so a test can take Redis away from it and give it back. It keeps
// its listener the whole test: closed and opened again, its port could go to another connection meanwhile.
type tcpProxy struct {
	t      *testing.T
	target string
	addr   string
	ln     net.Listener
	mu     sync.Mutex
	down   bool // Redis away: a new connection is closed as soon as it's accepted
	conns  map[net.Conn]struct{}
}

func newTCPProxy(t *testing.T, target string) *tcpProxy {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	p := &tcpProxy{t: t, target: target, addr: ln.Addr().String(), ln: ln, conns: map[net.Conn]struct{}{}}
	go p.serve()
	t.Cleanup(func() {
		_ = ln.Close()
		p.cut()
	})
	return p
}

func (p *tcpProxy) serve() {
	for {
		c, err := p.ln.Accept()
		if err != nil {
			return // closed at the test's end
		}
		p.mu.Lock()
		down := p.down
		p.mu.Unlock()
		if down {
			_ = c.Close()
			continue
		}
		up, err := net.Dial("tcp", p.target)
		if err != nil {
			_ = c.Close()
			continue
		}
		p.mu.Lock()
		if p.down { // cut while this one was dialing: it goes too
			p.mu.Unlock()
			_ = c.Close()
			_ = up.Close()
			continue
		}
		p.conns[c], p.conns[up] = struct{}{}, struct{}{}
		p.mu.Unlock()
		pipe := func(dst, src net.Conn) {
			_, _ = io.Copy(dst, src)
			_ = dst.Close()
			_ = src.Close()
		}
		go pipe(up, c)
		go pipe(c, up)
	}
}

// cut closes every connection through the proxy and refuses new ones: Redis is gone for whoever used it.
func (p *tcpProxy) cut() {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.down = true
	for c := range p.conns {
		_ = c.Close()
	}
	clear(p.conns)
}

// restore lets connections through again.
func (p *tcpProxy) restore() {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.down = false
}

// url is redisURL with the proxy's address in place of Redis's.
func (p *tcpProxy) url(redisURL string) string {
	p.t.Helper()
	u, err := url.Parse(redisURL)
	if err != nil {
		p.t.Fatal(err)
	}
	u.Host = p.addr
	return u.String()
}

// Redis away for a while, then back: the pod reads, stores and acks what the game added meanwhile, with no
// restart. The Redis client fails calls at once after a few failed dials, until a dial gets through.
func TestRedisComesBack(t *testing.T) {
	e := newEnv(t)
	target, err := url.Parse(e.redisURL)
	if err != nil {
		t.Fatal(err)
	}
	p := newTCPProxy(t, target.Host)
	c, m, _, _ := e.consumerOn(p.url(e.redisURL), "pod-a", time.Minute, 100*time.Millisecond)
	stop := start(t, c)
	defer stop()
	e.publish(2, nil)
	e.waitFor("the first events stored", func() bool { return e.rows() == 2 })

	p.cut()
	e.publish(3, nil) // the game reaches Redis; ingest doesn't
	e.waitFor("the pod's reads failing", func() bool { return testutil.ToFloat64(m.errors.WithLabelValues(opRead)) >= 3 })
	if e.rows() != 2 {
		t.Fatalf("rows = %d while Redis is away, want 2", e.rows())
	}
	p.restore()
	e.waitFor("the events added while Redis was away stored and acked", func() bool { return e.rows() == 5 && e.allAcked() })
	if count(m, resultStored) != 5 {
		t.Fatalf("stored = %d, want 5", count(m, resultStored))
	}
}

// A drain that begins while the pod is blocked reading new entries waits that read out, whose deadline is its own:
// an entry it brings is stored and acked before the pod leaves the group, not left pending to a pod that's gone,
// and with nothing new the pod stops when the read's block ends. Either way within the read block and a call's
// timeout, the part of the drain's bound the read takes (ADR 0178).
func TestTheDrainDuringABlockingRead(t *testing.T) {
	const block = 2 * time.Second
	for _, tt := range []struct {
		name   string
		arrive bool // an entry is added after the drain began, during the read
	}{
		{"an entry arrives during the read", true},
		{"nothing arrives", false},
	} {
		t.Run(tt.name, func(t *testing.T) {
			e := newEnv(t)
			name := "pod-drain-idle"
			if tt.arrive {
				name = "pod-drain-arrive"
			}
			c, _, _, _ := e.consumerOn(e.redisURL, name, time.Minute, block)
			ctx, cancel := context.WithCancel(context.Background())
			done := make(chan struct{})
			go func() { defer close(done); c.run(ctx) }()
			e.waitFor("the pod blocked in XREADGROUP", func() bool {
				list, err := e.rdb.ClientList(context.Background()).Result()
				if err != nil {
					return false
				}
				for _, line := range strings.Split(list, "\n") {
					if strings.Contains(line, " name="+name+" ") && strings.Contains(line, " flags=b ") &&
						strings.Contains(line, " cmd=xreadgroup") {
						return true
					}
				}
				return false
			})
			began := time.Now()
			cancel()
			want := 0
			if tt.arrive {
				e.publish(1, nil)
				want = 1
			}
			select {
			case <-done:
			case <-time.After(block + callTimeout + 5*time.Second):
				t.Fatal("the consumer didn't stop")
			}
			if took := time.Since(began); took > block+callTimeout {
				t.Errorf("the drain took %s, want at most %s", took, block+callTimeout)
			}
			if _, pending := e.group(); pending != 0 || e.rows() != want {
				t.Fatalf("pending %d, rows %d; want 0 and %d", pending, e.rows(), want)
			}
			consumers, err := e.rdb.XInfoConsumers(context.Background(), e.stream, "ingest").Result()
			if err != nil {
				t.Fatal(err)
			}
			if len(consumers) != 0 {
				t.Fatalf("consumers = %+v, want none: a pod with nothing pending leaves", consumers)
			}
		})
	}
}
