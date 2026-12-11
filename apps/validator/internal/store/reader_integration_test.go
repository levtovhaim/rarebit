//go:build integration

package store_test

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"

	"github.com/levtovhaim/rarebit/apps/validator/internal/content"
	"github.com/levtovhaim/rarebit/apps/validator/internal/migrate"
	"github.com/levtovhaim/rarebit/apps/validator/internal/store"
	"github.com/levtovhaim/rarebit/apps/validator/internal/validate"
)

// role is a login role made for one test, dropped at its end (after its database: roles are cluster-wide).
type role struct{ name, password string }

func randomHex(n int) string {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

// newRole creates a login role named prefix_<random> with CREATE ROLE's extra options (SUPERUSER, say).
func newRole(t *testing.T, ctx context.Context, admin *pgx.Conn, prefix, options string) role {
	t.Helper()
	r := role{name: prefix + "_" + randomHex(4), password: randomHex(16)}
	if _, err := admin.Exec(ctx, "CREATE ROLE "+r.name+" LOGIN PASSWORD '"+r.password+"' "+options); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _, _ = admin.Exec(context.Background(), "DROP ROLE IF EXISTS "+r.name) })
	return r
}

// as is dbURL with r's login in place of the admin's.
func as(t *testing.T, dbURL string, r role) string {
	t.Helper()
	u, err := url.Parse(dbURL)
	if err != nil {
		t.Fatal(err)
	}
	u.User = url.UserPassword(r.name, r.password)
	return u.String()
}

// wantDenied fails unless err is Postgres's insufficient_privilege (42501).
func wantDenied(t *testing.T, what string, err error) {
	t.Helper()
	var pgErr *pgconn.PgError
	if !errors.As(err, &pgErr) || pgErr.Code != "42501" {
		t.Errorf("%s as the reader: err = %v, want permission denied (42501)", what, err)
	}
}

// TestReaderRole: the role serve connects as (ADR 0155) can read everything serve reads once migrate has
// granted it, and change nothing; a table a later migration adds is readable at once; a grant made by hand
// doesn't outlive the next migrate; and migrate refuses a reader role no grant can keep from writing.
func TestReaderRole(t *testing.T) {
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

	// As in each environment: the owner owns the database (CloudNativePG's initdb owner, app), the reader is
	// a plain login role (its managed role, validator).
	owner := newRole(t, ctx, admin, "it_owner", "")
	reader := newRole(t, ctx, admin, "it_reader", "")
	dbURL := freshDatabaseWith(t, ctx, " OWNER "+owner.name) // dropped before the roles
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

	db := openStore(t, ctx, as(t, dbURL, reader), 2, schemaVersion(t), content.ThisBuild())
	if db.User() != reader.name {
		t.Errorf("User() = %q, want %q", db.User(), reader.name)
	}
	// Before the grant: what a new pod sees when the database has the role but its migrate hasn't run yet.
	err = db.Ready(ctx)
	wantDenied(t, "Ready() before the grant", err)

	t.Run("waits for the role", func(t *testing.T) {
		if err := migrate.WaitForRole(ctx, ownerConn, reader.name, time.Second, func(time.Duration) {
			t.Error("waited for a role that exists")
		}); err != nil {
			t.Errorf("WaitForRole(existing role) = %v", err)
		}
		missing := "it_missing_" + randomHex(4)
		misses := 0
		err := migrate.WaitForRole(ctx, ownerConn, missing, 3*time.Second, func(time.Duration) { misses++ })
		if err == nil || !strings.Contains(err.Error(), "doesn't exist after 3s") || misses == 0 {
			t.Errorf("WaitForRole(missing role) = %v after %d misses, want a timeout after at least one", err, misses)
		}
		// A role the platform creates while migrate waits: found on the next look.
		late := "it_late_" + randomHex(4)
		t.Cleanup(func() { _, _ = admin.Exec(context.Background(), "DROP ROLE IF EXISTS "+late) })
		created := make(chan error, 1)
		go func() {
			time.Sleep(time.Second)
			_, err := admin.Exec(ctx, "CREATE ROLE "+late+" LOGIN")
			created <- err
		}()
		if err := migrate.WaitForRole(ctx, ownerConn, late, 30*time.Second, func(time.Duration) {}); err != nil {
			t.Errorf("WaitForRole(role created during the wait) = %v", err)
		}
		if err := <-created; err != nil {
			t.Fatal(err)
		}
	})

	if err := migrate.GrantReader(ctx, ownerConn, reader.name); err != nil {
		t.Fatalf("GrantReader: %v", err)
	}

	t.Run("reads what serve reads", func(t *testing.T) {
		if err := db.Ready(ctx); err != nil {
			t.Fatalf("Ready() after the grant: %v", err)
		}
		checkWordsLoaded(t, ctx, ownerConn, db, set)
		if cats, err := db.Categories(ctx); err != nil || len(cats) != len(set.Categories) {
			t.Errorf("Categories() = %d categories (%v), want %d", len(cats), err, len(set.Categories))
		}
		v := validate.New(db, 64, 500)
		for _, answer := range []string{"ישראל", "ארגנתינה", "אטלנטיס"} { // exact, fuzzy, unknown
			if _, err := v.Validate(ctx, "country", string([]rune(answer)[:1]), answer); err != nil {
				t.Errorf("Validate(%q) as the reader: %v", answer, err)
			}
		}
		if words, err := db.RandomWords(ctx, "country", "י", 3); err != nil || len(words) == 0 {
			t.Errorf("RandomWords() as the reader = %v (%v)", words, err)
		}
	})

	readerConn, err := pgx.Connect(ctx, as(t, dbURL, reader))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = readerConn.Close(context.Background()) })

	t.Run("changes nothing", func(t *testing.T) {
		for _, stmt := range []string{
			"INSERT INTO categories DEFAULT VALUES",
			"UPDATE words SET word = word WHERE false",
			"DELETE FROM content_loads WHERE false",
			"TRUNCATE key_sets",
			"INSERT INTO schema_migrations DEFAULT VALUES",
			"CREATE TABLE public.reader_table (i int)",
			"ALTER TABLE words ADD COLUMN extra int",
			"CREATE INDEX ON words (word)",
			"DROP TABLE content_loads",
		} {
			_, err := readerConn.Exec(ctx, stmt)
			wantDenied(t, stmt, err)
		}
	})

	t.Run("reads a table a later migration adds", func(t *testing.T) {
		if _, err := ownerConn.Exec(ctx, "CREATE TABLE later_table (i int); INSERT INTO later_table VALUES (1)"); err != nil {
			t.Fatal(err)
		}
		var n int
		if err := readerConn.QueryRow(ctx, "SELECT count(*) FROM later_table").Scan(&n); err != nil || n != 1 {
			t.Errorf("reading the new table as the reader: %d rows (%v), want 1", n, err)
		}
		_, err := readerConn.Exec(ctx, "INSERT INTO later_table VALUES (2)")
		wantDenied(t, "INSERT into the new table", err)
	})

	t.Run("a grant by hand goes at the next migrate", func(t *testing.T) {
		if _, err := ownerConn.Exec(ctx, "GRANT INSERT, DELETE ON words TO "+reader.name); err != nil {
			t.Fatal(err)
		}
		if _, err := readerConn.Exec(ctx, "DELETE FROM words WHERE false"); err != nil {
			t.Fatalf("the hand grant didn't take: %v", err)
		}
		if err := migrate.GrantReader(ctx, ownerConn, reader.name); err != nil {
			t.Fatalf("GrantReader again: %v", err)
		}
		_, err := readerConn.Exec(ctx, "DELETE FROM words WHERE false")
		wantDenied(t, "DELETE after the next grant", err)
	})

	t.Run("leaves tables it doesn't own alone", func(t *testing.T) {
		// A table made by hand as the superuser (a restore check, say): the owner can't grant on it, and the
		// grant mustn't fail for it.
		superConn, err := pgx.Connect(ctx, dbURL)
		if err != nil {
			t.Fatal(err)
		}
		defer superConn.Close(ctx)
		if _, err := superConn.Exec(ctx, "CREATE TABLE public.by_hand (i int)"); err != nil {
			t.Fatal(err)
		}
		if err := migrate.GrantReader(ctx, ownerConn, reader.name); err != nil {
			t.Fatalf("GrantReader with a table it doesn't own: %v", err)
		}
		_, err = readerConn.Exec(ctx, "SELECT * FROM by_hand")
		wantDenied(t, "SELECT from a table migrate doesn't own", err)
	})

	t.Run("refuses a reader that can write", func(t *testing.T) {
		member := newRole(t, ctx, admin, "it_member", "")
		setter := newRole(t, ctx, admin, "it_setter", "")
		writer := newRole(t, ctx, admin, "it_writer", "")
		super := newRole(t, ctx, admin, "it_super", "SUPERUSER")
		creator := newRole(t, ctx, admin, "it_creator", "CREATEDB")
		for _, stmt := range []string{
			"GRANT " + owner.name + " TO " + member.name,
			// No inherited privilege, so has_table_privilege sees none, but SET ROLE still makes it the owner.
			"GRANT " + owner.name + " TO " + setter.name + " WITH INHERIT FALSE",
			"GRANT pg_write_all_data TO " + writer.name,
		} {
			if _, err := admin.Exec(ctx, stmt); err != nil {
				t.Fatal(err)
			}
		}
		for _, c := range []struct{ name, role, want string }{
			{"the owner itself", owner.name, "serve needs a role of its own"},
			{"a member of the owner", member.name, "can still write"},
			{"a member of the owner without INHERIT", setter.name, "is a member of " + owner.name},
			{"a member of pg_write_all_data", writer.name, "can still write"},
			{"a superuser", super.name, "can still write"},
			{"a role with CREATEDB", creator.name, "has CREATEDB"},
		} {
			err := migrate.GrantReader(ctx, ownerConn, c.role)
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Errorf("GrantReader(%s) = %v, want an error with %q", c.name, err, c.want)
			}
		}
		// A column grant to every role: the reader's own grants can't take it back, so migrate refuses.
		if _, err := ownerConn.Exec(ctx, "GRANT UPDATE (word) ON words TO PUBLIC"); err != nil {
			t.Fatal(err)
		}
		err := migrate.GrantReader(ctx, ownerConn, reader.name)
		if _, rerr := ownerConn.Exec(ctx, "REVOKE UPDATE (word) ON words FROM PUBLIC"); rerr != nil {
			t.Fatal(rerr)
		}
		if err == nil || !strings.Contains(err.Error(), "can still write words") {
			t.Errorf("GrantReader with UPDATE (word) granted to PUBLIC = %v, want an error with %q", err, "can still write words")
		}
		// The refused runs changed nothing: the real reader still reads and still can't write.
		if err := db.Ready(ctx); err != nil {
			t.Errorf("Ready() after the refused grants: %v", err)
		}
		_, err = readerConn.Exec(ctx, "DELETE FROM words WHERE false")
		wantDenied(t, "DELETE after the refused grants", err)
	})
}
