package main

import (
	"context"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/levtovhaim/rarebit/apps/validator/internal/config"
)

var quiet = slog.New(slog.NewJSONHandler(io.Discard, nil))

// testConfig is a valid configuration whose database nothing listens for.
func testConfig(t *testing.T, env map[string]string) config.Config {
	t.Helper()
	all := map[string]string{"DATABASE_URL": "postgres://u:p@127.0.0.1:1/db?connect_timeout=1"}
	for k, v := range env {
		all[k] = v
	}
	cfg, err := config.Load(func(k string) string { return all[k] })
	if err != nil {
		t.Fatal(err)
	}
	return cfg
}

// migrate reads and checks every category file before it connects: a bad data directory fails at once,
// with no database to reach, instead of after VALIDATOR_MIGRATE_DB_WAIT.
func TestMigrateChecksTheFilesBeforeTheDatabase(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	broken := t.TempDir()
	if err := os.MkdirAll(filepath.Join(broken, "categories"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(broken, "categories", "animal.json"), []byte(`{"id": "animal"}`), 0o644); err != nil {
		t.Fatal(err)
	}
	tests := []struct{ name, dir, wantErr string }{
		{"a file that doesn't pass the checks", broken, "animal.json"},
		{"no category files", t.TempDir(), "no category files"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			cfg := testConfig(t, map[string]string{"VALIDATOR_DATA_DIR": tt.dir, "VALIDATOR_MIGRATE_DB_WAIT": "10m"})
			start := time.Now()
			err := runMigrate(ctx, cfg, quiet)
			if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
				t.Errorf("runMigrate() = %v, want an error about %q", err, tt.wantErr)
			}
			if took := time.Since(start); took > 3*time.Second {
				t.Errorf("runMigrate() took %s: it waited for the database before checking the files", took)
			}
		})
	}
}

// serve opens the store (which doesn't connect yet) and the API, then stops with the listen error
// when it can't take its address.
func TestServeReportsAnAddressItCantListenOn(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	cfg := testConfig(t, nil)
	cfg.Addr = "127.0.0.1:99999"
	if err := serve(ctx, func() {}, cfg, quiet); err == nil || !strings.Contains(err.Error(), "99999") {
		t.Errorf("serve() = %v, want the listen error", err)
	}
}

func TestBuildVersion(t *testing.T) {
	saved := version
	t.Cleanup(func() { version = saved })
	version = "abc1234"
	if got := buildVersion(); got != "abc1234" {
		t.Errorf("buildVersion() with -ldflags = %q, want abc1234", got)
	}
	version = ""
	// Without -ldflags: the toolchain's VCS stamp when it has one (go test usually doesn't), else unknown.
	if got := buildVersion(); got != "unknown" && !regexp.MustCompile(`^[0-9a-f]{7}(-dirty)?$`).MatchString(got) {
		t.Errorf("buildVersion() without -ldflags = %q, want a SHA7 or unknown", got)
	}
}
