package validate

import (
	"context"
	"errors"
	"maps"
	"slices"
	"strings"
	"testing"

	"github.com/levtovhaim/rarebit/apps/validator/internal/hebrew"
)

// fakeStore holds entries per category, keyed the way the real store indexes them.
type fakeStore struct {
	words       map[string][]string // category -> entries
	refuses     map[string][]string // category -> the categories it refuses
	err         error
	refusedErr  error // only InRefused fails
	randomCalls int   // RandomWords calls
}

func (f *fakeStore) CategoryExists(_ context.Context, c string) (bool, error) {
	_, ok := f.words[c]
	return ok, f.err
}

func (f *fakeStore) find(c string, keyOf func(string) (string, error), want string) (string, bool, error) {
	if f.err != nil {
		return "", false, f.err
	}
	for _, w := range f.words[c] {
		if k, _ := keyOf(w); k == want {
			return w, true, nil
		}
	}
	return "", false, nil
}

func (f *fakeStore) FindByKey(_ context.Context, c, key string) (string, bool, error) {
	return f.find(c, hebrew.Normalize, key)
}

func (f *fakeStore) FindBySpellingKey(_ context.Context, c, sk string) (Candidate, bool, error) {
	w, found, err := f.find(c, func(w string) (string, error) {
		if k, _ := hebrew.Normalize(w); len([]rune(k)) < 3 {
			return "", nil
		}
		return hebrew.SpellingKey(w)
	}, sk)
	k, _ := hebrew.Normalize(w)
	return Candidate{Word: w, Key: k}, found, err
}

func (f *fakeStore) InRefused(ctx context.Context, c, key, sk string) (bool, error) {
	if err := errors.Join(f.err, f.refusedErr); err != nil {
		return false, err
	}
	for _, refused := range f.refuses[c] {
		if _, found, _ := f.FindByKey(ctx, refused, key); found {
			return true, nil
		}
		if sk == "" {
			continue
		}
		if _, found, _ := f.FindBySpellingKey(ctx, refused, sk); found {
			return true, nil
		}
	}
	return false, nil
}

func (f *fakeStore) FuzzyCandidates(_ context.Context, c, first string, minLen, maxLen, limit int) ([]Candidate, error) {
	if f.err != nil {
		return nil, f.err
	}
	var out []Candidate
	for _, w := range f.words[c] {
		k, _ := hebrew.Normalize(w)
		r := []rune(k)
		if string(r[0]) == first && len(r) >= minLen && len(r) <= maxLen && len(out) < limit {
			out = append(out, Candidate{Word: w, Key: k})
		}
	}
	return out, nil
}

// RandomWords returns the entries in list order: the order is the store's business, and the
// Postgres tests check it's random.
func (f *fakeStore) RandomWords(_ context.Context, c, first string, limit int) ([]string, error) {
	f.randomCalls++
	if f.err != nil {
		return nil, f.err
	}
	var out []string
	for _, w := range f.words[c] {
		if k, _ := hebrew.Normalize(w); strings.HasPrefix(k, first) && len(out) < limit {
			out = append(out, w)
		}
	}
	return out, nil
}

func TestValidate(t *testing.T) {
	store := &fakeStore{words: map[string][]string{
		"country": {"ישראל", "צרפת", "פריז"},
		"plant":   {"שולחן"}, // not a plant, but it exercises the spelling rule
	}}
	v := New(store, 64, 500)
	tests := []struct {
		name, category, letter, answer string
		want                           Outcome
	}{
		{"exact with niqqud", "country", "י", "יִשְׂרָאֵל", Outcome{Result: Valid, Match: "exact", Entry: "ישראל", Key: "ישראל"}},
		{"variant spelling", "plant", "ש", "שלחן", Outcome{Result: Valid, Match: "variant", Entry: "שולחן", Key: "שולחנ"}},
		{"one-letter typo", "country", "פ", "פאריז", Outcome{Result: Valid, Match: "fuzzy", Entry: "פריז", Key: "פריז"}},
		{"not in the list", "country", "צ", "צ'ילה", Outcome{Result: Unknown, Key: "צילה"}},
		{"wrong letter", "country", "א", "ישראל", Outcome{Result: Invalid, Reason: "wrong_letter", Key: "ישראל"}},
		{"empty after normalizing", "country", "א", "?!", Outcome{Result: Invalid, Reason: "empty"}},
		{"too long", "country", "א", string(make([]rune, 65)), Outcome{Result: Invalid, Reason: "too_long"}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := v.Validate(context.Background(), tt.category, tt.letter, tt.answer)
			if err != nil {
				t.Fatalf("Validate() error: %v", err)
			}
			if got != tt.want {
				t.Errorf("Validate() = %+v, want %+v", got, tt.want)
			}
		})
	}
}

// A word of a refused category is wrong with a reason of its own and no vote (ADR 0194): after the
// category's own words and their spelling variants, before the typo match. The whole answer only.
func TestValidateRefuses(t *testing.T) {
	store := &fakeStore{
		words: map[string][]string{
			"food":  {"פלאפל", "חלה", "אורז לבן", "עוגת תפוחים", "חרדל", "בריוש"},
			"plant": {"פלפל", "חסה", "אורז", "תפוחים", "חרדל", "ברוש", "עגבנייה", "גת"},
			"fruit": {"תות"},
		},
		refuses: map[string][]string{"food": {"plant", "fruit"}},
	}
	v := New(store, 64, 500)
	refused := func(key string) Outcome { return Outcome{Result: Invalid, Reason: Refused, Key: key} }
	for _, tt := range []struct {
		name, category, letter, answer string
		want                           Outcome
	}{
		{"a plant", "food", "א", "אורז", refused("אורז")},
		{"a plant with niqqud", "food", "א", "אֹרֶז", refused("ארז")},
		{"a spelling variant of a plant", "food", "ע", "עגבניה", refused("עגבניה")},
		{"a two-letter plant", "food", "ג", "גת", refused("גת")},
		{"a word of the second refused category", "food", "ת", "תות", refused("תות")},
		{"a plant one letter from a dish", "food", "פ", "פלפל", refused("פלפל")},
		{"a three-letter plant one letter from a dish", "food", "ח", "חסה", refused("חסה")},
		{"a dish that starts with a plant", "food", "א", "אורז לבן", Outcome{Result: Valid, Match: "exact", Entry: "אורז לבן", Key: "אורזלבנ"}},
		{"a dish that holds a plant", "food", "ע", "עוגת תפוחים", Outcome{Result: Valid, Match: "exact", Entry: "עוגת תפוחים", Key: "עוגתתפוחימ"}},
		{"a dish nobody listed, with a plant in it", "food", "א", "אורז ורוד", Outcome{Result: Unknown, Key: "אורזורוד"}},
		{"in both lists: the category's own word wins", "food", "ח", "חרדל", Outcome{Result: Valid, Match: "exact", Entry: "חרדל", Key: "חרדל"}},
		{"a plant that spells a dish without its yod: the dish wins", "food", "ב", "ברוש", Outcome{Result: Valid, Match: "variant", Entry: "בריוש", Key: "בריוש"}},
		{"a typo of a dish", "food", "פ", "פלאפן", Outcome{Result: Valid, Match: "fuzzy", Entry: "פלאפל", Key: "פלאפל"}},
		{"a typo of a plant isn't the plant", "food", "ע", "עגבנחה", Outcome{Result: Unknown, Key: "עגבנחה"}},
		{"in the refused category itself", "plant", "א", "אורז", Outcome{Result: Valid, Match: "exact", Entry: "אורז", Key: "אורז"}},
		{"a category that refuses nothing", "fruit", "א", "אורז", Outcome{Result: Unknown, Key: "אורז"}},
		{"the wrong letter is said first", "food", "ב", "אורז", Outcome{Result: Invalid, Reason: "wrong_letter", Key: "אורז"}},
	} {
		t.Run(tt.name, func(t *testing.T) {
			got, err := v.Validate(context.Background(), tt.category, tt.letter, tt.answer)
			if err != nil {
				t.Fatalf("Validate() error: %v", err)
			}
			if got != tt.want {
				t.Errorf("Validate(%q) = %+v, want %+v", tt.answer, got, tt.want)
			}
		})
	}

	boom := errors.New("db down")
	store.refusedErr = boom
	if out, err := v.Validate(context.Background(), "food", "א", "אורז"); !errors.Is(err, boom) {
		t.Errorf("Validate() with a failing InRefused = %+v, %v; want %v", out, err, boom)
	}
}

// A misspelled answer that matches an entry gets the entry's key, the one its correct spelling
// gets: the game counts answers with the same key as the same answer, so a typo of a common
// answer shares its points instead of scoring as unique. An unknown answer keeps its own key.
func TestValidateMatchesShareTheEntryKey(t *testing.T) {
	v := New(&fakeStore{words: map[string][]string{
		"country": {"פריז"},
		"plant":   {"שולחן"},
	}}, 64, 500)
	for _, tt := range []struct{ category, letter, entry, misspelled, match string }{
		{"country", "פ", "פריז", "פאריז", "fuzzy"},
		{"plant", "ש", "שולחן", "שלחן", "variant"},
	} {
		t.Run(tt.match, func(t *testing.T) {
			want, _ := hebrew.Normalize(tt.entry)
			exact, err := v.Validate(context.Background(), tt.category, tt.letter, tt.entry)
			if err != nil || exact.Match != "exact" || exact.Key != want {
				t.Fatalf("Validate(%q) = %+v, %v; want an exact match with key %q", tt.entry, exact, err, want)
			}
			got, err := v.Validate(context.Background(), tt.category, tt.letter, tt.misspelled)
			if err != nil || got.Match != tt.match || got.Entry != tt.entry {
				t.Fatalf("Validate(%q) = %+v, %v; want a %s match on %q", tt.misspelled, got, err, tt.match, tt.entry)
			}
			if got.Key != exact.Key {
				t.Errorf("Validate(%q).Key = %q, want the entry's key %q, as its correct spelling gets", tt.misspelled, got.Key, exact.Key)
			}
		})
	}
}

func TestValidateRequestErrors(t *testing.T) {
	v := New(&fakeStore{words: map[string][]string{"country": {"ישראל"}}}, 64, 500)
	tests := []struct {
		name, category, letter string
		want                   error
	}{
		{"unknown category", "planet", "א", ErrUnknownCategory},
		{"category with a NUL", "\x00", "א", ErrUnknownCategory},
		{"category in capitals", "Country", "א", ErrUnknownCategory},
		{"category too long", "c" + strings.Repeat("x", 64), "א", ErrUnknownCategory},
		{"final-form letter", "country", "ם", ErrBadLetter},
		{"two letters", "country", "אב", ErrBadLetter},
		{"latin letter", "country", "a", ErrBadLetter},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if _, err := v.Validate(context.Background(), tt.category, tt.letter, "אבג"); !errors.Is(err, tt.want) {
				t.Errorf("Validate() error = %v, want %v", err, tt.want)
			}
		})
	}
}

// A malformed id must be rejected before any query: with a failing store, a query would
// surface as the store's error instead of ErrUnknownCategory.
func TestValidateRejectsMalformedCategoriesWithoutAQuery(t *testing.T) {
	v := New(&fakeStore{words: map[string][]string{}, err: errors.New("db down")}, 64, 500)
	for _, c := range []string{"\x00", "", "Country", "c" + strings.Repeat("x", 64), "a b"} {
		if _, err := v.Validate(context.Background(), c, "א", "אבג"); !errors.Is(err, ErrUnknownCategory) {
			t.Errorf("Validate(category %q) error = %v, want ErrUnknownCategory", c, err)
		}
	}
}

func TestValidateStoreErrorsPropagate(t *testing.T) {
	boom := errors.New("db down")
	v := New(&fakeStore{words: map[string][]string{"country": {}}, err: boom}, 64, 500)
	if _, err := v.Validate(context.Background(), "country", "א", "אבג"); !errors.Is(err, boom) {
		t.Errorf("Validate() error = %v, want %v", err, boom)
	}
}

func TestSuggest(t *testing.T) {
	store := &fakeStore{words: map[string][]string{
		"country": {"נורווגיה", "פרו"},
		"company": {"וולוו"},
		"animal":  {"כלבה", "ממותה"},
		"tie":     {"אבגדה", "אבגדו"}, // the store's order is alphabetical, as in Postgres
		"food":    {"פלאפל", "אורז לבן"},
		"plant":   {"פלפלת"}, // two edits from the dish
	}, refuses: map[string][]string{"food": {"plant"}}}
	v := New(store, 64, 500)
	tests := []struct {
		name, category, letter, answer, want string
	}{
		{"two edits, a spelling the matcher misses (ב for וו)", "country", "נ", "נורבגיה", "נורווגיה"},
		{"two edits: a letter extra and one wrong", "company", "ו", "ובולבו", "וולוו"},
		{"one edit is already a valid typo, so nothing to suggest", "animal", "מ", "ממוטה", ""},
		{"an exact answer gets nothing", "country", "נ", "נורווגיה", ""},
		{"three edits is too far", "country", "נ", "נורבגיזז", ""},
		{"four letters allow one edit, not two", "animal", "כ", "כלזז", ""},
		{"three letters get nothing", "country", "פ", "פרא", ""},
		{"the wrong letter gets nothing", "country", "א", "נורבגיה", ""},
		{"ties go to the first entry", "tie", "א", "אבגזז", "אבגדה"},
		{"a refused word gets nothing", "food", "פ", "פלפלת", ""},
		{"a word just as far that isn't refused does", "food", "פ", "פלפלז", "פלאפל"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := v.Suggest(context.Background(), tt.category, tt.letter, tt.answer)
			if err != nil {
				t.Fatalf("Suggest() error: %v", err)
			}
			if got != tt.want {
				t.Errorf("Suggest(%q) = %q, want %q", tt.answer, got, tt.want)
			}
		})
	}
}

func TestSuggestErrors(t *testing.T) {
	v := New(&fakeStore{words: map[string][]string{"country": {"ישראל"}}}, 64, 500)
	if _, err := v.Suggest(context.Background(), "planet", "א", "אבגד"); !errors.Is(err, ErrUnknownCategory) {
		t.Errorf("Suggest() unknown category error = %v, want ErrUnknownCategory", err)
	}
	boom := errors.New("db down")
	v = New(&fakeStore{words: map[string][]string{"country": {}}, err: boom}, 64, 500)
	if _, err := v.Suggest(context.Background(), "country", "א", "אבגדה"); !errors.Is(err, boom) {
		t.Errorf("Suggest() store error = %v, want %v", err, boom)
	}
}

func TestWords(t *testing.T) {
	store := &fakeStore{words: map[string][]string{
		"fruit":     {"אגס", "בננה", "אֲנָנָס", "אפרסק"}, // niqqud: the key's first letter counts
		"vegetable": {"אפונה"},
	}}
	v := New(store, 64, 500)
	tests := []struct {
		name, category, letter string
		count                  int
		want                   []string
	}{
		{"the letter's entries, up to the count", "fruit", "א", 2, []string{"אגס", "אֲנָנָס"}},
		{"fewer than the count: all of them", "fruit", "א", 8, []string{"אגס", "אֲנָנָס", "אפרסק"}},
		{"one entry", "fruit", "ב", 8, []string{"בננה"}},
		{"none for the letter", "fruit", "ג", 8, nil},
		{"only the category's own", "vegetable", "א", 8, []string{"אפונה"}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := v.Words(context.Background(), tt.category, tt.letter, tt.count)
			if err != nil {
				t.Fatalf("Words() error: %v", err)
			}
			if !slices.Equal(got, tt.want) {
				t.Errorf("Words() = %q, want %q", got, tt.want)
			}
			// What a bot answers with must be accepted: each entry is an exact match.
			for _, w := range got {
				if out, err := v.Validate(context.Background(), tt.category, tt.letter, w); err != nil || out.Result != Valid || out.Match != "exact" {
					t.Errorf("Validate(%q) = %+v, %v; want valid exact", w, out, err)
				}
			}
		})
	}
	before := store.randomCalls
	if got, err := v.Words(context.Background(), "fruit", "א", 0); err != nil || got != nil {
		t.Errorf("Words(count 0) = %q, %v; want nothing", got, err)
	}
	if store.randomCalls != before {
		t.Error("Words(count 0) queried the store")
	}
}

// Words checks the letter and the category as Validate does, before picking anything.
func TestWordsRequestErrors(t *testing.T) {
	store := &fakeStore{words: map[string][]string{"fruit": {"אגס"}}}
	v := New(store, 64, 500)
	tests := []struct {
		name, category, letter string
		want                   error
	}{
		{"unknown category", "planet", "א", ErrUnknownCategory},
		{"category with a NUL", "\x00", "א", ErrUnknownCategory},
		{"category in capitals", "Fruit", "א", ErrUnknownCategory},
		{"final-form letter", "fruit", "ם", ErrBadLetter},
		{"two letters", "fruit", "אב", ErrBadLetter},
		{"no letter", "fruit", "", ErrBadLetter},
		{"latin letter", "fruit", "a", ErrBadLetter},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got, err := v.Words(context.Background(), tt.category, tt.letter, 3); !errors.Is(err, tt.want) || got != nil {
				t.Errorf("Words() = %q, %v; want %v", got, err, tt.want)
			}
		})
	}
	if store.randomCalls != 0 {
		t.Errorf("RandomWords was called %d times for refused requests", store.randomCalls)
	}
	failing := &fakeStore{words: map[string][]string{}, err: errors.New("db down")}
	if _, err := New(failing, 64, 500).Words(context.Background(), "a b", "א", 3); !errors.Is(err, ErrUnknownCategory) {
		t.Errorf("Words(malformed category) with a failing store = %v, want ErrUnknownCategory (no query)", err)
	}
	boom := errors.New("db down")
	if _, err := New(&fakeStore{words: map[string][]string{"fruit": {}}, err: boom}, 64, 500).Words(context.Background(), "fruit", "א", 3); !errors.Is(err, boom) {
		t.Errorf("Words() store error = %v, want %v", err, boom)
	}
}

func TestEdits(t *testing.T) {
	tests := []struct {
		a, b string
		want int
	}{
		{"", "", 0},
		{"אבג", "", 3},
		{"", "אבג", 3},
		{"אבג", "אבג", 0},
		{"אב", "בא", 1},            // a swap of neighbours counts one
		{"ממוטה", "ממותה", 1},      // one letter replaced
		{"נורבגיה", "נורווגיה", 2}, // one replaced, one added
		{"ובולבו", "וולוו", 2},     // one removed, one replaced
		{"אבגד", "דגבא", 3},        // the outer letters replaced, the middle two swapped
	}
	for _, tt := range tests {
		if got := edits([]rune(tt.a), []rune(tt.b)); got != tt.want {
			t.Errorf("edits(%q, %q) = %d, want %d", tt.a, tt.b, got, tt.want)
		}
	}
}

// A typo search compares at most the limit of entries, the first ones alphabetically, and
// reports a cut only when its band holds more: a band that fills the limit exactly loses nothing.
func TestFuzzyCandidatesTruncated(t *testing.T) {
	store := &fakeStore{words: map[string][]string{ // alphabetical, as the store returns them
		// Four letters: the typo band of a four-letter answer (3 to 5 letters).
		"four": {"אבגד", "אבגה", "אחחח"},
		// Seven letters: outside a five-letter answer's typo band (4 to 6), inside its
		// suggestion band (3 to 7), so only Suggest's own search sees them.
		"seven": {"אבגדהזח", "אבגדהזט", "אחחחחחח"},
	}}
	tests := []struct {
		name     string
		suggest  bool
		category string
		answer   string
		limit    int
		want     string         // the matched or suggested entry; "" for none
		wantCuts map[string]int // reports by use
	}{
		{"match: more entries than the limit, the one after the cut can't match", false, "four", "אחחט", 2, "", map[string]int{"match": 1}},
		{"match: exactly the limit", false, "four", "אחחט", 3, "אחחח", map[string]int{}},
		{"match: fewer than the limit", false, "four", "אחחט", 4, "אחחח", map[string]int{}},
		{"suggest: more entries than the limit, the one after the cut can't be offered", true, "seven", "אחחחח", 2, "", map[string]int{"suggest": 1}},
		{"suggest: exactly the limit", true, "seven", "אחחחח", 3, "אחחחחחח", map[string]int{}},
		{"suggest: fewer than the limit", true, "seven", "אחחחח", 4, "אחחחחחח", map[string]int{}},
		// Suggest validates first: a four-letter answer's typo band is cut before its own search is.
		{"suggest after a cut match search", true, "four", "אטטט", 2, "", map[string]int{"match": 1, "suggest": 1}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			v := New(store, 64, tt.limit)
			cuts := map[string]int{}
			v.OnTruncated(func(c Truncation) {
				cuts[c.Use]++
				if c.Category != tt.category || c.Letter != "א" || c.Limit != tt.limit {
					t.Errorf("Truncation = %+v, want category %q, letter א, limit %d", c, tt.category, tt.limit)
				}
			})
			var got string
			if tt.suggest {
				var err error
				if got, err = v.Suggest(context.Background(), tt.category, "א", tt.answer); err != nil {
					t.Fatalf("Suggest() error: %v", err)
				}
			} else {
				out, err := v.Validate(context.Background(), tt.category, "א", tt.answer)
				if err != nil {
					t.Fatalf("Validate() error: %v", err)
				}
				got = out.Entry
			}
			if got != tt.want {
				t.Errorf("entry = %q, want %q", got, tt.want)
			}
			if !maps.Equal(cuts, tt.wantCuts) {
				t.Errorf("truncations = %v, want %v", cuts, tt.wantCuts)
			}
		})
	}
}

// Without a function set, a cut search still answers from the first entries.
func TestFuzzyCandidatesTruncatedWithoutHook(t *testing.T) {
	v := New(&fakeStore{words: map[string][]string{"four": {"אבגד", "אבגה", "אחחח"}}}, 64, 2)
	out, err := v.Validate(context.Background(), "four", "א", "אבגז")
	if err != nil {
		t.Fatalf("Validate() error: %v", err)
	}
	if out.Result != Valid || out.Entry != "אבגד" {
		t.Errorf("Validate() = %+v, want a fuzzy match on אבגד", out)
	}
}
