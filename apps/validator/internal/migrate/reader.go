package migrate

import (
	"context"
	"fmt"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
)

// The reader role is the one `validator serve` connects as (ADR 0155). The platform creates it (CloudNativePG's
// managed roles, or the local stack's init script) as a plain login role with no other attribute; migrate, as
// the owner of the tables, decides what it may do with them.

// roleWaitStep is how often WaitForRole looks for the role (a variable so a test can shorten it).
var roleWaitStep = 2 * time.Second

// rowQuerier is the part of a connection WaitForRole uses (*pgx.Conn has it).
type rowQuerier interface {
	QueryRow(ctx context.Context, sql string, args ...any) pgx.Row
}

// WaitForRole returns once role exists, or fails after wait. On a new cluster, Postgres accepts the Job's
// connection a little before its operator has created the managed roles; waiting here keeps the Job's few
// retries for real failures (as store.ConnectWhenUp does for the database). onRetry is told each miss.
func WaitForRole(ctx context.Context, conn rowQuerier, role string, wait time.Duration, onRetry func(next time.Duration)) error {
	deadline := time.Now().Add(wait)
	for {
		var exists bool
		if err := conn.QueryRow(ctx, "SELECT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = $1)", role).Scan(&exists); err != nil {
			return err
		}
		if exists {
			return nil
		}
		if time.Now().Add(roleWaitStep).After(deadline) {
			return fmt.Errorf("the reader role %q doesn't exist after %s: the platform creates it (CloudNativePG's managed roles)", role, wait)
		}
		onRetry(roleWaitStep)
		t := time.NewTimer(roleWaitStep)
		select {
		case <-ctx.Done():
			t.Stop()
			return ctx.Err()
		case <-t.C:
		}
	}
}

// GrantReader leaves role with read access to every table of schema public that the connected role owns
// (migrate's tables), and to every table it creates there later, and nothing else. Call it as the tables'
// owner, while holding Lock, after Up.
//
// It runs on every migrate, in one transaction: it first takes back every privilege role holds on those
// tables, so a grant made by hand doesn't outlive the next run, then grants SELECT, and sets the owner's
// default privileges so a table a later migration creates is readable as soon as it exists. Readers see the
// old privileges until it commits, never none. Tables someone else owns (a table made by hand as postgres,
// say) are left alone: the owner can't grant on them, and serve doesn't read them. Before committing it checks
// the result through Postgres itself (has_table_privilege): it fails when role can still change one of those
// tables or create a table in the schema, which no grant here can undo (a superuser, a member of the owner or
// of pg_write_all_data), or can't read one.
func GrantReader(ctx context.Context, conn *pgx.Conn, role string) error {
	var owner string
	if err := conn.QueryRow(ctx, "SELECT current_user").Scan(&owner); err != nil {
		return err
	}
	if role == owner {
		return fmt.Errorf("the reader role %q is the role migrate connects as: serve needs a role of its own", role)
	}
	return pgx.BeginFunc(ctx, conn, func(tx pgx.Tx) error {
		tables, err := ownTables(ctx, tx)
		if err != nil {
			return err
		}
		for _, stmt := range grantStatements(role, tables) {
			if _, err := tx.Exec(ctx, stmt); err != nil {
				return fmt.Errorf("%s: %w", stmt, err)
			}
		}
		return checkReader(ctx, tx, role)
	})
}

// grantStatements are the statements that leave role with SELECT on tables (of schema public) and on the
// tables created there later, in the order GrantReader runs them. Every name is quoted.
func grantStatements(role string, tables []string) []string {
	r := pgx.Identifier{role}.Sanitize()
	stmts := []string{
		"GRANT USAGE ON SCHEMA public TO " + r,
		"ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON TABLES FROM " + r,
		"ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO " + r,
	}
	if len(tables) == 0 {
		return stmts
	}
	list := make([]string, len(tables))
	for i, t := range tables {
		list[i] = pgx.Identifier{"public", t}.Sanitize()
	}
	on := strings.Join(list, ", ")
	return append(stmts, "REVOKE ALL ON TABLE "+on+" FROM "+r, "GRANT SELECT ON TABLE "+on+" TO "+r)
}

// ownTablesSQL lists the relations of schema public the connected role owns, of the kinds a grant on tables
// covers: tables, partitioned tables, views, materialized views and foreign tables.
const ownTablesSQL = `SELECT c.oid, c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
	WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
	AND c.relowner = (SELECT oid FROM pg_roles WHERE rolname = current_user)`

// ownTables names the tables of schema public the connected role owns.
func ownTables(ctx context.Context, tx pgx.Tx) ([]string, error) {
	rows, err := tx.Query(ctx, "SELECT relname FROM ("+ownTablesSQL+") t ORDER BY relname")
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowTo[string])
}

// tableAccess is what a role may do with one table, as Postgres answers it.
type tableAccess struct {
	Name          string
	Write, Select bool
}

// schemaAccess is what a role may do in schema public.
type schemaAccess struct {
	Create, Usage bool
}

// checkReader fails unless role can read every table of schema public the connected role owns and change
// none of them, and can't create a table there.
func checkReader(ctx context.Context, tx pgx.Tx, role string) error {
	rows, err := tx.Query(ctx, `SELECT relname,
			has_table_privilege($1::name, oid, 'INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER'),
			has_table_privilege($1::name, oid, 'SELECT')
		FROM (`+ownTablesSQL+`) t ORDER BY relname`, role)
	if err != nil {
		return err
	}
	tables, err := pgx.CollectRows(rows, pgx.RowToStructByPos[tableAccess])
	if err != nil {
		return err
	}
	var schema schemaAccess
	err = tx.QueryRow(ctx, "SELECT has_schema_privilege($1::name, 'public', 'CREATE'), has_schema_privilege($1::name, 'public', 'USAGE')", role).
		Scan(&schema.Create, &schema.Usage)
	if err != nil {
		return err
	}
	return readerVerdict(role, tables, schema)
}

// readerVerdict says what is wrong with role's access, or nil when it reads every table and can write none
// nor create one. A role that can write is the worse problem, so it is reported first and alone.
func readerVerdict(role string, tables []tableAccess, schema schemaAccess) error {
	var writable, unreadable []string
	for _, t := range tables {
		if t.Write {
			writable = append(writable, t.Name)
		}
		if !t.Select {
			unreadable = append(unreadable, t.Name)
		}
	}
	var problems []string
	if len(writable) > 0 {
		problems = append(problems, "can still write "+strings.Join(writable, ", "))
	}
	if schema.Create {
		problems = append(problems, "can create tables in schema public")
	}
	if len(problems) > 0 {
		return fmt.Errorf("the reader role %q %s: it must be a plain login role, not a superuser nor a member of a role that can write (ADR 0155)",
			role, strings.Join(problems, " and "))
	}
	if !schema.Usage {
		unreadable = append([]string{"schema public"}, unreadable...)
	}
	if len(unreadable) > 0 {
		return fmt.Errorf("the reader role %q can't read %s after the grant", role, strings.Join(unreadable, ", "))
	}
	return nil
}
