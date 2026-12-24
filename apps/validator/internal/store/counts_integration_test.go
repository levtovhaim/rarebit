//go:build integration

package store_test

import (
	"context"
	"crypto/sha256"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/levtovhaim/rarebit/apps/validator/internal/content"
	"github.com/levtovhaim/rarebit/apps/validator/internal/migrate"
	"github.com/levtovhaim/rarebit/apps/validator/internal/store"
)

// TestAnswerCounts: what serve publishes of the answers (ADR 0192), read as the validator's own read-only role: valid
// answers of list words in the last three months, today left out, summed per month, category and word. A word that
// isn't on the list, a voted answer and an older month never show, whatever a row says, and the role still can't
// read a row.
func TestAnswerCounts(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	adminURL := os.Getenv("VALIDATOR_TEST_DATABASE_URL")
	if adminURL == "" {
		t.Skip("VALIDATOR_TEST_DATABASE_URL isn't set (run make validator-integration)")
	}
	admin, err := pgx.Connect(ctx, adminURL)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = admin.Close(context.Background()) })
	owner := newRole(t, ctx, admin, "it_owner", "")
	reader := newRole(t, ctx, admin, "it_reader", "")
	dbURL := freshDatabaseWith(t, ctx, " OWNER "+owner.name)
	ownerConn, err := store.Connect(ctx, as(t, dbURL, owner))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ownerConn.Close(context.Background()) })
	set, err := content.Read(filepath.Join("..", "..", "..", "..", "data"))
	if err != nil {
		t.Fatal(err)
	}
	migrateAndLoad(t, ctx, ownerConn, set)
	if _, err := migrate.MaintainPartitions(ctx, ownerConn); err != nil {
		t.Fatal(err)
	}
	if err := migrate.GrantReader(ctx, ownerConn, reader.name); err != nil {
		t.Fatal(err)
	}
	db := openStore(t, ctx, as(t, dbURL, reader), 2, schemaVersion(t), content.ThisBuild())

	name, months, err := db.AnswerCounts(ctx)
	if err != nil || len(name) != 36 || len(months) != 0 {
		t.Fatalf("AnswerCounts() with no answer = %q, %v, %v; want a name and no month", name, months, err)
	}

	now := time.Now().UTC()
	thisMonth := time.Date(now.Year(), now.Month(), 1, 0, 0, 0, 0, time.UTC)
	today := time.Date(now.Year(), now.Month(), now.Day(), 0, 0, 0, 0, time.UTC)
	yesterday := today.AddDate(0, 0, -1)
	// The partitions of two and three months ago: maintain_partitions makes last month's at the oldest.
	for back := 2; back <= 3; back++ {
		from := thisMonth.AddDate(0, -back, 0)
		if _, err := ownerConn.Exec(ctx, "CREATE TABLE ingest.answers_y"+from.Format("2006")+"m"+from.Format("01")+
			" PARTITION OF ingest.answers FOR VALUES FROM ('"+from.Format(time.RFC3339)+"') TO ('"+
			from.AddDate(0, 1, 0).Format(time.RFC3339)+"')"); err != nil {
			t.Fatal(err)
		}
	}
	added := 0
	want := map[string]map[string]map[string]int64{}
	add := func(at time.Time, category, letter, key, verdict string, times int) {
		t.Helper()
		for range times {
			added++
			h := sha256.Sum256([]byte(strconv.Itoa(added)))
			if _, err := ownerConn.Exec(ctx, `INSERT INTO ingest.answers (answered_at, answer_hash, category, letter, answer_key, verdict)
				VALUES ($1, $2, $3, $4, $5, $6)`, at, h[:], category, letter, key, verdict); err != nil {
				t.Fatal(err)
			}
		}
	}
	// counted adds valid answers, and expects them in their month (on the 1st, yesterday's is last month)
	counted := func(at time.Time, category, letter, key string, times int) {
		t.Helper()
		add(at, category, letter, key, "valid", times)
		month := at.Format("2006-01")
		if want[month] == nil {
			want[month] = map[string]map[string]int64{}
		}
		if want[month][category] == nil {
			want[month][category] = map[string]int64{}
		}
		want[month][category][key] += int64(times)
	}
	counted(yesterday, "country", "י", "ישראל", 2)
	counted(yesterday.Add(23*time.Hour), "country", "י", "ישראל", 1) // its last hour
	counted(yesterday, "city", "ח", "חיפה", 1)
	counted(thisMonth.Add(-time.Hour), "country", "י", "ישראל", 4)                        // the last hour of last month
	counted(thisMonth.AddDate(0, -2, 0), "country", "י", "ישראל", 5)                      // the first hour of the oldest month counted
	add(thisMonth.AddDate(0, -2, 0).Add(-time.Hour), "country", "י", "ישראל", "valid", 6) // an hour too old
	add(today, "country", "י", "ישראל", "valid", 7)                                       // today isn't over
	add(today.AddDate(0, 1, 0), "country", "י", "ישראל", "valid", 8)                      // a clock that runs ahead
	add(yesterday, "country", "ח", "חיפה", "valid", 1)                                    // a list word, but of another category
	add(yesterday, "country", "מ", "משהופרטי", "valid", 1)                                // no list has it
	add(yesterday, "country", "מ", "משהופרטי", "accepted", 1)                             // the room voted for it
	add(yesterday, "country", "י", "ישראל", "accepted", 1)
	add(yesterday, "country", "י", "", "invalid", 1)

	again, months, err := db.AnswerCounts(ctx)
	if err != nil || !reflect.DeepEqual(months, want) {
		t.Errorf("AnswerCounts() = %v (%v), want %v", months, err, want)
	}
	if again != name {
		t.Errorf("the database's name changed from %q to %q", name, again)
	}

	// migrate runs on every deploy: the name stays. Another database has its own.
	migrateAndLoad(t, ctx, ownerConn, set)
	if again, _, err := db.AnswerCounts(ctx); err != nil || again != name {
		t.Errorf("after another migrate the name is %q (%v), want %q", again, err, name)
	}
	if _, err := ownerConn.Exec(ctx, "INSERT INTO database_id (id) VALUES (gen_random_uuid())"); err == nil {
		t.Error("a second name for the same database was accepted")
	}

	readerConn, err := pgx.Connect(ctx, as(t, dbURL, reader))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = readerConn.Close(context.Background()) })
	for _, stmt := range []string{
		"SELECT count(*) FROM ingest.answers",
		"UPDATE database_id SET id = gen_random_uuid()",
		"DELETE FROM database_id",
	} {
		_, err := readerConn.Exec(ctx, stmt)
		wantDenied(t, stmt, err)
	}
}
