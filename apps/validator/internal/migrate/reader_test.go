package migrate

import (
	"context"
	"errors"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
)

// The Postgres side of the reader role (grants, refusals, default privileges) is tested against a real
// database in internal/store/reader_integration_test.go; these cover the logic around it.

func TestGrantStatements(t *testing.T) {
	tests := []struct {
		name   string
		role   string
		tables []string
		want   []string
	}{
		{
			name: "no table yet: schema and default privileges only",
			role: "validator",
			want: []string{
				`GRANT USAGE ON SCHEMA public TO "validator"`,
				`ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON TABLES FROM "validator"`,
				`ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO "validator"`,
			},
		},
		{
			name:   "tables: everything taken back, then SELECT, in one statement each",
			role:   "validator",
			tables: []string{"categories", "words"},
			want: []string{
				`GRANT USAGE ON SCHEMA public TO "validator"`,
				`ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON TABLES FROM "validator"`,
				`ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO "validator"`,
				`REVOKE ALL ON TABLE "public"."categories", "public"."words" FROM "validator"`,
				`GRANT SELECT ON TABLE "public"."categories", "public"."words" TO "validator"`,
			},
		},
		{
			name:   "names are quoted, so none can end a statement",
			role:   `r"; DROP ROLE x; --`,
			tables: []string{`t"; DROP TABLE words; --`},
			want: []string{
				`GRANT USAGE ON SCHEMA public TO "r""; DROP ROLE x; --"`,
				`ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON TABLES FROM "r""; DROP ROLE x; --"`,
				`ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO "r""; DROP ROLE x; --"`,
				`REVOKE ALL ON TABLE "public"."t""; DROP TABLE words; --" FROM "r""; DROP ROLE x; --"`,
				`GRANT SELECT ON TABLE "public"."t""; DROP TABLE words; --" TO "r""; DROP ROLE x; --"`,
			},
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := grantStatements(tt.role, tt.tables); !reflect.DeepEqual(got, tt.want) {
				t.Errorf("grantStatements(%q, %q) =\n%s\nwant\n%s", tt.role, tt.tables, strings.Join(got, "\n"), strings.Join(tt.want, "\n"))
			}
		})
	}
}

func TestReaderVerdict(t *testing.T) {
	read := func(name string) tableAccess { return tableAccess{Name: name, Select: true} }
	ok := roleAccess{Usage: true}
	tests := []struct {
		name   string
		tables []tableAccess
		access roleAccess
		want   string // "" = no error
	}{
		{name: "reads every table, writes none", tables: []tableAccess{read("categories"), read("words")}, access: ok},
		{name: "no table yet", access: ok},
		{
			name:   "can write a table",
			tables: []tableAccess{read("categories"), {Name: "words", Write: true, Select: true}},
			access: ok,
			want:   `the reader role "validator" can still write words: it must be a plain login role, with no other attribute and a member of no role (ADR 0155)`,
		},
		{
			name:   "can create a table",
			tables: []tableAccess{read("words")},
			access: roleAccess{Create: true, Usage: true},
			want:   `the reader role "validator" can create tables in schema public: it must be a plain login role`,
		},
		{
			name:   "both, every table named once",
			tables: []tableAccess{{Name: "categories", Write: true, Select: true}, {Name: "words", Write: true, Select: true}},
			access: roleAccess{Create: true, Usage: true},
			want:   `the reader role "validator" can still write categories, words and can create tables in schema public: it must`,
		},
		{
			name:   "has an attribute besides LOGIN",
			tables: []tableAccess{read("words")},
			access: roleAccess{Usage: true, Attributes: []string{"CREATEDB", "BYPASSRLS"}},
			want:   `the reader role "validator" has CREATEDB, BYPASSRLS: it must be a plain login role`,
		},
		{
			name:   "a member of a role, even one that grants nothing it uses",
			tables: []tableAccess{read("words")},
			access: roleAccess{Usage: true, MemberOf: []string{"app", "pg_write_all_data"}},
			want:   `the reader role "validator" is a member of app, pg_write_all_data: it must be a plain login role`,
		},
		{
			name:   "every problem at once, in a fixed order",
			tables: []tableAccess{{Name: "words", Write: true, Select: true}},
			access: roleAccess{Create: true, Usage: true, Attributes: []string{"SUPERUSER"}, MemberOf: []string{"app"}},
			want:   `"validator" can still write words and can create tables in schema public and has SUPERUSER and is a member of app: it must`,
		},
		{
			name:   "writing outranks not reading",
			tables: []tableAccess{{Name: "words", Write: true}, {Name: "categories"}},
			access: ok,
			want:   `can still write words:`,
		},
		{
			name:   "can't read a table",
			tables: []tableAccess{read("categories"), {Name: "words"}},
			access: ok,
			want:   `the reader role "validator" can't read words after the grant`,
		},
		{
			name:   "can't use the schema",
			tables: []tableAccess{read("words"), {Name: "categories"}},
			want:   `the reader role "validator" can't read schema public, categories after the grant`,
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			err := readerVerdict("validator", tt.tables, tt.access)
			switch {
			case tt.want == "" && err != nil:
				t.Errorf("readerVerdict = %v, want nil", err)
			case tt.want != "" && (err == nil || !strings.Contains(err.Error(), tt.want)):
				t.Errorf("readerVerdict = %v, want an error with %q", err, tt.want)
			}
		})
	}
}

// fakeRoles answers WaitForRole's query: the role exists from the given look on (1 = the first), or never (0);
// err fails every look.
type fakeRoles struct {
	existsFrom, looks int
	err               error
}

func (f *fakeRoles) QueryRow(_ context.Context, sql string, args ...any) pgx.Row {
	f.looks++
	return fakeRow{exists: f.existsFrom > 0 && f.looks >= f.existsFrom, err: f.err}
}

type fakeRow struct {
	exists bool
	err    error
}

func (r fakeRow) Scan(dest ...any) error {
	if r.err != nil {
		return r.err
	}
	*dest[0].(*bool) = r.exists
	return nil
}

func TestWaitForRole(t *testing.T) {
	// A short step instead of 2 s, so a test that needs a second look doesn't sleep (ADR 0133).
	defer func(old time.Duration) { roleWaitStep = old }(roleWaitStep)
	roleWaitStep = time.Millisecond

	t.Run("there at the first look", func(t *testing.T) {
		f := &fakeRoles{existsFrom: 1}
		misses := 0
		if err := WaitForRole(context.Background(), f, "validator", time.Minute, func(time.Duration) { misses++ }); err != nil || misses != 0 || f.looks != 1 {
			t.Errorf("WaitForRole = %v after %d looks, %d misses; want nil after 1 look", err, f.looks, misses)
		}
	})
	t.Run("there at the third look", func(t *testing.T) {
		f := &fakeRoles{existsFrom: 3}
		var told []time.Duration
		if err := WaitForRole(context.Background(), f, "validator", time.Minute, func(d time.Duration) { told = append(told, d) }); err != nil || f.looks != 3 {
			t.Errorf("WaitForRole = %v after %d looks; want nil after 3", err, f.looks)
		}
		if want := []time.Duration{time.Millisecond, time.Millisecond}; !reflect.DeepEqual(told, want) {
			t.Errorf("onRetry told %v, want %v", told, want)
		}
	})
	t.Run("never there: fails once the next look would pass the wait", func(t *testing.T) {
		f := &fakeRoles{}
		err := WaitForRole(context.Background(), f, "validator", 0, func(time.Duration) { t.Error("onRetry called past the deadline") })
		if err == nil || !strings.Contains(err.Error(), `the reader role "validator" doesn't exist after 0s`) || f.looks != 1 {
			t.Errorf("WaitForRole = %v after %d looks; want the timeout after 1", err, f.looks)
		}
	})
	t.Run("the query fails", func(t *testing.T) {
		boom := errors.New("connection lost")
		if err := WaitForRole(context.Background(), &fakeRoles{err: boom}, "validator", time.Minute, func(time.Duration) {}); !errors.Is(err, boom) {
			t.Errorf("WaitForRole = %v, want %v", err, boom)
		}
	})
	t.Run("cancelled while waiting", func(t *testing.T) {
		roleWaitStep = time.Hour // only the cancel can end the wait
		defer func() { roleWaitStep = time.Millisecond }()
		ctx, cancel := context.WithCancel(context.Background())
		err := WaitForRole(ctx, &fakeRoles{}, "validator", 24*time.Hour, func(time.Duration) { cancel() })
		if !errors.Is(err, context.Canceled) {
			t.Errorf("WaitForRole = %v, want %v", err, context.Canceled)
		}
	})
}
