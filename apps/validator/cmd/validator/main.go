// Command validator checks game answers against the word lists in Postgres.
//
//	validator serve     the HTTP API (POST /v1/validate), the public counts of the answers
//	                    (/answer-counts.json) and words players voted in (/voted-words.json),
//	                    and the runtime endpoints
//	validator migrate   apply the schema migrations, then load data/categories into the database
//	validator version   print the version and exit
//	validator check-ready   exit 0 if the server on this host is ready (for health checks;
//	                        the image has no shell or curl)
//
// Settings come from environment variables (internal/config).
package main

import (
	"context"
	"fmt"
	"log/slog"
	"net"
	"os"
	"os/signal"
	"runtime"
	"runtime/debug"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/levtovhaim/rarebit/apps/validator/internal/config"
	"github.com/levtovhaim/rarebit/apps/validator/internal/content"
	"github.com/levtovhaim/rarebit/apps/validator/internal/hebrew"
	"github.com/levtovhaim/rarebit/apps/validator/internal/migrate"
	"github.com/levtovhaim/rarebit/apps/validator/internal/server"
	"github.com/levtovhaim/rarebit/apps/validator/internal/store"
	"github.com/levtovhaim/rarebit/apps/validator/internal/validate"
)

// version is the git SHA, set at build time: -ldflags "-X main.version=<sha7>".
var version string

const usage = "usage: validator serve|migrate|version|check-ready"

const (
	requestTimeout = 3 * time.Second
	readyTimeout   = time.Second
	migrateTimeout = 5 * time.Minute
	closeTimeout   = 3 * time.Second
	// roleWait bounds the wait for the reader role, out of migrateTimeout: CloudNativePG creates it within
	// seconds of the database accepting connections.
	roleWait = 2 * time.Minute
)

func main() {
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, usage)
		os.Exit(2)
	}
	switch os.Args[1] {
	case "version":
		fmt.Println(buildVersion())
		return
	case "check-ready": // needs only VALIDATOR_ADDR, not the database settings
		addr := os.Getenv("VALIDATOR_ADDR")
		if addr == "" {
			addr = config.DefaultAddr
		}
		if err := server.CheckReady(addr, 2*time.Second); err != nil {
			fmt.Fprintln(os.Stderr, "not ready:", err)
			os.Exit(1)
		}
		return
	}
	cfg, err := config.Load(os.Getenv)
	log := slog.New(slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{Level: cfg.LogLevel})).
		With("service", "validator", "version", buildVersion())
	if err != nil {
		log.Error("invalid configuration", "err", err)
		os.Exit(1)
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()

	switch os.Args[1] {
	case "serve":
		err = serve(ctx, stop, cfg, log)
	case "migrate":
		err = runMigrate(ctx, cfg, log)
	default:
		fmt.Fprintln(os.Stderr, usage)
		os.Exit(2)
	}
	if err != nil {
		log.Error(os.Args[1]+" failed", "err", err)
		os.Exit(1)
	}
}

func serve(ctx context.Context, stopSignals func(), cfg config.Config, log *slog.Logger) error {
	migrations, err := migrate.Embedded()
	if err != nil {
		return err
	}
	// Lookups read this build's key set only (ADR 0152).
	db, err := store.Open(ctx, cfg.DatabaseURL, cfg.DBMaxConns, len(migrations), content.ThisBuild().Key())
	if err != nil {
		return err
	}
	// The role it reads as: the read-only one in every environment (ADR 0155), never migrate's owner.
	log.Info("database pool", "db_user", db.User(), "max_conns", cfg.DBMaxConns)
	// After Run, in-flight requests are done with their connections. Closing the pool waits for
	// pgx to finish closing broken connections (up to 15 s against an unresponsive server), and
	// the process exits right after anyway, so don't let it eat the pod's grace period.
	defer func() {
		closed := make(chan struct{})
		go func() { db.Close(); close(closed) }()
		select {
		case <-closed:
		case <-time.After(closeTimeout):
			log.Warn("closing the database connections timed out", "timeout", closeTimeout.String())
		}
	}()

	api := server.New(server.Options{
		Validator:  validate.New(db, cfg.MaxAnswerRunes, cfg.FuzzyCandidates),
		Catalog:    db,
		Counts:     db,
		VotedWords: db,
		Ready:      db,
		Log:        log,
		Version: server.Version{
			Version: buildVersion(), Normalizer: hebrew.Version(), Unicode: hebrew.UnicodeVersion(), Go: runtime.Version(),
		},
		BodyLimit:         cfg.RequestBodyLimit,
		RequestTimeout:    requestTimeout,
		ReadyTimeout:      readyTimeout,
		ReadHeaderTimeout: cfg.ReadHeaderTimeout,
		MaxInFlight:       cfg.MaxInFlight,
	})
	ln, err := net.Listen("tcp", cfg.Addr)
	if err != nil {
		return err
	}
	return api.Run(ctx, ln, server.Drain{
		Delay:           cfg.DrainDelay,
		ShutdownTimeout: cfg.ShutdownTimeout,
		OnStart:         stopSignals, // a second SIGTERM or Ctrl-C now ends the process at once
	})
}

func runMigrate(ctx context.Context, cfg config.Config, log *slog.Logger) error {
	migrations, err := migrate.Embedded()
	if err != nil {
		return err
	}
	set, err := content.Read(cfg.DataDir) // check the files before touching the database
	if err != nil {
		return err
	}
	// Wait for the database first, outside the migration's own timeout: on a fresh cluster the Job starts
	// before Postgres exists, and a failed pod would spend one of the Job's retries on that.
	conn, err := store.ConnectWhenUp(ctx, cfg.DatabaseURL, cfg.MigrateDBWait, func(err error, next time.Duration) {
		log.Warn("the database doesn't accept connections yet; trying again", "err", err, "in", next.String())
	})
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(ctx, migrateTimeout)
	defer cancel()
	defer func() { // bounded even when ctx is done: a partitioned network must not hang the Job
		closeCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
		defer cancel()
		_ = conn.Close(closeCtx)
	}()

	for _, role := range []string{cfg.ReaderRole, cfg.IngestRole} {
		if role == "" {
			continue
		}
		err := migrate.WaitForRole(ctx, conn, role, roleWait, func(next time.Duration) {
			log.Warn("a role migrate grants doesn't exist yet; trying again", "role", role, "in", next.String())
		})
		if err != nil {
			return err
		}
	}

	unlock, err := migrate.Lock(ctx, conn)
	if err != nil {
		return err
	}
	defer unlock()
	applied, err := migrate.Up(ctx, conn, migrations, log)
	if err != nil {
		return err
	}
	// The role serve connects as reads every table the migrations made, and changes none (ADR 0155).
	if cfg.ReaderRole != "" {
		if err := migrate.GrantReader(ctx, conn, cfg.ReaderRole); err != nil {
			return fmt.Errorf("grant the reader role: %w", err)
		}
	}
	var load content.Result
	err = pgx.BeginFunc(ctx, conn, func(tx pgx.Tx) error {
		load, err = content.Apply(ctx, tx, set)
		return err
	})
	if err != nil {
		return fmt.Errorf("load the word lists: %w", err)
	}
	// The role the ingest service connects as inserts answers and nothing else (ADR 0177). After the word lists,
	// so a problem with it never holds up a content release; it still fails the run, loudly.
	if cfg.IngestRole != "" {
		if err := migrate.GrantWriter(ctx, conn, cfg.IngestRole); err != nil {
			return fmt.Errorf("grant the ingest role: %w", err)
		}
	}
	// The answers' monthly partitions, after the word lists and never fatal: ingest keeps them too, at start and
	// every hour, so a partition step that fails here (its lock held too long, say) never holds up a content
	// release.
	parts, err := migrate.MaintainPartitions(ctx, conn)
	if err != nil {
		log.Warn("keeping the answers' partitions failed; ingest keeps them too", "err", err)
	}
	log.Info("migrate done", "migrations_applied", applied, "content_changed", load.Changed, "reader_role", cfg.ReaderRole,
		"ingest_role", cfg.IngestRole, "answer_partitions_created", parts.Created, "answer_partitions_dropped", parts.Dropped,
		"key_version", content.ThisBuild().Key(), "key_sets_pruned", load.Pruned,
		"categories", len(set.Categories), "words", set.Words, "content_sha256", set.SHA256)
	return nil
}

// buildVersion is the SHA from -ldflags, else the one the Go toolchain recorded, else "unknown".
func buildVersion() string {
	if version != "" {
		return version
	}
	if info, ok := debug.ReadBuildInfo(); ok {
		var rev, dirty string
		for _, s := range info.Settings {
			switch s.Key {
			case "vcs.revision":
				rev = s.Value
			case "vcs.modified":
				if s.Value == "true" {
					dirty = "-dirty"
				}
			}
		}
		if len(rev) >= 7 {
			return rev[:7] + dirty
		}
	}
	return "unknown"
}
