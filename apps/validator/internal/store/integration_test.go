//go:build integration

// Postgres tests: `make validator-integration` starts a throwaway container and sets
// VALIDATOR_TEST_DATABASE_URL. Each run creates its own database and drops it afterwards.
package store_test

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/levtovhaim/rarebit/apps/validator/internal/content"
	"github.com/levtovhaim/rarebit/apps/validator/internal/migrate"
	"github.com/levtovhaim/rarebit/apps/validator/internal/store"
	"github.com/levtovhaim/rarebit/apps/validator/internal/validate"
)

var quiet = slog.New(slog.NewJSONHandler(io.Discard, nil))

// set reports whether an environment variable is set to something other than off.
func set(name string) bool {
	switch strings.ToLower(strings.TrimSpace(os.Getenv(name))) {
	case "", "0", "false", "no":
		return false
	}
	return true
}

// TestMain fails a run that needs these tests and has no database: CI (GitHub Actions sets CI) or make
// validator-integration (RAREBIT_REQUIRE_INTEGRATION=1). So a renamed variable or target can't pass with every test
// skipped (ADR 0133). A local run without Docker skips them, and says so.
func TestMain(m *testing.M) {
	if os.Getenv("VALIDATOR_TEST_DATABASE_URL") == "" {
		if set("CI") || set("RAREBIT_REQUIRE_INTEGRATION") {
			fmt.Fprintln(os.Stderr, "VALIDATOR_TEST_DATABASE_URL isn't set, and this run needs the Postgres tests (CI or RAREBIT_REQUIRE_INTEGRATION): run make validator-integration")
			os.Exit(1)
		}
		fmt.Fprintln(os.Stderr, "\n*** SKIPPED: the validator's Postgres tests. VALIDATOR_TEST_DATABASE_URL isn't set; make validator-integration runs them (Docker). ***")
	}
	os.Exit(m.Run())
}

// freshDatabase creates an empty database and returns its URL.
func freshDatabase(t *testing.T, ctx context.Context) string {
	t.Helper()
	return freshDatabaseWith(t, ctx, "")
}

// freshDatabaseWith creates an empty database with CREATE DATABASE's options (a collation, say) and
// returns its URL.
func freshDatabaseWith(t *testing.T, ctx context.Context, options string) string {
	t.Helper()
	base := os.Getenv("VALIDATOR_TEST_DATABASE_URL")
	if base == "" {
		t.Skip("VALIDATOR_TEST_DATABASE_URL isn't set (run make validator-integration)")
	}
	admin, err := pgx.Connect(ctx, base)
	if err != nil {
		t.Fatal(err)
	}
	b := make([]byte, 4)
	_, _ = rand.Read(b)
	name := "validator_it_" + hex.EncodeToString(b)
	if _, err := admin.Exec(ctx, "CREATE DATABASE "+name+options); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_, _ = admin.Exec(context.Background(), "DROP DATABASE "+name+" WITH (FORCE)")
		_ = admin.Close(context.Background())
	})
	u, _ := url.Parse(base)
	u.Path = "/" + name
	return u.String()
}

func migrateAndLoad(t *testing.T, ctx context.Context, conn *pgx.Conn, set content.Set) (applied int, changed bool) {
	t.Helper()
	applied, load := migrateAndLoadAs(t, ctx, conn, set, content.ThisBuild())
	return applied, load.Changed
}

// migrateAndLoadAs runs the migrations, then loads set as build's key set (another build stands in for
// an older or newer image: the keys still come from this binary's library).
func migrateAndLoadAs(t *testing.T, ctx context.Context, conn *pgx.Conn, set content.Set, build content.Build) (applied int, load content.Result) {
	t.Helper()
	ms, err := migrate.Embedded()
	if err != nil {
		t.Fatal(err)
	}
	unlock, err := migrate.Lock(ctx, conn)
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	if applied, err = migrate.Up(ctx, conn, ms, quiet); err != nil {
		t.Fatal(err)
	}
	if err := pgx.BeginFunc(ctx, conn, func(tx pgx.Tx) error {
		load, err = content.ApplyBuild(ctx, tx, set, build)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	return applied, load
}

// openStore opens a store on build's key set, closed at the end of the test.
func openStore(t *testing.T, ctx context.Context, url string, maxConns int32, wantSchema int, build content.Build) *store.Store {
	t.Helper()
	db, err := store.Open(ctx, url, maxConns, wantSchema, build.Key())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(db.Close)
	return db
}

func TestMigrateLoadAndValidate(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	dbURL := freshDatabase(t, ctx)
	conn, err := store.Connect(ctx, dbURL)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close(ctx)
	db := openStore(t, ctx, dbURL, 4, schemaVersion(t), content.ThisBuild())

	if err := db.Ready(ctx); err == nil {
		t.Error("Ready() before migrate succeeded, want an error")
	}
	newer := openStore(t, ctx, dbURL, 1, schemaVersion(t)+1, content.ThisBuild()) // an image ahead of the schema
	set, err := content.Read(filepath.Join("..", "..", "..", "..", "data"))
	if err != nil {
		t.Fatal(err)
	}

	applied, changed := migrateAndLoad(t, ctx, conn, set)
	if applied == 0 || !changed {
		t.Fatalf("first run: applied %d, changed %v; want migrations applied and content loaded", applied, changed)
	}
	if applied, changed = migrateAndLoad(t, ctx, conn, set); applied != 0 || changed {
		t.Errorf("second run: applied %d, changed %v; want a no-op", applied, changed)
	}
	if err := db.Ready(ctx); err != nil {
		t.Errorf("Ready() after load: %v", err)
	}
	if behind, latest := db.KeysBehind(); behind || latest != content.ThisBuild().Key() {
		t.Errorf("KeysBehind() = %v, %q after this build's load; want false, %q", behind, latest, content.ThisBuild().Key())
	}
	checkWordsLoaded(t, ctx, conn, db, set)
	if err := newer.Ready(ctx); err == nil || !strings.Contains(err.Error(), "needs") {
		t.Errorf("Ready() for a binary ahead of the schema: err = %v, want the schema version error", err)
	}
	var words int
	if err := conn.QueryRow(ctx, "SELECT count(*) FROM words").Scan(&words); err != nil || words != set.Words {
		t.Errorf("words in the database = %d (%v), want %d", words, err, set.Words)
	}

	v := validate.New(db, 64, 500)
	cases := []struct {
		name, category, letter, answer string
		result                         validate.Result
		match, entry, key              string
	}{
		// A match's key is the stored key of the entry it matched; any other answer keeps its own.
		{"exact", "country", "י", "ישראל", validate.Valid, "exact", "ישראל", "ישראל"},
		{"exact with niqqud", "country", "י", "יִשְׂרָאֵל", validate.Valid, "exact", "ישראל", "ישראל"},
		{"variant", "country", "א", "אסטריה", validate.Valid, "variant", "אוסטריה", "אוסטריה"},
		{"typo", "country", "א", "ארגנתינה", validate.Valid, "fuzzy", "ארגנטינה", "ארגנטינה"},
		{"not listed", "country", "א", "אטלנטיס", validate.Unknown, "", "", "אטלנטיס"},
		{"wrong letter", "country", "ב", "ישראל", validate.Invalid, "", "", "ישראל"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got, err := v.Validate(ctx, c.category, c.letter, c.answer)
			if err != nil {
				t.Fatal(err)
			}
			if got.Result != c.result || got.Match != c.match || got.Entry != c.entry || got.Key != c.key {
				t.Errorf("Validate(%q) = %+v, want %s %s %s key %s", c.answer, got, c.result, c.match, c.entry, c.key)
			}
		})
	}
	if _, err := v.Validate(ctx, "planet", "א", "ארץ"); err != validate.ErrUnknownCategory {
		t.Errorf("unknown category: err = %v", err)
	}

	// The playable categories: each lists exactly the letters with at least MinLetterWords
	// entries, in alphabet order, and the real lists do have thinner letters that get skipped.
	cats, err := db.Categories(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if len(cats) != len(set.Categories) {
		t.Errorf("Categories() = %d categories, want %d", len(cats), len(set.Categories))
	}
	counts, err := conn.Query(ctx, "SELECT category_id, first_letter, count(*) FROM words GROUP BY 1, 2")
	if err != nil {
		t.Fatal(err)
	}
	want, thin := map[string][]string{}, 0
	for counts.Next() {
		var category, letter string
		var n int
		if err := counts.Scan(&category, &letter, &n); err != nil {
			t.Fatal(err)
		}
		if n >= validate.MinLetterWords {
			want[category] = append(want[category], letter)
		} else {
			thin++
		}
	}
	counts.Close()
	byAlphabet := func(a, b string) int { return strings.Index(validate.Letters, a) - strings.Index(validate.Letters, b) }
	for _, c := range cats {
		expected := want[c.ID]
		slices.SortFunc(expected, byAlphabet)
		if strings.Join(c.Letters, "") != strings.Join(expected, "") {
			t.Errorf("category %s letters = %v, want %v", c.ID, c.Letters, expected)
		}
	}
	if thin == 0 {
		t.Error("no letter has fewer than MinLetterWords entries, so the threshold went untested")
	}

	// A category removed from the files is retired: no longer served, its row kept, its words
	// gone. Restoring the file brings it back.
	gone := set.Categories[0].ID
	smaller := set
	smaller.Categories = set.Categories[1:]
	smaller.SHA256 = "changed"
	if _, changed := migrateAndLoad(t, ctx, conn, smaller); !changed {
		t.Error("loading a smaller set changed nothing")
	}
	if ok, _ := db.CategoryExists(ctx, gone); ok {
		t.Errorf("category %s is still served after its file went away", gone)
	}
	if listed, _ := db.Categories(ctx); slices.ContainsFunc(listed, func(c validate.Category) bool { return c.ID == gone }) {
		t.Errorf("retired category %s is still in Categories()", gone)
	}
	// The next readiness check sees the new load and counts again: the retired category is gone.
	if err := db.Ready(ctx); err != nil {
		t.Fatalf("Ready() after the smaller load: %v", err)
	}
	checkWordsLoaded(t, ctx, conn, db, smaller)
	var retired bool
	var left int
	if err := conn.QueryRow(ctx, `SELECT retired_at IS NOT NULL, (SELECT count(*) FROM words WHERE category_id = $1)
		FROM categories WHERE id = $1`, gone).Scan(&retired, &left); err != nil || !retired || left != 0 {
		t.Errorf("category %s: retired=%v, %d words left (%v); want its row kept, retired, with no words", gone, retired, left, err)
	}
	if ok, _ := db.CategoryExists(ctx, set.Categories[1].ID); !ok {
		t.Errorf("category %s went away", set.Categories[1].ID)
	}
	if _, changed := migrateAndLoad(t, ctx, conn, set); !changed {
		t.Error("loading the full set again changed nothing")
	}
	if ok, _ := db.CategoryExists(ctx, gone); !ok {
		t.Errorf("category %s didn't come back with its file", gone)
	}
	if err := conn.QueryRow(ctx, "SELECT count(*) FROM words").Scan(&words); err != nil || words != set.Words {
		t.Errorf("words after the restore = %d (%v), want %d", words, err, set.Words)
	}
	if err := db.Ready(ctx); err != nil {
		t.Fatalf("Ready() after the restore: %v", err)
	}
	checkWordsLoaded(t, ctx, conn, db, set)
}

// checkWordsLoaded: WordsLoaded holds exactly the loaded set's categories (a retired one isn't
// served), each with the entries the database holds for it.
func checkWordsLoaded(t *testing.T, ctx context.Context, conn *pgx.Conn, db *store.Store, set content.Set) {
	t.Helper()
	got := db.WordsLoaded()
	if len(got) != len(set.Categories) {
		t.Errorf("WordsLoaded() has %d categories, want %d: %v", len(got), len(set.Categories), got)
	}
	for _, c := range set.Categories {
		var want int
		if err := conn.QueryRow(ctx, "SELECT count(*) FROM words WHERE category_id = $1", c.ID).Scan(&want); err != nil {
			t.Fatal(err)
		}
		if n, ok := got[c.ID]; !ok || n != want || n == 0 {
			t.Errorf("WordsLoaded()[%s] = %d (present %v), want %d", c.ID, n, ok, want)
		}
	}
}

// The categories a category refuses (ADR 0194) follow its file: an answer that is a word of one of
// them, exactly or as a spelling variant, is refused, whichever normalizer build wrote its keys.
func TestRefusedCategories(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	dbURL := freshDatabase(t, ctx)
	conn, err := store.Connect(ctx, dbURL)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close(ctx)
	db := openStore(t, ctx, dbURL, 2, schemaVersion(t), content.ThisBuild())
	v := validate.New(db, 64, 500)
	validateAll := func(step string, answers map[string]string) {
		t.Helper()
		for answer, want := range answers {
			out, err := v.Validate(ctx, "food", string([]rune(answer)[:1]), answer)
			if err != nil {
				t.Fatalf("%s: Validate(%s): %v", step, answer, err)
			}
			if got := string(out.Result) + "/" + out.Match + out.Reason; got != want {
				t.Errorf("%s: Validate(%s) = %s (%+v), want %s", step, answer, got, out, want)
			}
		}
	}
	load := func(sha string, categories ...content.Category) {
		t.Helper()
		if _, changed := migrateAndLoad(t, ctx, conn, content.Set{Categories: categories, SHA256: sha}); !changed {
			t.Fatalf("the load of %q changed nothing", sha)
		}
	}
	category := func(id string, refuses []string, words ...string) content.Category {
		return content.Category{ID: id, Name: id, Kind: "regular", Refuses: refuses,
			Lists: []content.List{{Source: "test", License: "MIT", Words: words}}}
	}
	plant := category("plant", nil, "חסה", "עגבנייה", "פלפל", "תות")
	fruit := category("fruit", nil, "גת")

	load("refuses two", category("food", []string{"plant", "fruit"}, "חלה", "פלאפל"), plant, fruit)
	validateAll("refuses two", map[string]string{
		"פלאפל":   "valid/exact",
		"פלאפן":   "valid/fuzzy",
		"פלפל":    "invalid/refused", // one letter from פלאפל
		"חסה":     "invalid/refused",
		"עגבניה":  "invalid/refused", // a spelling variant
		"גת":      "invalid/refused", // two letters: no spelling key
		"פלפל חם": "unknown/",
	})
	if out, err := v.Validate(ctx, "plant", "פ", "פלפל"); err != nil || out.Result != validate.Valid {
		t.Errorf("Validate(plant, פלפל) = %+v, %v; want valid in its own category", out, err)
	}

	// Another build's load leaves this build's words and says what is refused for both.
	other := content.Build{Normalizer: "9.9.9", Unicode: "1.0.0"}
	set := content.Set{Categories: []content.Category{category("food", []string{"plant"}, "פלאפל"), plant, fruit}, SHA256: "another build"}
	migrateAndLoadAs(t, ctx, conn, set, other)
	validateAll("another build's load", map[string]string{"פלפל": "invalid/refused", "גת": "unknown/"})

	// An image from before migration 0005 writes a category without the column: a new one refuses
	// nothing, and one that is there keeps what it refuses.
	for _, id := range []string{"food", "drink"} {
		if _, err := conn.Exec(ctx, `INSERT INTO categories (id, name, kind) VALUES ($1, $1, 'regular')
			ON CONFLICT (id) DO UPDATE SET name = EXCLUDED.name, kind = EXCLUDED.kind, retired_at = NULL`, id); err != nil {
			t.Fatal(err)
		}
	}
	var food, drink []string
	if err := conn.QueryRow(ctx, `SELECT (SELECT refuses FROM categories WHERE id = 'food'),
		(SELECT refuses FROM categories WHERE id = 'drink')`).Scan(&food, &drink); err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(food, []string{"plant"}) || len(drink) != 0 {
		t.Errorf("after an older image's insert: food refuses %q and drink %q; want plant and nothing", food, drink)
	}

	load("refuses nothing", category("food", nil, "חלה", "פלאפל"), plant)
	validateAll("refuses nothing", map[string]string{"פלפל": "valid/fuzzy", "חסה": "unknown/", "תות": "unknown/"})

	// A retired category has no words left to refuse.
	load("the refused one retired", category("food", []string{"plant"}, "חלה", "פלאפל"))
	validateAll("the refused one retired", map[string]string{"חסה": "unknown/", "תות": "unknown/"})
}

// The bots' answers (/v1/words): only the letter's entries of a live category, at most the
// limit, each once, in an order that changes between calls, and each one a valid exact answer.
// TestTiesGoByByteOrder: an answer as close to two entries gets the one first in byte order, as in
// rarebit-cli, even in a database whose collation sorts them the other way. glibc's en_US.utf8 (the
// local stack's Postgres) skips spaces and the geresh, so it puts בנימין before בן עמי and גאורג before
// ג'אפר; CloudNativePG's databases use the C locale, which doesn't.
func TestTiesGoByByteOrder(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	dbURL := freshDatabaseWith(t, ctx, " TEMPLATE template0 LOCALE_PROVIDER libc LOCALE 'en_US.utf8'")
	conn, err := store.Connect(ctx, dbURL)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close(ctx)
	category := func(id string, words ...string) content.Category {
		return content.Category{ID: id, Name: id, Kind: "regular",
			Lists: []content.List{{Source: "test", License: "MIT", Words: words}}}
	}
	set := content.Set{Categories: []content.Category{
		category("names", "בנימין", "בן עמי"),
		category("people", "גאורג", "ג'אפר"),
	}, Words: 4, SHA256: "ties"}
	migrateAndLoad(t, ctx, conn, set)

	// The database's own order is the other one, or this test couldn't tell the two apart.
	var first string
	if err := conn.QueryRow(ctx, "SELECT word FROM words WHERE category_id = 'names' ORDER BY word LIMIT 1").Scan(&first); err != nil {
		t.Fatal(err)
	}
	if first != "בנימין" {
		t.Fatalf("this database's collation puts %q first; the test needs one that puts בנימין first", first)
	}

	db, err := store.Open(ctx, dbURL, 2, schemaVersion(t), content.ThisBuild().Key())
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	v := validate.New(db, 64, 500)
	for _, c := range []struct{ category, letter, answer, entry string }{
		{"names", "ב", "בנימי", "בן עמי"}, // one edit from each entry
		{"people", "ג", "גאור", "ג'אפר"},  // one edit from each entry
	} {
		out, err := v.Validate(ctx, c.category, c.letter, c.answer)
		if err != nil || out.Result != validate.Valid || out.Match != "fuzzy" || out.Entry != c.entry {
			t.Errorf("Validate(%s, %s, %s) = %+v, %v; want a fuzzy match on %s", c.category, c.letter, c.answer, out, err, c.entry)
		}
	}
	// Two edits from each entry: unknown, and the suggestion is the one first in byte order.
	if got, err := v.Suggest(ctx, "names", "ב", "בגימי"); err != nil || got != "בן עמי" {
		t.Errorf("Suggest(names, ב, בגימי) = %q, %v; want בן עמי", got, err)
	}
}

func TestRandomWords(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	dbURL := freshDatabase(t, ctx)
	conn, err := store.Connect(ctx, dbURL)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close(ctx)
	alef := []string{"אגס", "אֲנָנָס", "אפרסק", "אבטיח", "אשכולית", "אוכמנית"} // one with niqqud: its key decides
	category := func(id, name string, words ...string) content.Category {
		return content.Category{ID: id, Name: name, Kind: "regular",
			Lists: []content.List{{Source: "test", License: "MIT", Words: words}}}
	}
	fruit := category("fruit", "פרי", append([]string{"בננה", "ענבים"}, alef...)...)
	vegetable := category("vegetable", "ירק", "אפונה", "ארטישוק")
	set := content.Set{Categories: []content.Category{fruit, vegetable}, Words: 10, SHA256: "random-words"}
	migrateAndLoad(t, ctx, conn, set)
	db := openStore(t, ctx, dbURL, 2, schemaVersion(t), content.ThisBuild())

	pick := func(category, letter string, limit int) []string {
		t.Helper()
		got, err := db.RandomWords(ctx, category, letter, limit)
		if err != nil {
			t.Fatalf("RandomWords(%s, %s, %d): %v", category, letter, limit, err)
		}
		return got
	}
	sorted := func(words []string) []string { return slices.Sorted(slices.Values(words)) }

	if got := pick("fruit", "א", 8); !slices.Equal(sorted(got), sorted(alef)) {
		t.Errorf("fruit, א, limit 8 = %q, want all of %q once each", got, alef)
	}
	if got := pick("fruit", "ב", 8); !slices.Equal(got, []string{"בננה"}) {
		t.Errorf("fruit, ב = %q, want [בננה]", got)
	}
	if got := pick("fruit", "ג", 8); len(got) != 0 {
		t.Errorf("fruit, ג = %q, want none", got)
	}
	if got := pick("vegetable", "א", 8); !slices.Equal(sorted(got), sorted([]string{"אפונה", "ארטישוק"})) {
		t.Errorf("vegetable, א = %q, want only its own two", got)
	}
	if got := pick("planet", "א", 8); len(got) != 0 {
		t.Errorf("planet (not loaded), א = %q, want none", got)
	}

	// The limit holds, the words are distinct, and over many calls the picks vary: with 6 entries
	// and 3 per call, 40 calls all giving the same three would mean the order isn't random.
	seen, firsts := map[string]bool{}, map[string]bool{}
	for range 40 {
		got := pick("fruit", "א", 3)
		if len(got) != 3 || len(slices.Compact(sorted(got))) != 3 {
			t.Fatalf("fruit, א, limit 3 = %q, want 3 distinct words", got)
		}
		for _, w := range got {
			if !slices.Contains(alef, w) {
				t.Fatalf("fruit, א returned %q, which isn't one of the letter's entries", w)
			}
			seen[w] = true
		}
		firsts[got[0]] = true
	}
	if len(seen) < 5 || len(firsts) < 3 {
		t.Errorf("40 picks of 3 saw %d of the 6 entries and %d different first words: the order doesn't look random", len(seen), len(firsts))
	}

	// Through the validator: each pick is a valid exact answer for its letter.
	v := validate.New(db, 64, 500)
	words, err := v.Words(ctx, "fruit", "א", 8)
	if err != nil {
		t.Fatal(err)
	}
	for _, w := range words {
		if out, err := v.Validate(ctx, "fruit", "א", w); err != nil || out.Result != validate.Valid || out.Match != "exact" || out.Entry != w {
			t.Errorf("Validate(%q) = %+v, %v; want valid, exact, entry %q", w, out, err, w)
		}
	}

	// A retired category has no words.
	smaller := content.Set{Categories: []content.Category{fruit}, Words: 8, SHA256: "random-words-smaller"}
	migrateAndLoad(t, ctx, conn, smaller)
	if got := pick("vegetable", "א", 8); len(got) != 0 {
		t.Errorf("retired vegetable, א = %q, want none", got)
	}
	if _, err := v.Words(ctx, "vegetable", "א", 8); !errors.Is(err, validate.ErrUnknownCategory) {
		t.Errorf("Words(retired category) error = %v, want ErrUnknownCategory", err)
	}
}

// Keys per normalizer build (ADR 0152): a build's key set stays for the pods that read it while
// another build loads, each store reads only its own build's set, a new image is ready only once
// its own load ran, a retired category leaves every set, and loads keep the newest KeepKeySets
// sets. Builds other than this binary's stand in for older and newer images.
func TestKeySetsPerBuild(t *testing.T) {
	if content.KeepKeySets != 3 {
		t.Fatalf("this test is written for KeepKeySets = 3, not %d", content.KeepKeySets)
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	dbURL := freshDatabase(t, ctx)
	conn, err := store.Connect(ctx, dbURL)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close(ctx)
	category := func(id, name string, words ...string) content.Category {
		return content.Category{ID: id, Name: name, Kind: "regular",
			Lists: []content.List{{Source: "test", License: "MIT", Words: words}}}
	}
	vegetable := category("vegetable", "ירק", "אפונה")
	older := content.Set{Categories: []content.Category{category("fruit", "פרי", "אגס", "אפרסק", "בננה"), vegetable},
		Words: 4, SHA256: "older"}
	newer := content.Set{Categories: []content.Category{category("fruit", "פרי", "אגס", "בננה", "ענבים", "תפוח"), vegetable},
		Words: 5, SHA256: "newer"}
	this := content.ThisBuild()
	next := content.Build{Normalizer: "99.0.0", Unicode: this.Unicode}

	migrateAndLoadAs(t, ctx, conn, older, this)
	db := openStore(t, ctx, dbURL, 2, schemaVersion(t), this)
	nextDB := openStore(t, ctx, dbURL, 2, schemaVersion(t), next)
	ready := func(name string, s *store.Store) {
		t.Helper()
		if err := s.Ready(ctx); err != nil {
			t.Fatalf("%s: Ready() = %v", name, err)
		}
	}
	ready("this build", db)
	// A new image whose migrate hasn't run isn't ready: a rollout keeps the old pods serving.
	if err := nextDB.Ready(ctx); err == nil || !strings.Contains(err.Error(), "no word-list keys for this build") {
		t.Errorf("the next build before its load: Ready() = %v, want the missing key set", err)
	}
	exact := func(s *store.Store, letter, answer string) bool {
		t.Helper()
		out, err := validate.New(s, 64, 500).Validate(ctx, "fruit", letter, answer)
		if err != nil {
			t.Fatal(err)
		}
		return out.Result == validate.Valid && out.Match == "exact"
	}
	words := func(s *store.Store, letter string) []string {
		t.Helper()
		got, err := s.RandomWords(ctx, "fruit", letter, 8)
		if err != nil {
			t.Fatal(err)
		}
		return slices.Sorted(slices.Values(got))
	}

	// The next build loads the newer lists. This build's set stays, from the earlier load.
	if _, load := migrateAndLoadAs(t, ctx, conn, newer, next); !load.Changed || len(load.Pruned) != 0 {
		t.Fatalf("the next build's load = %+v, want a change and nothing pruned", load)
	}
	ready("this build", db)
	ready("the next build", nextDB)
	if behind, latest := db.KeysBehind(); !behind || latest != next.Key() {
		t.Errorf("this build: KeysBehind() = %v, %q; want true, %q", behind, latest, next.Key())
	}
	if behind, _ := nextDB.KeysBehind(); behind {
		t.Error("the next build: KeysBehind() = true after its own load")
	}
	if !exact(db, "א", "אפרסק") || exact(db, "ע", "ענבים") {
		t.Error("this build doesn't answer from its own (older) set")
	}
	if exact(nextDB, "א", "אפרסק") || !exact(nextDB, "ע", "ענבים") {
		t.Error("the next build doesn't answer from its own (newer) set")
	}
	if got := words(db, "א"); !slices.Equal(got, []string{"אגס", "אפרסק"}) {
		t.Errorf("this build: RandomWords(fruit, א) = %q, want its own set's", got)
	}
	if got := words(nextDB, "א"); !slices.Equal(got, []string{"אגס"}) {
		t.Errorf("the next build: RandomWords(fruit, א) = %q, want its own set's", got)
	}
	if a, b := db.WordsLoaded()["fruit"], nextDB.WordsLoaded()["fruit"]; a != 3 || b != 4 {
		t.Errorf("WordsLoaded()[fruit] = %d for this build and %d for the next, want 3 and 4", a, b)
	}

	// This build loads again (a rollback that runs its migrate): it rewrites its own set, the next
	// build's stays, and a second run is a no-op.
	if _, load := migrateAndLoadAs(t, ctx, conn, newer, this); !load.Changed {
		t.Error("this build's load after the next build's changed nothing")
	}
	ready("this build", db)
	ready("the next build", nextDB)
	if behind, _ := db.KeysBehind(); behind {
		t.Error("this build: KeysBehind() = true after its own load")
	}
	if behind, latest := nextDB.KeysBehind(); !behind || latest != this.Key() {
		t.Errorf("the next build: KeysBehind() = %v, %q; want true, %q", behind, latest, this.Key())
	}
	if !exact(db, "ע", "ענבים") || !exact(nextDB, "ע", "ענבים") {
		t.Error("an entry of the newer lists isn't found by both builds")
	}
	if _, load := migrateAndLoadAs(t, ctx, conn, newer, this); load.Changed {
		t.Error("loading the same files with the same build again wasn't a no-op")
	}

	// Two more builds: the third set is kept, the fourth pushes out the oldest, the next build's.
	third := content.Build{Normalizer: "99.1.0", Unicode: this.Unicode}
	fourth := content.Build{Normalizer: "99.2.0", Unicode: this.Unicode}
	if _, load := migrateAndLoadAs(t, ctx, conn, newer, third); len(load.Pruned) != 0 {
		t.Errorf("the third build's load pruned %q, want nothing (3 sets)", load.Pruned)
	}
	if _, load := migrateAndLoadAs(t, ctx, conn, newer, fourth); !slices.Equal(load.Pruned, []string{next.Key()}) {
		t.Errorf("the fourth build's load pruned %q, want [%s]", load.Pruned, next.Key())
	}
	if err := nextDB.Ready(ctx); err == nil || !strings.Contains(err.Error(), "no word-list keys for this build") {
		t.Errorf("the pruned build: Ready() = %v, want the missing key set", err)
	}
	var sets, prunedLists, prunedWords int
	if err := conn.QueryRow(ctx, `SELECT (SELECT count(*) FROM key_sets),
		(SELECT count(*) FROM word_lists WHERE key_version = $1), (SELECT count(*) FROM words WHERE key_version = $1)`,
		next.Key()).Scan(&sets, &prunedLists, &prunedWords); err != nil {
		t.Fatal(err)
	}
	if sets != 3 || prunedLists != 0 || prunedWords != 0 {
		t.Errorf("after pruning: %d key sets, %d lists and %d words of the pruned set; want 3, 0, 0", sets, prunedLists, prunedWords)
	}

	// A category the latest load retires leaves every set.
	onlyVegetable := content.Set{Categories: []content.Category{vegetable}, Words: 1, SHA256: "only-vegetable"}
	migrateAndLoadAs(t, ctx, conn, onlyVegetable, fourth)
	var fruitLists int
	if err := conn.QueryRow(ctx, "SELECT count(*) FROM word_lists WHERE category_id = 'fruit'").Scan(&fruitLists); err != nil || fruitLists != 0 {
		t.Errorf("lists of the retired category in any set = %d (%v), want 0", fruitLists, err)
	}
	if ok, _ := db.CategoryExists(ctx, "fruit"); ok {
		t.Error("this build still serves the retired category")
	}
}

// Migration 0002 on a database a pre-0002 image loaded: the lists there become the key set of the
// build that loaded them, so this image's first migrate changes nothing. After a rollback, a
// pre-0002 image's migrate writes lists with no key version; the next load of a newer image
// replaces them with its own set.
func TestKeySetsUpgradeAndRollback(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	dbURL := freshDatabase(t, ctx)
	conn, err := store.Connect(ctx, dbURL)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close(ctx)
	ms, err := migrate.Embedded()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := migrate.Up(ctx, conn, ms[:1], quiet); err != nil {
		t.Fatal(err)
	}
	set := content.Set{Categories: []content.Category{{ID: "fruit", Name: "פרי", Kind: "regular",
		Lists: []content.List{{Source: "test", License: "MIT", Words: []string{"אגס", "אֲנָנָס", "בננה"}}}}},
		Words: 3, SHA256: "before-0002"}
	this := content.ThisBuild()
	count := func(where string, args ...any) int {
		t.Helper()
		var n int
		if err := conn.QueryRow(ctx, "SELECT count(*) FROM words WHERE "+where, args...).Scan(&n); err != nil {
			t.Fatal(err)
		}
		return n
	}

	legacyLoad(t, ctx, conn, set)
	applied, load := migrateAndLoadAs(t, ctx, conn, set, this)
	if applied != len(ms)-1 || load.Changed {
		t.Errorf("first run of this image: applied %d, %+v; want the newer migrations and no reload", applied, load)
	}
	var keySets string
	if err := conn.QueryRow(ctx, "SELECT string_agg(key_version, ',') FROM key_sets").Scan(&keySets); err != nil || keySets != this.Key() {
		t.Errorf("key sets after migration 0002 = %q (%v), want [%s]: the SQL and content.Build.Key must agree", keySets, err, this.Key())
	}
	if n := count("key_version = $1", this.Key()); n != set.Words {
		t.Errorf("words in this build's set after migration 0002 = %d, want %d", n, set.Words)
	}
	db := openStore(t, ctx, dbURL, 2, schemaVersion(t), this)
	if err := db.Ready(ctx); err != nil {
		t.Fatalf("Ready() after migration 0002: %v", err)
	}
	v := validate.New(db, 64, 500)
	if out, err := v.Validate(ctx, "fruit", "א", "אננס"); err != nil || out.Result != validate.Valid || out.Entry != "אֲנָנָס" {
		t.Errorf("Validate(אננס) after migration 0002 = %+v, %v; want the entry with niqqud", out, err)
	}

	// A rollback to a pre-0002 image whose migrate reloads.
	rolledBack := set
	rolledBack.SHA256 = "rollback"
	legacyLoad(t, ctx, conn, rolledBack)
	if n := count("key_version = ''"); n != set.Words {
		t.Errorf("words a pre-0002 image wrote = %d, want %d without a key version", n, set.Words)
	}
	if _, load := migrateAndLoadAs(t, ctx, conn, set, this); !load.Changed {
		t.Error("this image's load after a pre-0002 image's changed nothing")
	}
	if a, b := count("key_version = ''"), count("key_version = $1", this.Key()); a != 0 || b != set.Words {
		t.Errorf("after this image's load: %d words without a key version and %d in its set; want 0 and %d", a, b, set.Words)
	}
	if err := db.Ready(ctx); err != nil {
		t.Fatalf("Ready() after this image's load: %v", err)
	}
	if out, err := v.Validate(ctx, "fruit", "ב", "בננה"); err != nil || out.Result != validate.Valid {
		t.Errorf("Validate(בננה) after this image's load = %+v, %v; want valid", out, err)
	}
}

// legacyLoad writes set as an image from before migration 0002 did: no key version, every list of a
// category replaced, then the load recorded with this binary's normalizer.
func legacyLoad(t *testing.T, ctx context.Context, conn *pgx.Conn, set content.Set) {
	t.Helper()
	this := content.ThisBuild()
	err := pgx.BeginFunc(ctx, conn, func(tx pgx.Tx) error {
		for _, c := range set.Categories {
			if _, err := tx.Exec(ctx, `INSERT INTO categories (id, name, kind) VALUES ($1, $2, $3)
				ON CONFLICT (id) DO UPDATE SET retired_at = NULL`, c.ID, c.Name, c.Kind); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, "DELETE FROM word_lists WHERE category_id = $1", c.ID); err != nil {
				return err
			}
			for pos, l := range c.Lists {
				var listID int64
				if err := tx.QueryRow(ctx, `INSERT INTO word_lists (category_id, position, source, license)
					VALUES ($1, $2, $3, $4) RETURNING id`, c.ID, pos, l.Source, l.License).Scan(&listID); err != nil {
					return err
				}
				for _, word := range l.Words {
					w, err := content.Keys(word)
					if err != nil {
						return err
					}
					if _, err := tx.Exec(ctx, `INSERT INTO words
						(category_id, word, norm_key, spelling_key, first_letter, key_letters, list_id)
						VALUES ($1, $2, $3, NULLIF($4, ''), $5, $6, $7)`,
						c.ID, w.Word, w.Key, w.SpellingKey, w.FirstLetter, w.Letters, listID); err != nil {
						return err
					}
				}
			}
		}
		_, err := tx.Exec(ctx, `INSERT INTO content_loads (categories, words, content_sha256, normalizer_version, unicode_version)
			VALUES ($1, $2, $3, $4, $5)`, len(set.Categories), set.Words, set.SHA256, this.Normalizer, this.Unicode)
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
}

func schemaVersion(t *testing.T) int {
	t.Helper()
	ms, err := migrate.Embedded()
	if err != nil {
		t.Fatal(err)
	}
	return len(ms)
}

// stallProxy forwards TCP connections to target. While stalled, it closes the connections it
// forwards and accepts new ones without ever answering: what a client sees when the database
// host is gone and the network drops its packets (a paused container still answers TCP).
type stallProxy struct {
	ln      net.Listener
	target  string
	stalled atomic.Bool
	mu      sync.Mutex
	conns   []net.Conn
}

func newStallProxy(t *testing.T, target string) *stallProxy {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	p := &stallProxy{ln: ln, target: target}
	t.Cleanup(func() { ln.Close(); p.closeAll() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			p.track(c)
			if !p.stalled.Load() {
				go p.forward(c)
			}
		}
	}()
	return p
}

func (p *stallProxy) track(c net.Conn) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.conns = append(p.conns, c)
}

func (p *stallProxy) closeAll() {
	p.mu.Lock()
	defer p.mu.Unlock()
	for _, c := range p.conns {
		c.Close()
	}
	p.conns = nil
}

func (p *stallProxy) forward(c net.Conn) {
	up, err := net.Dial("tcp", p.target)
	if err != nil {
		c.Close()
		return
	}
	p.track(up)
	go func() { _, _ = io.Copy(up, c); up.Close() }()
	_, _ = io.Copy(c, up)
	c.Close()
}

func (p *stallProxy) stall() {
	p.stalled.Store(true)
	p.closeAll() // the open connections die with the host
}

// While the database doesn't answer, every connection attempt hangs and every broken
// connection's cleanup hangs too. Lookups and readiness must both work again within seconds
// once it's back: not after pgx's 2-minute connect default (hung attempts filling the pool),
// and not after the 15 s a pool slot stays taken while pgx closes a broken connection (a
// one-connection probe pool failed readiness for 16 s here).
func TestPoolRecoversQuicklyAfterADatabaseStall(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	dbURL := freshDatabase(t, ctx)
	conn, err := store.Connect(ctx, dbURL)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close(ctx)
	set, err := content.Read(filepath.Join("..", "..", "..", "..", "data"))
	if err != nil {
		t.Fatal(err)
	}
	migrateAndLoad(t, ctx, conn, set)

	u, _ := url.Parse(dbURL)
	proxy := newStallProxy(t, u.Host)
	u.Host = proxy.ln.Addr().String()
	db, err := store.Open(ctx, u.String(), 2, schemaVersion(t), content.ThisBuild().Key())
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	v := validate.New(db, 64, 500)
	// Both paths, each with its own deadline: the probe connection (Ready) and the pool (Validate).
	check := func(timeout time.Duration) error {
		ready := func() error {
			c, cancel := context.WithTimeout(ctx, timeout)
			defer cancel()
			return db.Ready(c)
		}
		lookup := func() error {
			c, cancel := context.WithTimeout(ctx, timeout)
			defer cancel()
			_, err := v.Validate(c, "country", "י", "ישראל")
			return err
		}
		return errors.Join(ready(), lookup())
	}
	if err := check(5 * time.Second); err != nil {
		t.Fatalf("before the stall: %v", err)
	}

	proxy.stall()
	for i := 0; i < 4; i++ { // more attempts than pool slots: each leaves a hung connect behind
		if err := check(500 * time.Millisecond); err == nil {
			t.Fatal("a check succeeded while the database was unreachable")
		}
	}
	proxy.stalled.Store(false)
	recovered := time.Now()
	deadline := recovered.Add(5 * time.Second)
	for {
		err := check(time.Second)
		if err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("still failing %s after the database came back: %v", time.Since(recovered).Round(time.Millisecond), err)
		}
		time.Sleep(200 * time.Millisecond)
	}
	t.Logf("serving again %s after the database came back", time.Since(recovered).Round(time.Millisecond))
}

func TestMigrationLockSerializesRuns(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	dbURL := freshDatabase(t, ctx)
	first, err := store.Connect(ctx, dbURL)
	if err != nil {
		t.Fatal(err)
	}
	defer first.Close(ctx)
	second, err := store.Connect(ctx, dbURL)
	if err != nil {
		t.Fatal(err)
	}
	defer second.Close(ctx)

	unlock, err := migrate.Lock(ctx, first)
	if err != nil {
		t.Fatal(err)
	}
	short, cancelShort := context.WithTimeout(ctx, 300*time.Millisecond)
	defer cancelShort()
	if _, err := migrate.Lock(short, second); err == nil {
		t.Fatal("a second run took the lock while the first held it")
	}
	unlock()
	// pgx closes a connection whose query was cancelled, so the next run gets a new one.
	third, err := store.Connect(ctx, dbURL)
	if err != nil {
		t.Fatal(err)
	}
	defer third.Close(ctx)
	unlockThird, err := migrate.Lock(ctx, third)
	if err != nil {
		t.Fatalf("lock after release: %v", err)
	}
	unlockThird()
}

func TestEditedMigrationIsRejected(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	conn, err := store.Connect(ctx, freshDatabase(t, ctx))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close(ctx)
	ms, _ := migrate.Embedded()
	if _, err := migrate.Up(ctx, conn, ms, quiet); err != nil {
		t.Fatal(err)
	}
	ms[0].Checksum = "edited"
	if _, err := migrate.Up(ctx, conn, ms, quiet); err == nil || !strings.Contains(err.Error(), "changed after it was applied") {
		t.Errorf("Up() with an edited migration: err = %v", err)
	}
}
