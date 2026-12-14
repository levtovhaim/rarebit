//go:build integration

package store_test

import (
	"context"
	"crypto/sha256"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/levtovhaim/rarebit/apps/validator/internal/content"
	"github.com/levtovhaim/rarebit/apps/validator/internal/migrate"
	"github.com/levtovhaim/rarebit/apps/validator/internal/store"
)

// TestIngestWriterRole: the role the ingest service connects as (ADR 0177) may insert answers, once each, and call
// maintain_partitions, after migrate has granted it; it can't read, change or delete a row, touch a partition or
// make a table; a grant made by hand goes at the next migrate; migrate refuses a writer no grant can hold back;
// and the validator's own read-only role can't read the answers.
func TestIngestWriterRole(t *testing.T) {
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
	writer := newRole(t, ctx, admin, "it_ingest", "")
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

	writerConn, err := pgx.Connect(ctx, as(t, dbURL, writer))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = writerConn.Close(context.Background()) })

	// Before the grant: what a new ingest pod sees when migrate hasn't run with the role yet.
	_, err = writerConn.Exec(ctx, "SELECT * FROM ingest.maintain_partitions()")
	wantDenied(t, "maintain_partitions before the grant", err)

	parts, err := migrate.MaintainPartitions(ctx, ownerConn)
	if err != nil {
		t.Fatalf("MaintainPartitions: %v", err)
	}
	thisMonth := time.Date(time.Now().UTC().Year(), time.Now().UTC().Month(), 1, 0, 0, 0, 0, time.UTC)
	if !parts.From.Equal(thisMonth.AddDate(0, -1, 0)) || !parts.To.Equal(thisMonth.AddDate(0, 3, 0)) || parts.Created != 4 {
		t.Errorf("MaintainPartitions = %+v, want from %s to %s with 4 created", parts, thisMonth.AddDate(0, -1, 0), thisMonth.AddDate(0, 3, 0))
	}
	if again, err := migrate.MaintainPartitions(ctx, ownerConn); err != nil || again.Created != 0 || again.Dropped != 0 {
		t.Errorf("MaintainPartitions again = %+v, %v; want nothing to do", again, err)
	}

	if err := migrate.GrantWriter(ctx, ownerConn, writer.name); err != nil {
		t.Fatalf("GrantWriter: %v", err)
	}

	hour := time.Now().UTC().Truncate(time.Hour)
	insert := func(conn *pgx.Conn, id string) (int64, error) {
		h := sha256.Sum256([]byte(id))
		tag, err := conn.Exec(ctx, `INSERT INTO ingest.answers (answered_at, answer_hash, category, letter, answer_key, verdict)
			VALUES ($1, $2, 'country', 'י', 'ישראל', 'valid') ON CONFLICT DO NOTHING`, hour, h[:])
		return tag.RowsAffected(), err
	}

	t.Run("inserts each answer once", func(t *testing.T) {
		if n, err := insert(writerConn, "ABCDEF:1:one"); err != nil || n != 1 {
			t.Fatalf("first insert as the writer: %d rows, %v", n, err)
		}
		if n, err := insert(writerConn, "ABCDEF:1:one"); err != nil || n != 0 {
			t.Errorf("the same answer again: %d rows, %v; want 0 and no error", n, err)
		}
		if _, err := writerConn.Exec(ctx, "SELECT * FROM ingest.maintain_partitions()"); err != nil {
			t.Errorf("maintain_partitions as the writer: %v", err)
		}
	})

	t.Run("does nothing else", func(t *testing.T) {
		partition := "ingest.answers_y" + hour.Format("2006") + "m" + hour.Format("01")
		for _, stmt := range []string{
			"SELECT count(*) FROM ingest.answers",
			"UPDATE ingest.answers SET verdict = 'valid' WHERE false",
			"DELETE FROM ingest.answers WHERE false",
			"TRUNCATE ingest.answers",
			"INSERT INTO " + partition + " SELECT * FROM ingest.answers WHERE false",
			"SELECT count(*) FROM " + partition,
			"DROP TABLE " + partition,
			"CREATE TABLE ingest.extra (i int)",
			"CREATE TABLE public.extra (i int)",
			"ALTER TABLE ingest.answers ADD COLUMN player text",
			"SELECT ingest.grant_writer('" + writer.name + "')",
			"SELECT count(*) FROM words",
		} {
			_, err := writerConn.Exec(ctx, stmt)
			wantDenied(t, stmt, err)
		}
	})

	t.Run("the validator's reader can't read answers", func(t *testing.T) {
		if err := migrate.GrantReader(ctx, ownerConn, reader.name); err != nil {
			t.Fatal(err)
		}
		readerConn, err := pgx.Connect(ctx, as(t, dbURL, reader))
		if err != nil {
			t.Fatal(err)
		}
		defer readerConn.Close(ctx)
		_, err = readerConn.Exec(ctx, "SELECT count(*) FROM ingest.answers")
		wantDenied(t, "SELECT from ingest.answers as the validator's reader", err)
	})

	t.Run("a grant by hand goes at the next migrate", func(t *testing.T) {
		if _, err := ownerConn.Exec(ctx, "GRANT SELECT, DELETE ON ingest.answers TO "+writer.name); err != nil {
			t.Fatal(err)
		}
		if _, err := writerConn.Exec(ctx, "DELETE FROM ingest.answers WHERE false"); err != nil {
			t.Fatalf("the hand grant didn't take: %v", err)
		}
		if err := migrate.GrantWriter(ctx, ownerConn, writer.name); err != nil {
			t.Fatalf("GrantWriter again: %v", err)
		}
		_, err := writerConn.Exec(ctx, "DELETE FROM ingest.answers WHERE false")
		wantDenied(t, "DELETE after the next grant", err)

		// Outside its schema too: a write on the word lists granted by hand goes the same way.
		if _, err := ownerConn.Exec(ctx, "GRANT UPDATE ON words TO "+writer.name); err != nil {
			t.Fatal(err)
		}
		if err := migrate.GrantWriter(ctx, ownerConn, writer.name); err != nil {
			t.Fatalf("GrantWriter after a hand grant on words: %v", err)
		}
		_, err = writerConn.Exec(ctx, "UPDATE words SET word = word WHERE false")
		wantDenied(t, "UPDATE words after the next grant", err)
	})

	t.Run("drops months past retention", func(t *testing.T) {
		if _, err := ownerConn.Exec(ctx, `CREATE TABLE ingest.answers_y2020m01 PARTITION OF ingest.answers
			FOR VALUES FROM ('2020-01-01 00:00+00') TO ('2020-02-01 00:00+00')`); err != nil {
			t.Fatal(err)
		}
		old := thisMonth.AddDate(0, -12, 0) // the oldest month kept
		keep := "answers_y" + old.Format("2006") + "m" + old.Format("01")
		// A partition's bounds can't be parameters: literals, as the function writes them.
		if _, err := ownerConn.Exec(ctx, "CREATE TABLE ingest."+keep+" PARTITION OF ingest.answers FOR VALUES FROM ('"+
			old.Format(time.RFC3339)+"') TO ('"+old.AddDate(0, 1, 0).Format(time.RFC3339)+"')"); err != nil {
			t.Fatal(err)
		}
		parts, err := migrate.MaintainPartitions(ctx, ownerConn)
		if err != nil || parts.Dropped != 1 {
			t.Fatalf("MaintainPartitions = %+v, %v; want 1 dropped", parts, err)
		}
		var names []string
		rows, err := ownerConn.Query(ctx, `SELECT c.relname FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
			WHERE i.inhparent = 'ingest.answers'::regclass ORDER BY 1`)
		if err != nil {
			t.Fatal(err)
		}
		names, err = pgx.CollectRows(rows, pgx.RowTo[string])
		if err != nil {
			t.Fatal(err)
		}
		got := strings.Join(names, ",")
		if strings.Contains(got, "answers_y2020m01") || !strings.Contains(got, keep) || len(names) != 5 {
			t.Errorf("partitions after retention = %s; want %s kept, 2020-01 gone, 5 in all", got, keep)
		}
	})

	t.Run("refuses a writer that could do more", func(t *testing.T) {
		member := newRole(t, ctx, admin, "it_member", "")
		super := newRole(t, ctx, admin, "it_super", "SUPERUSER")
		creator := newRole(t, ctx, admin, "it_creator", "CREATEROLE")
		if _, err := admin.Exec(ctx, "GRANT pg_read_all_data TO "+member.name); err != nil {
			t.Fatal(err)
		}
		var dbName string
		if err := ownerConn.QueryRow(ctx, "SELECT current_database()").Scan(&dbName); err != nil {
			t.Fatal(err)
		}
		for _, c := range []struct{ name, role, want string }{
			{"the owner itself", owner.name, "a role of its own"},
			{"a member of pg_read_all_data", member.name, "is a member of a role"},
			{"a superuser", super.name, "an attribute besides LOGIN"},
			{"a role with CREATEROLE", creator.name, "an attribute besides LOGIN"},
			{"a role that doesn't exist", "it_missing_" + randomHex(4), "doesn't exist"},
		} {
			err := migrate.GrantWriter(ctx, ownerConn, c.role)
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Errorf("GrantWriter(%s) = %v, want an error with %q", c.name, err, c.want)
			}
		}
		// A privilege granted to every role: the writer's own revokes can't take it back.
		if _, err := ownerConn.Exec(ctx, "GRANT SELECT ON ingest.answers TO PUBLIC"); err != nil {
			t.Fatal(err)
		}
		err := migrate.GrantWriter(ctx, ownerConn, writer.name)
		if _, rerr := ownerConn.Exec(ctx, "REVOKE SELECT ON ingest.answers FROM PUBLIC"); rerr != nil {
			t.Fatal(rerr)
		}
		if err == nil || !strings.Contains(err.Error(), "can do more than insert") {
			t.Errorf("GrantWriter with SELECT granted to PUBLIC = %v, want a refusal", err)
		}
		// The same, granted to every role elsewhere: on the word lists, on a function of the schema, and CREATE in the
		// database. Each is taken back before the next.
		for _, c := range []struct{ name, grant, revoke, want string }{
			{"SELECT on words to PUBLIC", "GRANT SELECT ON words TO PUBLIC", "REVOKE SELECT ON words FROM PUBLIC",
				"it has a privilege on public.words"},
			{"a function of the schema to PUBLIC",
				"CREATE FUNCTION ingest.extra() RETURNS int LANGUAGE sql AS 'SELECT 1'; GRANT EXECUTE ON FUNCTION ingest.extra() TO PUBLIC",
				"DROP FUNCTION ingest.extra()", "it may call ingest.extra()"},
			{"a function of another schema, every role's to call by default",
				"CREATE FUNCTION public.extra() RETURNS int LANGUAGE sql AS 'SELECT 1'",
				"DROP FUNCTION public.extra()", "it may call public.extra()"},
			{"CREATE on the database", "GRANT CREATE ON DATABASE " + pgx.Identifier{dbName}.Sanitize() + " TO " + writer.name,
				"REVOKE CREATE ON DATABASE " + pgx.Identifier{dbName}.Sanitize() + " FROM " + writer.name,
				"can create schemas"},
		} {
			if _, err := ownerConn.Exec(ctx, c.grant); err != nil {
				t.Fatalf("%s: %v", c.name, err)
			}
			err := migrate.GrantWriter(ctx, ownerConn, writer.name)
			if _, rerr := ownerConn.Exec(ctx, c.revoke); rerr != nil {
				t.Fatalf("%s, undoing it: %v", c.name, rerr)
			}
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Errorf("GrantWriter with %s = %v, want an error with %q", c.name, err, c.want)
			}
		}
		// A function a later migration adds to the schema is every role's to call (Postgres's default, which a
		// schema's default privileges can't take back): the grant refuses the writer until that migration revokes it.
		if _, err := ownerConn.Exec(ctx, "CREATE FUNCTION ingest.later() RETURNS int LANGUAGE sql AS 'SELECT 1'"); err != nil {
			t.Fatal(err)
		}
		if err := migrate.GrantWriter(ctx, ownerConn, writer.name); err == nil || !strings.Contains(err.Error(), "it may call ingest.later()") {
			t.Errorf("GrantWriter with a later function every role may call = %v, want a refusal", err)
		}
		if _, err := ownerConn.Exec(ctx, "REVOKE ALL ON FUNCTION ingest.later() FROM PUBLIC"); err != nil {
			t.Fatal(err)
		}
		if err := migrate.GrantWriter(ctx, ownerConn, writer.name); err != nil {
			t.Errorf("GrantWriter with a later function revoked from PUBLIC: %v", err)
		}
		_, err = writerConn.Exec(ctx, "SELECT ingest.later()")
		wantDenied(t, "a later function of the schema", err)
		if _, err := ownerConn.Exec(ctx, "DROP FUNCTION ingest.later()"); err != nil {
			t.Fatal(err)
		}
	})
}
