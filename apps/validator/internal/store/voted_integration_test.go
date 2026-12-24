//go:build integration

package store_test

import (
	"context"
	"crypto/sha256"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"

	"github.com/levtovhaim/rarebit/apps/validator/internal/content"
	"github.com/levtovhaim/rarebit/apps/validator/internal/hebrew"
	"github.com/levtovhaim/rarebit/apps/validator/internal/migrate"
	"github.com/levtovhaim/rarebit/apps/validator/internal/store"
)

// votedDB is a migrated database with the real word lists, its partitions, and the roles of a deployment.
type votedDB struct {
	t        *testing.T
	ctx      context.Context
	owner    *pgx.Conn // migrate's
	readerAs string    // the URL serve connects with
	writerAs string    // the URL ingest connects with
	set      content.Set
	added    int
}

func newVotedDB(t *testing.T, ctx context.Context) *votedDB {
	t.Helper()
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
	reader := newRole(t, ctx, admin, "it_reader", "")
	writer := newRole(t, ctx, admin, "it_ingest", "")
	dbURL := freshDatabaseWith(t, ctx, " OWNER "+owner.name)
	conn, err := store.Connect(ctx, as(t, dbURL, owner))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.Close(context.Background()) })
	set, err := content.Read(filepath.Join("..", "..", "..", "..", "data"))
	if err != nil {
		t.Fatal(err)
	}
	migrateAndLoad(t, ctx, conn, set)
	if _, err := migrate.MaintainPartitions(ctx, conn); err != nil {
		t.Fatal(err)
	}
	if err := migrate.GrantReader(ctx, conn, reader.name); err != nil {
		t.Fatal(err)
	}
	// It checks the writer role can do nothing with the new view or column but insert
	if err := migrate.GrantWriter(ctx, conn, writer.name); err != nil {
		t.Fatal(err)
	}
	return &votedDB{t: t, ctx: ctx, owner: conn, readerAs: as(t, dbURL, reader), writerAs: as(t, dbURL, writer), set: set}
}

// add stores one answer. typed "" is none kept.
func (d *votedDB) add(at time.Time, category, verdict, key, typed string) {
	d.t.Helper()
	d.added++
	h := sha256.Sum256([]byte(strconv.Itoa(d.added)))
	var word *string
	if typed != "" {
		word = &typed
	}
	if _, err := d.owner.Exec(d.ctx, `INSERT INTO ingest.answers (answered_at, answer_hash, category, letter, answer_key, verdict, typed)
		VALUES ($1, $2, $3, 'א', $4, $5, $6)`, at, h[:], category, key, verdict, word); err != nil {
		d.t.Fatalf("%s %q at %s: %v", category, typed, at, err)
	}
}

// voted stores a word a room accepted, once per hour given.
func (d *votedDB) voted(category, typed string, hours ...time.Time) {
	d.t.Helper()
	key, err := hebrew.Normalize(typed)
	if err != nil {
		d.t.Fatal(err)
	}
	for _, at := range hours {
		d.add(at, category, "accepted", key, typed)
	}
}

// TestVotedWords: what serve publishes of the words players voted in (ADR 0195), read as the validator's own
// read-only role: words accepted in two separate games or more, up to yesterday, that the category doesn't have, and
// never what could be a real person's name. The role still can't read a row.
func TestVotedWords(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	d := newVotedDB(t, ctx)
	db := openStore(t, ctx, d.readerAs, 2, schemaVersion(t), content.ThisBuild())
	if words, err := db.VotedWords(ctx); err != nil || words == nil || len(words) != 0 {
		t.Fatalf("VotedWords() with no answer = %v, %v; want none", words, err)
	}

	now := time.Now().UTC()
	today := time.Date(now.Year(), now.Month(), now.Day(), 0, 0, 0, 0, time.UTC)
	morning, noon, evening := today.Add(-14*time.Hour), today.Add(-12*time.Hour), today.Add(-time.Hour) // yesterday

	// Published: two hours are two games
	d.voted("object", "זרבובית פלא", morning, noon)
	d.voted("object", "כף הפוכה", morning, morning, noon, evening) // two players of one game, and two games more
	d.voted("country", "חיפה", morning, noon)                      // a list word, but of another category
	d.voted("object", "כיסא דוד", morning, noon)                   // one name in it, a first name and a surname both
	d.voted("character", "מפלצת הסלע", morning, noon)
	d.voted("character", "ז'וז'ובינה", morning, noon) // one word is no full name
	d.voted("name", "זרבוביתה", morning, noon)
	d.voted("surname", "זרבוביתון", morning, noon)
	d.voted("city", "גבעת-הגמד", evening) // the spelling used most, of one word's
	d.voted("city", "גבעת הגמד", morning, noon)
	want := map[string]map[string]int64{
		"object":    {"זרבובית פלא": 2, "כף הפוכה": 3, "כיסא דוד": 2},
		"country":   {"חיפה": 2},
		"character": {"מפלצת הסלע": 2, "ז'וז'ובינה": 2},
		"name":      {"זרבוביתה": 2},
		"surname":   {"זרבוביתון": 2},
		"city":      {"גבעת הגמד": 3},
	}

	// Not published
	d.voted("object", "משחק אחד", noon, noon, noon)               // one game, three players
	d.voted("object", "עוד היום", noon, today)                    // the second game is today's
	d.voted("object", "שעון מקדים", noon, today.AddDate(0, 1, 0)) // or a clock's that runs ahead
	d.voted("country", "ישראל", morning, noon)                    // on the list
	d.voted("country", "ארצותהברית", morning, noon)               // on the list, written with a space
	d.voted("country", "אטליה", morning, noon)                    // on the list as איטליה: one spelling key
	d.voted("character", "דוד הענק", morning, noon)               // a first name and a word: could be a person
	d.voted("character", "ענק-אברהם", morning, noon)              // whatever joins them, whichever comes first
	d.voted("character", "ענקאברהם", evening)                     // and with one spelling of it that hides it
	d.voted("nosuch", "מילה כלשהי", morning, noon)                // a category nobody has
	d.voted("retired-one", "מילה כלשהי", morning, noon)           // or has any more
	// In a category of names, whatever isn't one word, names on the lists or not
	d.voted("name", "זרבובית פלא", morning, noon)
	d.voted("boy-name", "זרבובית-פלא", morning, noon)
	d.voted("girl-name", "זרבובית פלאית", morning, noon)
	d.voted("surname", "זרבובית-הפלא", morning, noon)
	d.voted("surname", "זרבוביתהפלא", evening)
	// Anywhere else, a first name and a surname
	d.voted("object", "דוד כהן", morning, noon)
	d.voted("object", "כהן-דוד", morning, noon)
	d.voted("object", "דוד דוד", morning, noon) // one word that's both, twice
	d.voted("city", "הרחוב של דוד המלך כהן", morning, noon)
	d.voted("country", "ארץ דוד כהן", morning)
	d.voted("country", "ארץדודכהן", noon, evening) // with one spelling of it that hides it
	d.voted("city", "משה סימן טוב", morning, noon) // a surname of two words, neither a name by itself
	d.voted("city", "סימן טוב משה", morning, noon)
	for _, at := range []time.Time{morning, noon} {
		d.add(at, "object", "accepted", "בליכתיב", "")     // from an ingest that kept no typed word
		d.add(at, "object", "rejected", "", "")            // nobody voted for it
		d.add(at, "famous", "accepted", "ישראלישראלי", "") // a real person's name is never kept
		d.add(at, "object", "accepted", "", "")            // digits, say: no key, no word
		d.add(at, "object", "valid", "כיסא", "")           // the list's own
	}
	d.voted("object", "פעם בכתב", morning)           // one game with a typed word
	d.add(noon, "object", "accepted", "פעמבכתב", "") // and one without: one game that says how it's written
	if _, err := d.owner.Exec(ctx, "INSERT INTO categories (id, name, kind, retired_at) VALUES ('retired-one', 'ישן', 'regular', now())"); err != nil {
		t.Fatal(err)
	}

	words, err := db.VotedWords(ctx)
	if err != nil || !reflect.DeepEqual(words, want) {
		t.Errorf("VotedWords() = %v (%v), want %v", words, err, want)
	}

	t.Run("a word that's added to the list leaves it", func(t *testing.T) {
		set := d.set
		set.Categories = slices.Clone(set.Categories)
		i := slices.IndexFunc(set.Categories, func(c content.Category) bool { return c.ID == "city" })
		set.Categories[i].Lists = append(slices.Clone(set.Categories[i].Lists),
			content.List{Source: "Voted in by players", License: "MIT", Words: []string{"גבעת הגמד"}})
		set.SHA256 = strings.Repeat("0", 64)
		migrateAndLoad(t, ctx, d.owner, set)
		words, err := db.VotedWords(ctx)
		if err != nil || words["city"] != nil || len(words["object"]) != 3 {
			t.Errorf("VotedWords() = %v (%v), want no city", words, err)
		}
	})

	// docs/runbooks/validator.md → Words players voted in: a private person's name, or abuse, goes this way
	t.Run("a word a person takes out of the database leaves it", func(t *testing.T) {
		tag, err := d.owner.Exec(ctx, "UPDATE ingest.answers SET typed = NULL WHERE category = 'object' AND answer_key = translate('כף הפוכה', 'ךםןףץ ''׳-', 'כמנפצ')")
		if err != nil || tag.RowsAffected() != 4 {
			t.Fatalf("%d rows (%v), want the word's 4", tag.RowsAffected(), err)
		}
		words, err := db.VotedWords(ctx)
		if want := map[string]int64{"זרבובית פלא": 2, "כיסא דוד": 2}; err != nil || !reflect.DeepEqual(words["object"], want) {
			t.Errorf("the object's words = %v (%v), want %v", words["object"], err, want)
		}
		d.voted("object", "כף הפוכה", evening.Add(-time.Hour), evening) // and comes back with two more games
		if words, err := db.VotedWords(ctx); err != nil || words["object"]["כף הפוכה"] != 2 {
			t.Errorf("the object's words = %v (%v), want the word back, with 2 games", words["object"], err)
		}
	})

	t.Run("nobody reads more than that", func(t *testing.T) {
		readerConn, err := pgx.Connect(ctx, d.readerAs)
		if err != nil {
			t.Fatal(err)
		}
		defer readerConn.Close(ctx)
		var columns []string
		if err := readerConn.QueryRow(ctx, `SELECT array_agg(column_name::text ORDER BY ordinal_position)
			FROM information_schema.columns WHERE table_name = 'voted_words'`).Scan(&columns); err != nil {
			t.Fatal(err)
		}
		if want := []string{"category", "word", "games"}; !slices.Equal(columns, want) {
			t.Errorf("the view's columns = %v, want %v: no time, no key, no hash", columns, want)
		}
		for _, stmt := range []string{
			"SELECT count(*) FROM ingest.answers",
			"SELECT typed FROM ingest.answers",
			"CREATE VIEW more AS SELECT * FROM voted_words",
		} {
			_, err := readerConn.Exec(ctx, stmt)
			wantDenied(t, stmt, err)
		}
		writerConn, err := pgx.Connect(ctx, d.writerAs)
		if err != nil {
			t.Fatal(err)
		}
		defer writerConn.Close(ctx)
		for _, stmt := range []string{"SELECT * FROM voted_words", "SELECT typed FROM ingest.answers", "UPDATE ingest.answers SET typed = NULL"} {
			_, err := writerConn.Exec(ctx, stmt)
			wantDenied(t, stmt+" as ingest", err)
		}
	})
}

// What keeps the view fast, read from its plan: it finds the voted answers through their own index, however many
// others there are beside them, and looks up the newest words alone in the lists, each through an index.
func TestVotedWordsStaysFast(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	d := newVotedDB(t, ctx)
	yesterday := time.Now().UTC().Truncate(24*time.Hour).AddDate(0, 0, -1)
	d.voted("object", "כף הפוכה", yesterday, yesterday.Add(time.Hour))
	if _, err := d.owner.Exec(ctx, `INSERT INTO ingest.answers (answered_at, answer_hash, category, letter, answer_key, verdict)
		SELECT $1, sha256(convert_to('valid ' || i, 'UTF8')), 'object', 'כ', 'כיסא', 'valid' FROM generate_series(1, 30000) AS i`, yesterday); err != nil {
		t.Fatal(err)
	}
	if _, err := d.owner.Exec(ctx, "ANALYZE ingest.answers"); err != nil {
		t.Fatal(err)
	}
	var view string
	if err := d.owner.QueryRow(ctx, "SELECT pg_get_viewdef('voted_words'::regclass)").Scan(&view); err != nil {
		t.Fatal(err)
	}
	rows, err := d.owner.Query(ctx, "EXPLAIN "+view)
	if err != nil {
		t.Fatal(err)
	}
	lines, err := pgx.CollectRows(rows, pgx.RowTo[string])
	if err != nil {
		t.Fatal(err)
	}
	plan, part := strings.Join(lines, "\n"), yesterday.Format("answers_y2006m01")
	if !strings.Contains(plan, part+"_category_answer_key_idx") || strings.Contains(plan, "Seq Scan on "+part) {
		t.Errorf("the view reads all of %s, not its index:\n%s", part, plan)
	}
	if strings.Contains(plan, "Seq Scan on words") {
		t.Errorf("the view reads all of the lists for a word, not their indexes:\n%s", plan)
	}
	// In a plan the step that runs first is the lower one
	if look, sort := strings.Index(plan, "Subquery Scan on v"), strings.Index(plan, "Sort"); look < 0 || sort < look {
		t.Errorf("the view looks at the lists for every voted word before it sorts them, not for the newest alone:\n%s", plan)
	}
}

// The 200 words voted in last: older ones never hide a new one.
func TestVotedWordsCap(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	d := newVotedDB(t, ctx)
	db := openStore(t, ctx, d.readerAs, 2, schemaVersion(t), content.ThisBuild())
	now := time.Now().UTC()
	yesterday := time.Date(now.Year(), now.Month(), now.Day(), 0, 0, 0, 0, time.UTC).AddDate(0, 0, -1)
	letters := []rune("אבגדהזחטכלמנסעפצקרשת")
	for i := range 210 {
		word := "צצצצ" + string([]rune{letters[i%20], letters[i/20], 'ת'})
		d.voted("object", word, yesterday.Add(-24*time.Hour), yesterday.Add(-time.Hour))
	}
	d.voted("object", "החדשה ביותר", yesterday, yesterday.Add(time.Hour))
	words, err := db.VotedWords(ctx)
	if err != nil || len(words["object"]) != 200 || words["object"]["החדשה ביותר"] != 2 {
		t.Errorf("%d words, the newest %d games (%v); want 200 and 2", len(words["object"]), words["object"]["החדשה ביותר"], err)
	}
}

// The view reads a word's keys in SQL, the word lists' come from hebrew-normalize: they must agree. Every word of
// every list that a player's could look like is voted into the category city, and the view must leave out exactly
// those the library calls the same word as one of city's, by the key or by the spelling key. Each is typed as one
// word, with no space and no hyphen: the same key, and never a full name.
func TestVotedWordsKeysAreTheLibrarys(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	d := newVotedDB(t, ctx)
	cityKeys, citySpelling := map[string]bool{}, map[string]bool{}
	typed := map[string]string{} // key → the word
	form := regexp.MustCompile(`^[א-ת]+(?:['׳][א-ת]+)*['׳]?$`)
	oneWord := strings.NewReplacer(" ", "", "-", "")
	for _, c := range d.set.Categories {
		for _, l := range c.Lists {
			for _, w := range l.Words {
				k, err := content.Keys(w)
				if err != nil {
					t.Fatal(err)
				}
				if c.ID == "city" {
					cityKeys[k.Key] = true
					if k.SpellingKey != "" {
						citySpelling[k.SpellingKey] = true
					}
				}
				one := oneWord.Replace(w)
				if n := utf8.RuneCountInString(one); n >= 2 && n <= 30 && k.Letters >= 2 && form.MatchString(one) {
					typed[k.Key] = one
				}
			}
		}
	}
	var want, keys, words []string
	bySpelling := 0
	for key, w := range typed {
		keys, words = append(keys, key), append(words, w)
		k, _ := content.Keys(w)
		switch {
		case cityKeys[key]:
		case k.SpellingKey != "" && citySpelling[k.SpellingKey]:
			bySpelling++
		default:
			want = append(want, w)
		}
	}
	if len(want) < 10000 || bySpelling < 100 {
		t.Fatalf("%d words to propose and %d left out by the spelling key alone: too few to say anything", len(want), bySpelling)
	}
	yesterday := time.Now().UTC().Truncate(24*time.Hour).AddDate(0, 0, -1)
	for hour := range 2 {
		if _, err := d.owner.Exec(ctx, `INSERT INTO ingest.answers (answered_at, answer_hash, category, letter, answer_key, verdict, typed)
			SELECT $1, sha256(convert_to(k || $2, 'UTF8')), 'city', 'א', k, 'accepted', w FROM unnest($3::text[], $4::text[]) AS t(k, w)`,
			yesterday.Add(time.Duration(hour)*time.Hour), strconv.Itoa(hour), keys, words); err != nil {
			t.Fatal(err)
		}
	}
	// The view itself, without its cap
	var view string
	if err := d.owner.QueryRow(ctx, "SELECT pg_get_viewdef('voted_words'::regclass)").Scan(&view); err != nil {
		t.Fatal(err)
	}
	uncapped, found := strings.CutSuffix(strings.TrimSpace(view), "LIMIT 200;")
	if !found {
		t.Fatalf("the view doesn't end with its cap: %s", view)
	}
	rows, err := d.owner.Query(ctx, "SELECT word FROM ("+uncapped+") AS v")
	if err != nil {
		t.Fatal(err)
	}
	got, err := pgx.CollectRows(rows, pgx.RowTo[string])
	if err != nil {
		t.Fatal(err)
	}
	slices.Sort(got)
	slices.Sort(want)
	if !slices.Equal(got, want) {
		missing, extra := difference(want, got), difference(got, want)
		t.Errorf("%d words, want %d; missing %v, not expected %v", len(got), len(want), missing[:min(5, len(missing))], extra[:min(5, len(extra))])
	}
}

// difference is what a has and b, sorted, doesn't.
func difference(a, b []string) []string {
	var out []string
	for _, w := range a {
		if _, found := slices.BinarySearch(b, w); !found {
			out = append(out, w)
		}
	}
	return out
}
