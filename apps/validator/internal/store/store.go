// Package store answers the validator's lookups from Postgres through a connection pool, and
// opens the connection `validator migrate` uses.
package store

import (
	"context"
	"errors"
	"fmt"
	"net"
	"slices"
	"strings"
	"sync/atomic"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/levtovhaim/rarebit/apps/validator/internal/validate"
)

// connectTimeout bounds every new connection and every dial. pgx's defaults would allow
// 2 minutes per connection (and a pool keeps dialing after the request that asked for the
// connection gave up), and no limit at all for the dial behind the cancel request it sends
// when a connection breaks; that one holds the broken connection's pool slot for up to 15 s.
const connectTimeout = 2 * time.Second

// errBadURL replaces pgx's parse error, which quotes the URL with the password redacted only
// on a best-effort basis (pgconn.ParseConfigError). A fixed message can't leak it.
var errBadURL = errors.New("DATABASE_URL isn't a valid Postgres URL")

// Store implements validate.Store. It reads only the key set of one normalizer build, its own
// (content.Build.Key, ADR 0152).
type Store struct {
	pool       *pgxpool.Pool // lookups
	probe      probe         // readiness, outside the pool
	wantSchema int
	keyVersion string
	schemaOK   atomic.Bool  // the schema and a first load were seen; neither goes back
	latest     atomic.Value // string: the normalizer build of the latest load, as of the last check
	behind     atomic.Bool  // the latest load wrote another build's key set, as of the last check
	countedID  atomic.Int64 // the content load the word counts are from; 0 before the first count
	words      atomic.Pointer[map[string]int]
}

var _ validate.Store = (*Store)(nil)

// Open parses the URL and creates the pool. It doesn't connect: connections open on first
// use, so the process starts (and reports not ready) while the database is still coming up.
// wantSchema is the newest migration this binary knows; Ready fails while the schema is older.
// keyVersion is the key set the lookups read: this binary's build's.
func Open(ctx context.Context, url string, maxConns int32, wantSchema int, keyVersion string) (*Store, error) {
	cfg, err := pgxpool.ParseConfig(url)
	if err != nil {
		return nil, errBadURL
	}
	cfg.MaxConns = maxConns
	limitConnections(cfg.ConnConfig, "rarebit-validator")
	// Limits enforced by Postgres: when a request times out, pgx only closes its socket, and
	// without these the query would keep running (or keep waiting for a lock) on the server.
	cfg.ConnConfig.RuntimeParams["statement_timeout"] = "2500ms"
	cfg.ConnConfig.RuntimeParams["lock_timeout"] = "1s"
	// Compiling a query takes longer than running any of these: 0.7 s for the view voted_words, whose 200 words
	// take 0.02 s.
	cfg.ConnConfig.RuntimeParams["jit"] = "off"
	pool, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		return nil, fmt.Errorf("create the pool: %w", err)
	}
	probeCfg := cfg.ConnConfig.Copy()
	probeCfg.RuntimeParams["application_name"] = "rarebit-validator-probe"
	return &Store{pool: pool, probe: newProbe(probeCfg), wantSchema: wantSchema, keyVersion: keyVersion}, nil
}

func limitConnections(cfg *pgx.ConnConfig, name string) {
	cfg.ConnectTimeout = connectTimeout
	cfg.DialFunc = (&net.Dialer{Timeout: connectTimeout}).DialContext
	cfg.RuntimeParams["application_name"] = name
}

// Connect opens a single connection, for `validator migrate`. If the Job's pod or node vanishes
// without closing it, Postgres ends the session, and so frees the migration lock, within about
// 30 seconds instead of waiting for the operating system's keepalive (2 hours by default).
func Connect(ctx context.Context, url string) (*pgx.Conn, error) {
	cfg, err := pgx.ParseConfig(url)
	if err != nil {
		return nil, errBadURL
	}
	limitConnections(cfg, "rarebit-validator-migrate")
	params := cfg.RuntimeParams
	params["idle_session_timeout"] = "30s"
	params["idle_in_transaction_session_timeout"] = "30s"
	params["tcp_keepalives_idle"] = "10"
	params["tcp_keepalives_interval"] = "5"
	params["tcp_keepalives_count"] = "3"
	params["tcp_user_timeout"] = "30000" // milliseconds
	return pgx.ConnectConfig(ctx, cfg)
}

// User is the database role the pool connects as, from the URL (not the password).
func (s *Store) User() string {
	return s.pool.Config().ConnConfig.User
}

// Close waits for borrowed connections to come back, then closes them all.
func (s *Store) Close() {
	s.pool.Close()
	s.probe.close()
}

// Ready succeeds when Postgres answers on the probe connection, the schema is at least at this
// binary's newest migration, the word lists were loaded at least once, and the database holds
// this build's key set (a new image is ready only once its own migrate ran). Once the first two
// hold, later checks read which load wrote this build's set and which load is the latest
// (KeysBehind), and count the words per category when this build's set comes from a load they
// haven't counted yet (WordsLoaded).
func (s *Store) Ready(ctx context.Context) error {
	return s.probe.do(ctx, func(conn *pgx.Conn) error {
		if !s.schemaOK.Load() {
			var version int
			var loaded bool
			err := conn.QueryRow(ctx, `SELECT (SELECT coalesce(max(version), 0) FROM schema_migrations),
				EXISTS (SELECT 1 FROM content_loads)`).Scan(&version, &loaded)
			if err != nil {
				return err
			}
			if version < s.wantSchema {
				return fmt.Errorf("the schema is at migration %d and this binary needs %d: run `validator migrate`", version, s.wantSchema)
			}
			if !loaded {
				return errors.New("no word lists loaded yet: run `validator migrate`")
			}
			s.schemaOK.Store(true)
		}
		var latestID int64
		var latest string
		var ownID *int64 // NULL: no set for this build
		err := conn.QueryRow(ctx, `SELECT l.id, l.normalizer_version || '+unicode-' || l.unicode_version,
			(SELECT content_load_id FROM key_sets WHERE key_version = $1)
			FROM content_loads l ORDER BY l.id DESC LIMIT 1`, s.keyVersion).Scan(&latestID, &latest, &ownID)
		if err != nil {
			return err
		}
		if ownID == nil {
			return fmt.Errorf("no word-list keys for this build's normalizer (%s): run this image's `validator migrate`", s.keyVersion)
		}
		s.latest.Store(latest)
		s.behind.Store(*ownID != latestID)
		if *ownID != s.countedID.Load() {
			// Once per load per process: a few thousand rows on the index. A failed count leaves the
			// last one in place and doesn't fail readiness (it's a metric); the next check tries again.
			if words, err := countWords(ctx, conn, s.keyVersion); err == nil {
				s.words.Store(&words)
				s.countedID.Store(*ownID)
			}
		}
		return nil
	})
}

// countWords counts the entries of every live category in a key set; one with none counts 0.
func countWords(ctx context.Context, conn *pgx.Conn, keyVersion string) (map[string]int, error) {
	rows, err := conn.Query(ctx, `SELECT c.id, count(w.word) FROM categories c
		LEFT JOIN words w ON w.category_id = c.id AND w.key_version = $1
		WHERE c.retired_at IS NULL
		GROUP BY c.id`, keyVersion)
	if err != nil {
		return nil, err
	}
	type row struct {
		ID    string
		Words int
	}
	found, err := pgx.CollectRows(rows, pgx.RowToStructByPos[row])
	if err != nil {
		return nil, err
	}
	words := make(map[string]int, len(found))
	for _, r := range found {
		words[r.ID] = r.Words
	}
	return words, nil
}

// WordsLoaded is how many entries each live category has in this build's key set, as counted for the
// load that wrote it, or nil before the first count. The map is never changed once returned.
func (s *Store) WordsLoaded() map[string]int {
	if words := s.words.Load(); words != nil {
		return *words
	}
	return nil
}

// probe is the readiness check's own connection. It isn't a pool: a pool keeps a broken
// connection's slot until pgx finishes closing it, which can take 15 s against an unreachable
// server, and a one-slot pool would fail readiness for all that time. A probe drops a broken
// connection at once and dials a new one within the check's own deadline.
type probe struct {
	cfg  *pgx.ConnConfig
	turn chan struct{} // one check at a time: a pgx.Conn isn't safe for concurrent use
	conn *pgx.Conn
}

func newProbe(cfg *pgx.ConnConfig) probe {
	return probe{cfg: cfg, turn: make(chan struct{}, 1)}
}

func (p *probe) do(ctx context.Context, check func(*pgx.Conn) error) error {
	select {
	case p.turn <- struct{}{}:
	case <-ctx.Done():
		return ctx.Err()
	}
	defer func() { <-p.turn }()
	if p.conn == nil || p.conn.IsClosed() {
		conn, err := pgx.ConnectConfig(ctx, p.cfg.Copy())
		if err != nil {
			return err
		}
		p.conn = conn
	}
	err := check(p.conn)
	if p.conn.IsClosed() { // a timeout or a network error; pgx finishes closing it in the background
		p.conn = nil
	}
	return err
}

func (p *probe) close() {
	p.turn <- struct{}{}
	defer func() { <-p.turn }()
	if p.conn != nil {
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		defer cancel()
		_ = p.conn.Close(ctx)
		p.conn = nil
	}
}

// KeysBehind reports whether the latest content load wrote another build's key set, so this
// process serves its own build's set from an earlier load, and names the latest load's build; as
// of the last successful Ready (false and "" before one).
func (s *Store) KeysBehind() (behind bool, latest string) {
	latest, _ = s.latest.Load().(string)
	return s.behind.Load(), latest
}

// CategoryExists reports whether the category is loaded and not retired.
func (s *Store) CategoryExists(ctx context.Context, category string) (bool, error) {
	var ok bool
	err := s.pool.QueryRow(ctx, "SELECT EXISTS (SELECT 1 FROM categories WHERE id = $1 AND retired_at IS NULL)", category).Scan(&ok)
	return ok, err
}

// Categories returns the live categories that have at least one letter with MinLetterWords
// entries, each with those letters in alphabet order, sorted by id.
func (s *Store) Categories(ctx context.Context) ([]validate.Category, error) {
	rows, err := s.pool.Query(ctx, `SELECT c.id, c.name, c.kind, w.first_letter
		FROM categories c JOIN words w ON w.category_id = c.id AND w.key_version = $2
		WHERE c.retired_at IS NULL
		GROUP BY c.id, c.name, c.kind, w.first_letter
		HAVING count(*) >= $1
		ORDER BY c.id`, validate.MinLetterWords, s.keyVersion)
	if err != nil {
		return nil, err
	}
	type row struct{ ID, Name, Kind, Letter string }
	found, err := pgx.CollectRows(rows, pgx.RowToStructByPos[row])
	if err != nil {
		return nil, err
	}
	var out []validate.Category
	for _, r := range found {
		if len(out) == 0 || out[len(out)-1].ID != r.ID {
			out = append(out, validate.Category{ID: r.ID, Name: r.Name, Kind: r.Kind})
		}
		last := &out[len(out)-1]
		last.Letters = append(last.Letters, r.Letter)
	}
	for i := range out {
		slices.SortFunc(out[i].Letters, func(a, b string) int {
			return strings.Index(validate.Letters, a) - strings.Index(validate.Letters, b)
		})
	}
	return out, nil
}

// Entries are ordered by their bytes (COLLATE "C"), not by the database's collation: a tie between
// entries then goes to the same one in every environment, and to the one rarebit-cli picks. A
// linguistic collation such as glibc's en_US.utf8 skips spaces and punctuation, so it would put
// בנימין before בן עמי, while a database created with the C locale (CloudNativePG's default) puts
// them the other way.

// FindByKey returns the entry first in byte order whose normalized key equals key.
func (s *Store) FindByKey(ctx context.Context, category, key string) (string, bool, error) {
	return s.one(ctx, `SELECT word FROM words WHERE category_id = $1 AND key_version = $2 AND norm_key = $3 ORDER BY word COLLATE "C" LIMIT 1`,
		category, s.keyVersion, key)
}

// FindBySpellingKey returns the entry first in byte order whose spelling key equals spellingKey,
// with its stored key.
func (s *Store) FindBySpellingKey(ctx context.Context, category, spellingKey string) (validate.Candidate, bool, error) {
	var c validate.Candidate
	err := s.pool.QueryRow(ctx, `SELECT word, norm_key FROM words
		WHERE category_id = $1 AND key_version = $2 AND spelling_key = $3 ORDER BY word COLLATE "C" LIMIT 1`,
		category, s.keyVersion, spellingKey).Scan(&c.Word, &c.Key)
	if errors.Is(err, pgx.ErrNoRows) {
		return validate.Candidate{}, false, nil
	}
	return c, err == nil, err
}

// InRefused reports whether an entry of a category that category refuses (categories.refuses,
// ADR 0194) has this key or this spelling key ("" for none). Two lookups, one per index: an OR
// between the keys would read the refused category's whole list. A category that refuses nothing
// costs its own row.
func (s *Store) InRefused(ctx context.Context, category, key, spellingKey string) (bool, error) {
	var refused bool
	err := s.pool.QueryRow(ctx, `SELECT
		EXISTS (SELECT 1 FROM categories c CROSS JOIN LATERAL unnest(c.refuses) AS r(id)
			JOIN words w ON w.category_id = r.id AND w.key_version = $2 AND w.norm_key = $3
			WHERE c.id = $1)
		OR EXISTS (SELECT 1 FROM categories c CROSS JOIN LATERAL unnest(c.refuses) AS r(id)
			JOIN words w ON w.category_id = r.id AND w.key_version = $2 AND w.spelling_key = NULLIF($4::text, '')
			WHERE c.id = $1)`, category, s.keyVersion, key, spellingKey).Scan(&refused)
	return refused, err
}

// FuzzyCandidates returns up to limit entries that start with firstLetter and whose keys have
// minLen to maxLen letters, in byte order.
func (s *Store) FuzzyCandidates(ctx context.Context, category, firstLetter string, minLen, maxLen, limit int) ([]validate.Candidate, error) {
	rows, err := s.pool.Query(ctx, `SELECT word, norm_key FROM words
		WHERE category_id = $1 AND key_version = $2 AND first_letter = $3 AND key_letters BETWEEN $4 AND $5
		ORDER BY word COLLATE "C" LIMIT $6`, category, s.keyVersion, firstLetter, minLen, maxLen, limit)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowToStructByPos[validate.Candidate])
}

// RandomWords returns up to limit entries of a live category whose keys start with firstLetter,
// in a new random order on each call. Entries are unique per category (the primary key), and a
// (category, first letter) group is small (data/tools/check_data.py keeps it within the typo
// search's limit), so sorting the whole group by random() costs one short index scan.
func (s *Store) RandomWords(ctx context.Context, category, firstLetter string, limit int) ([]string, error) {
	rows, err := s.pool.Query(ctx, `SELECT w.word FROM words w JOIN categories c ON c.id = w.category_id
		WHERE w.category_id = $1 AND w.key_version = $2 AND w.first_letter = $3 AND c.retired_at IS NULL
		ORDER BY random() LIMIT $4`, category, s.keyVersion, firstLetter, limit)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowTo[string])
}

// AnswerCounts is this database's own name, and how many times each list word was answered in the last three
// months (UTC), up to yesterday: month ("2026-12") → category → the word's normalized key → count. Both come from migration 0004,
// whose view is all the reader role sees of the answers (ADR 0192).
func (s *Store) AnswerCounts(ctx context.Context) (string, map[string]map[string]map[string]int64, error) {
	var database string
	if err := s.pool.QueryRow(ctx, "SELECT id::text FROM database_id").Scan(&database); err != nil {
		return "", nil, err
	}
	rows, err := s.pool.Query(ctx, "SELECT month, category, answer_key, answers FROM recent_answer_counts")
	if err != nil {
		return "", nil, err
	}
	months := map[string]map[string]map[string]int64{}
	var month, category, key string
	var answers int64
	_, err = pgx.ForEachRow(rows, []any{&month, &category, &key, &answers}, func() error {
		if months[month] == nil {
			months[month] = map[string]map[string]int64{}
		}
		if months[month][category] == nil {
			months[month][category] = map[string]int64{}
		}
		months[month][category][key] = answers
		return nil
	})
	if err != nil {
		return "", nil, err
	}
	return database, months, nil
}

// VotedWords is the words players voted in and that aren't on their category's list, up to yesterday (UTC): category
// → the word as typed → how many games accepted it, 2 or more. What may be in it is the rule of migration 0006's
// view, all the reader role sees of what players typed (ADR 0195).
func (s *Store) VotedWords(ctx context.Context) (map[string]map[string]int64, error) {
	rows, err := s.pool.Query(ctx, "SELECT category, word, games FROM voted_words")
	if err != nil {
		return nil, err
	}
	words := map[string]map[string]int64{}
	var category, word string
	var games int64
	_, err = pgx.ForEachRow(rows, []any{&category, &word, &games}, func() error {
		if words[category] == nil {
			words[category] = map[string]int64{}
		}
		words[category][word] = games
		return nil
	})
	if err != nil {
		return nil, err
	}
	return words, nil
}

func (s *Store) one(ctx context.Context, sql string, args ...any) (string, bool, error) {
	var word string
	err := s.pool.QueryRow(ctx, sql, args...).Scan(&word)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", false, nil
	}
	return word, err == nil, err
}
