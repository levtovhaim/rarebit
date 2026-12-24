package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"strings"
	"time"

	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

// connectTimeout bounds every new connection and every dial, the one behind pgx's cancel request included:
// pgx's defaults allow 2 minutes per connection, and none at all for that dial (as in the validator).
const connectTimeout = 2 * time.Second

// sink is where the rows go: Postgres (pgSink), or a fake in the unit tests.
type sink interface {
	// maintain keeps the monthly partitions and returns the range of times they cover.
	maintain(ctx context.Context) (window, error)
	// insert stores the rows that aren't there yet, in one transaction. It returns how many it stored and how
	// many Postgres refused for what they hold (counted, never retried); an error means none is known stored.
	insert(ctx context.Context, rows []row) (stored, rejected int, err error)
	// ready checks ingest may insert: Postgres answers, and migrate has made the table and granted this role.
	ready(ctx context.Context) error
}

type pgSink struct {
	pool  *pgxpool.Pool // the batches and the partitions
	probe *pgxpool.Pool // readiness only, so a stuck batch never makes the pod look down, or the reverse
	log   *slog.Logger
}

// openPostgres parses the URL and makes the pools. It doesn't connect: connections open on first use, so the
// process starts (and reports not ready) while Postgres is still coming up.
func openPostgres(url string, log *slog.Logger) (*pgSink, error) {
	cfg, err := pgxpool.ParseConfig(url)
	if err != nil {
		return nil, errors.New("DATABASE_URL isn't a valid Postgres URL") // pgx's error may quote it
	}
	cfg.MaxConns = 2 // one batch at a time, and maintain_partitions
	cc := cfg.ConnConfig
	cc.ConnectTimeout = connectTimeout
	cc.DialFunc = (&net.Dialer{Timeout: connectTimeout, KeepAlive: 15 * time.Second}).DialContext
	cc.RuntimeParams["application_name"] = "rarebit-ingest"
	// Limits Postgres enforces: when a call times out, pgx only closes its socket, and without these the
	// statement would keep running, or keep waiting for a lock, on the server.
	cc.RuntimeParams["statement_timeout"] = "8s"
	cc.RuntimeParams["lock_timeout"] = "5s"
	cc.RuntimeParams["idle_in_transaction_session_timeout"] = "30s"
	// A connection whose pod or node vanished is ended by Postgres within about 30 s.
	cc.RuntimeParams["tcp_keepalives_idle"] = "10"
	cc.RuntimeParams["tcp_keepalives_interval"] = "5"
	cc.RuntimeParams["tcp_keepalives_count"] = "3"
	cc.RuntimeParams["tcp_user_timeout"] = "30000"
	pool, err := pgxpool.NewWithConfig(context.Background(), cfg)
	if err != nil {
		return nil, fmt.Errorf("create the pool: %w", err)
	}
	probeCfg := cfg.Copy()
	probeCfg.MaxConns = 1
	probeCfg.ConnConfig.RuntimeParams["application_name"] = "rarebit-ingest-probe"
	probeCfg.ConnConfig.RuntimeParams["statement_timeout"] = "1s"
	probe, err := pgxpool.NewWithConfig(context.Background(), probeCfg)
	if err != nil {
		pool.Close()
		return nil, fmt.Errorf("create the probe's pool: %w", err)
	}
	return &pgSink{pool: pool, probe: probe, log: log}, nil
}

func (s *pgSink) close() {
	s.pool.Close()
	s.probe.Close()
}

func (s *pgSink) maintain(ctx context.Context) (window, error) {
	var w window
	var created, dropped int
	err := s.pool.QueryRow(ctx, "SELECT window_from, window_to, created, dropped FROM ingest.maintain_partitions()").
		Scan(&w.From, &w.To, &created, &dropped)
	if err != nil {
		return window{}, err
	}
	if created > 0 || dropped > 0 {
		s.log.Info("answer partitions kept", "created", created, "dropped", dropped,
			"window_from", w.From.UTC().Format(time.DateOnly), "window_to", w.To.UTC().Format(time.DateOnly))
	}
	return w, nil
}

// insertSQL stores rows given as one array per column; ON CONFLICT DO NOTHING skips a row whose answer is
// already there (the primary key), so an entry read twice is stored once. It needs no privilege but INSERT.
const insertSQL = `INSERT INTO ingest.answers (answered_at, answer_hash, category, letter, answer_key, verdict, typed)
SELECT * FROM unnest($1::timestamptz[], $2::bytea[], $3::text[], $4::text[], $5::text[], $6::text[], $7::text[])
ON CONFLICT DO NOTHING`

func (s *pgSink) insert(ctx context.Context, rows []row) (stored, rejected int, err error) {
	n, err := s.insertRows(ctx, rows)
	if !refused(err) {
		return n, 0, err
	}
	// Postgres refused something in the batch: one row at a time, to store all the others.
	for _, r := range rows {
		n, err := s.insertRows(ctx, []row{r})
		switch {
		case err == nil:
			stored += n
		case refused(err):
			s.logRefused(err)
			rejected++
		default:
			return 0, 0, err // the rows stored so far are duplicates when the batch comes again
		}
	}
	return stored, rejected, nil
}

func (s *pgSink) insertRows(ctx context.Context, rows []row) (int, error) {
	at := make([]time.Time, len(rows))
	hash := make([][]byte, len(rows))
	category := make([]string, len(rows))
	letter := make([]string, len(rows))
	key := make([]string, len(rows))
	verdict := make([]string, len(rows))
	typed := make([]*string, len(rows)) // nil is NULL: no word kept
	for i, r := range rows {
		at[i], hash[i], category[i], letter[i], key[i], verdict[i] = r.At, r.Hash, r.Category, r.Letter, r.Key, r.Verdict
		if r.Typed != "" {
			typed[i] = &r.Typed
		}
	}
	tag, err := s.pool.Exec(ctx, insertSQL, at, hash, category, letter, key, verdict, typed)
	if err != nil {
		return 0, err
	}
	return int(tag.RowsAffected()), nil
}

// refused is true for an error about what a row holds (SQLSTATE classes 22, data, and 23, a constraint),
// which sending it again can't fix. Every other error (connection, timeout, privilege) is retried.
func refused(err error) bool {
	var pg *pgconn.PgError
	return errors.As(err, &pg) && (strings.HasPrefix(pg.Code, "22") || strings.HasPrefix(pg.Code, "23"))
}

// logRefused names the code and the constraint, never pgx's detail, which quotes the row.
func (s *pgSink) logRefused(err error) {
	var pg *pgconn.PgError
	errors.As(err, &pg)
	s.log.Warn("Postgres refused an answer's row", "sqlstate", pg.Code, "constraint", pg.ConstraintName)
}

func (s *pgSink) ready(ctx context.Context) error {
	var ok bool
	// The column typed is the last one insertSQL names (migration 0006): a database without it can't take a row.
	err := s.probe.QueryRow(ctx,
		"SELECT has_table_privilege('ingest.answers', 'INSERT') AND has_column_privilege('ingest.answers', 'typed', 'INSERT')").Scan(&ok)
	if err != nil {
		var pg *pgconn.PgError
		if errors.As(err, &pg) {
			switch pg.Code {
			case "3F000", "42P01": // no schema ingest, no table
				return errors.New("ingest.answers doesn't exist: has migrate run?")
			case "42703": // the table is from before this image
				return errors.New("ingest.answers has no column typed: has this version's migrate run?")
			case "42501": // no USAGE on the schema: no grant at all
				return errors.New("this role can't use the schema ingest: has migrate granted it?")
			}
		}
		return err
	}
	if !ok {
		return errors.New("this role can't insert into ingest.answers: has migrate granted it?")
	}
	return nil
}

var _ sink = (*pgSink)(nil)
