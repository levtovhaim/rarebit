package config

import (
	"log/slog"
	"strings"
	"testing"
	"time"
)

func env(m map[string]string) func(string) string { return func(k string) string { return m[k] } }

func TestLoadDefaults(t *testing.T) {
	c, err := Load(env(map[string]string{"DATABASE_URL": "postgres://x"}))
	if err != nil {
		t.Fatal(err)
	}
	if c.Addr != ":8080" || c.MaxAnswerRunes != 64 || c.DrainDelay != 5*time.Second || c.LogLevel != slog.LevelInfo ||
		c.MigrateDBWait != 10*time.Minute || c.MaxInFlight != 32 || c.DBMaxConns != 10 {
		t.Errorf("defaults wrong: %+v", c)
	}
}

func TestLoadRejects(t *testing.T) {
	tests := []struct {
		name    string
		env     map[string]string
		wantErr string
	}{
		{"missing database url", map[string]string{}, "DATABASE_URL is required"},
		{"malformed database url", map[string]string{"DATABASE_URL": "postgres://u:pw@host:notaport/db"}, "isn't a valid Postgres URL"},
		{"runes not a number", map[string]string{"DATABASE_URL": "postgres://x", "VALIDATOR_MAX_ANSWER_RUNES": "lots"}, "VALIDATOR_MAX_ANSWER_RUNES"},
		{"runes out of range", map[string]string{"DATABASE_URL": "postgres://x", "VALIDATOR_MAX_ANSWER_RUNES": "0"}, "from 1 to 256"},
		{"bad duration", map[string]string{"DATABASE_URL": "postgres://x", "VALIDATOR_DRAIN_DELAY": "soon"}, "VALIDATOR_DRAIN_DELAY"},
		{"shutdown too short", map[string]string{"DATABASE_URL": "postgres://x", "VALIDATOR_SHUTDOWN_TIMEOUT": "10ms"}, "VALIDATOR_SHUTDOWN_TIMEOUT"},
		{"bad log level", map[string]string{"DATABASE_URL": "postgres://x", "LOG_LEVEL": "loud"}, "LOG_LEVEL"},
		{"migrate wait too long", map[string]string{"DATABASE_URL": "postgres://x", "VALIDATOR_MIGRATE_DB_WAIT": "31m"}, "VALIDATOR_MIGRATE_DB_WAIT"},
		{"no requests at all", map[string]string{"DATABASE_URL": "postgres://x", "VALIDATOR_MAX_IN_FLIGHT": "0"}, "from 1 to 1000"},
		{"in flight not a number", map[string]string{"DATABASE_URL": "postgres://x", "VALIDATOR_MAX_IN_FLIGHT": "many"}, "VALIDATOR_MAX_IN_FLIGHT"},
		// Fewer requests than connections would shed load while connections sit idle.
		{"in flight below the pool", map[string]string{"DATABASE_URL": "postgres://x", "DB_MAX_CONNS": "20", "VALIDATOR_MAX_IN_FLIGHT": "10"}, "below DB_MAX_CONNS 20"},
		// The name goes into GRANT statements, which can't take it as a parameter: only names that need no quoting.
		{"reader role with a quote", map[string]string{"DATABASE_URL": "postgres://x", "VALIDATOR_READER_ROLE": `validator"; DROP TABLE words; --`}, "VALIDATOR_READER_ROLE"},
		{"reader role in capitals", map[string]string{"DATABASE_URL": "postgres://x", "VALIDATOR_READER_ROLE": "Validator"}, "lowercase Postgres role name"},
		{"reader role starting with a digit", map[string]string{"DATABASE_URL": "postgres://x", "VALIDATOR_READER_ROLE": "1reader"}, "VALIDATOR_READER_ROLE"},
		{"reader role too long", map[string]string{"DATABASE_URL": "postgres://x", "VALIDATOR_READER_ROLE": strings.Repeat("r", 64)}, "at most 63"},
		{"ingest role with a quote", map[string]string{"DATABASE_URL": "postgres://x", "VALIDATOR_INGEST_ROLE": `ingest"; DROP SCHEMA ingest; --`}, "VALIDATOR_INGEST_ROLE"},
		{"ingest role in capitals", map[string]string{"DATABASE_URL": "postgres://x", "VALIDATOR_INGEST_ROLE": "Ingest"}, "lowercase Postgres role name"},
		// One role for both services would let serve write, or ingest read the word lists.
		{"ingest role is the reader role", map[string]string{"DATABASE_URL": "postgres://x", "VALIDATOR_READER_ROLE": "app_user", "VALIDATOR_INGEST_ROLE": "app_user"}, "a role of its own"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := Load(env(tt.env))
			if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
				t.Errorf("Load() error = %v, want it to mention %q", err, tt.wantErr)
			}
		})
	}
}

func TestLoadReaderRole(t *testing.T) {
	for _, role := range []string{"", "validator", "_reader", strings.Repeat("r", 63), "reader_2"} {
		c, err := Load(env(map[string]string{"DATABASE_URL": "postgres://x", "VALIDATOR_READER_ROLE": role}))
		if err != nil || c.ReaderRole != role {
			t.Errorf("VALIDATOR_READER_ROLE %q: got %q, %v", role, c.ReaderRole, err)
		}
	}
}

func TestLoadIngestRole(t *testing.T) {
	for _, role := range []string{"", "ingest", "_writer", strings.Repeat("w", 63)} {
		c, err := Load(env(map[string]string{"DATABASE_URL": "postgres://x", "VALIDATOR_READER_ROLE": "validator", "VALIDATOR_INGEST_ROLE": role}))
		if err != nil || c.IngestRole != role {
			t.Errorf("VALIDATOR_INGEST_ROLE %q: got %q, %v", role, c.IngestRole, err)
		}
	}
}

func TestLoadDoesNotEchoTheDatabasePassword(t *testing.T) {
	_, err := Load(env(map[string]string{"DATABASE_URL": "postgres://u:s3cret-pw@host:notaport/db"}))
	if err == nil || strings.Contains(err.Error(), "s3cret-pw") {
		t.Errorf("Load() error = %v, want an error without the password", err)
	}
}

func TestLoadReportsEveryProblemAtOnce(t *testing.T) {
	_, err := Load(env(map[string]string{"LOG_LEVEL": "loud", "DB_MAX_CONNS": "0"}))
	for _, want := range []string{"DATABASE_URL", "LOG_LEVEL", "DB_MAX_CONNS"} {
		if err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("error %v doesn't mention %s", err, want)
		}
	}
}
