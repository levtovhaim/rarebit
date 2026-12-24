package validate_test

import (
	"cmp"
	"context"
	"path/filepath"
	"slices"
	"testing"

	"github.com/levtovhaim/rarebit/apps/validator/internal/content"
	"github.com/levtovhaim/rarebit/apps/validator/internal/hebrew"
	"github.com/levtovhaim/rarebit/apps/validator/internal/validate"
)

// repoStore serves the repository's word lists (data/categories) from memory, with the keys the
// content load computes and the store's order.
type repoStore struct {
	entries map[string][]content.Word // category -> entries in byte order
	refuses map[string][]string
}

func readRepo(t *testing.T) *repoStore {
	t.Helper()
	set, err := content.Read(filepath.Join("..", "..", "..", "..", "data"))
	if err != nil {
		t.Fatal(err)
	}
	s := &repoStore{entries: map[string][]content.Word{}, refuses: map[string][]string{}}
	for _, c := range set.Categories {
		s.refuses[c.ID] = c.Refuses
		for _, l := range c.Lists {
			for _, word := range l.Words {
				w, err := content.Keys(word)
				if err != nil {
					t.Fatal(err)
				}
				s.entries[c.ID] = append(s.entries[c.ID], w)
			}
		}
		slices.SortFunc(s.entries[c.ID], func(a, b content.Word) int { return cmp.Compare(a.Word, b.Word) })
	}
	return s
}

func (s *repoStore) first(category string, match func(content.Word) bool) (validate.Candidate, bool) {
	if i := slices.IndexFunc(s.entries[category], match); i >= 0 {
		return validate.Candidate{Word: s.entries[category][i].Word, Key: s.entries[category][i].Key}, true
	}
	return validate.Candidate{}, false
}

func (s *repoStore) CategoryExists(_ context.Context, category string) (bool, error) {
	return s.entries[category] != nil, nil
}

func (s *repoStore) FindByKey(_ context.Context, category, key string) (string, bool, error) {
	c, found := s.first(category, func(w content.Word) bool { return w.Key == key })
	return c.Word, found, nil
}

func (s *repoStore) FindBySpellingKey(_ context.Context, category, spelling string) (validate.Candidate, bool, error) {
	c, found := s.first(category, func(w content.Word) bool { return w.SpellingKey != "" && w.SpellingKey == spelling })
	return c, found, nil
}

func (s *repoStore) InRefused(_ context.Context, category, key, spelling string) (bool, error) {
	return slices.ContainsFunc(s.refuses[category], func(refused string) bool {
		_, found := s.first(refused, func(w content.Word) bool {
			return w.Key == key || (spelling != "" && w.SpellingKey == spelling)
		})
		return found
	}), nil
}

func (s *repoStore) FuzzyCandidates(_ context.Context, category, letter string, minLen, maxLen, limit int) ([]validate.Candidate, error) {
	var out []validate.Candidate
	for _, w := range s.entries[category] {
		if w.FirstLetter == letter && w.Letters >= minLen && w.Letters <= maxLen && len(out) < limit {
			out = append(out, validate.Candidate{Word: w.Word, Key: w.Key})
		}
	}
	return out, nil
}

func (s *repoStore) RandomWords(context.Context, string, string, int) ([]string, error) {
	return nil, nil
}

// Every plant in the real lists, as an answer for food and for dessert (ADR 0194): refused, unless
// the category lists it too or lists a dish it's a spelling variant of. Many are one letter from a
// dish (סלק, סלט), and the typo match would accept those with four letters or more, so the refusal
// has to come before it: the test counts them, so it can't pass on lists that never meet.
func TestPlantsAreRefusedAsDishes(t *testing.T) {
	ctx := context.Background()
	s := readRepo(t)
	v := validate.New(s, 64, 500)
	for _, tt := range []struct {
		category string
		near     int      // at least this many plants one letter from a dish
		typos    int      // of them, at least this many a typo match would accept
		refused  []string // among them
	}{
		{"food", 24, 15, []string{"סלק", "פלפל", "חסה", "קוקוס", "חמצה", "פטל", "קלה", "סמבוק"}},
		{"dessert", 4, 2, []string{"קלה", "פקאן"}},
	} {
		t.Run(tt.category, func(t *testing.T) {
			dishes := s.entries[tt.category]
			var near, typos, variants []string
			for _, plant := range s.entries["plant"] {
				out, err := v.Validate(ctx, tt.category, plant.FirstLetter, plant.Word)
				if err != nil {
					t.Fatal(err)
				}
				if out.Result == validate.Valid && out.Match == "exact" {
					continue // in both lists, on purpose: חרדל, קארי
				}
				if out.Result == validate.Valid && out.Match == "variant" {
					variants = append(variants, plant.Word+" ("+out.Entry+")")
					continue
				}
				if want := (validate.Outcome{Result: validate.Invalid, Reason: validate.Refused, Key: plant.Key}); out != want {
					t.Errorf("%s: the plant %s = %+v, want %+v", tt.category, plant.Word, out, want)
				}
				if suggestion, err := v.Suggest(ctx, tt.category, plant.FirstLetter, plant.Word); err != nil || suggestion != "" {
					t.Errorf("%s: the plant %s gets the offer %q (%v), want none", tt.category, plant.Word, suggestion, err)
				}
				isNear, isTypo := false, false
				for _, dish := range dishes {
					if dish.FirstLetter != plant.FirstLetter || validate.Edits([]rune(plant.Key), []rune(dish.Key)) != 1 {
						continue
					}
					isNear = true
					kind, err := hebrew.MatchKeys(plant.Key, dish.Key)
					if err != nil {
						t.Fatal(err)
					}
					isTypo = isTypo || kind == hebrew.Fuzzy
				}
				if isNear {
					near = append(near, plant.Word)
				}
				if isTypo {
					typos = append(typos, plant.Word)
				}
			}
			t.Logf("%d plants one letter from a dish: %v", len(near), near)
			t.Logf("%d of them a typo match would accept: %v", len(typos), typos)
			t.Logf("%d accepted as a dish's spelling variant: %v", len(variants), variants)
			if len(near) < tt.near || len(typos) < tt.typos {
				t.Errorf("%d plants are one letter from a dish and %d a typo match would accept; want at least %d and %d, or the order goes untested",
					len(near), len(typos), tt.near, tt.typos)
			}
			for _, word := range tt.refused {
				if !slices.Contains(near, word) {
					t.Errorf("%s isn't among the plants one letter from a dish", word)
				}
			}
		})
	}
}

// What the lists say beside the rule: a word in both lists is a dish, a dish with a plant in its
// name is a dish, and a dessert is a food too.
func TestDishesAreAccepted(t *testing.T) {
	ctx := context.Background()
	s := readRepo(t)
	v := validate.New(s, 64, 500)
	accept := func(category, letter, answer string) {
		t.Helper()
		out, err := v.Validate(ctx, category, letter, answer)
		if err != nil || out.Result != validate.Valid || out.Match != "exact" {
			t.Errorf("Validate(%s, %q) = %+v, %v; want valid exact", category, answer, out, err)
		}
	}
	accept("food", "ח", "חרדל")
	accept("food", "ק", "קארי")
	accept("food", "א", "אורז לבן")
	accept("food", "ע", "עוגת תפוחים")
	for _, dessert := range s.entries["dessert"] {
		accept("dessert", dessert.FirstLetter, dessert.Word)
		accept("food", dessert.FirstLetter, dessert.Word)
	}
}
