// Package validate decides whether an answer is valid, invalid or unknown for a category and
// letter. It normalizes the answer once and looks it up in order: exact key, spelling variant, a
// word of a category this one refuses (ADR 0194), then a one-edit typo among a few candidates of
// similar length (native/hebrew-normalize README).
package validate

import (
	"context"
	"errors"
	"regexp"
	"strings"
	"unicode/utf8"

	"github.com/levtovhaim/rarebit/apps/validator/internal/hebrew"
)

// Result is what the game does with an answer.
type Result string

// Results. Unknown answers go to the room vote.
const (
	Valid   Result = "valid"
	Invalid Result = "invalid"
	Unknown Result = "unknown"
)

// Refused is the reason for an answer that is a word of a category this one refuses (ADR 0194): a
// plant is no food. The game shows the player why, so it's part of the API.
const Refused = "refused"

// Outcome is the answer to one validation request.
type Outcome struct {
	Result Result `json:"result"`
	Reason string `json:"reason,omitempty"` // for invalid: empty, too_long, wrong_letter, refused
	Match  string `json:"match,omitempty"`  // for valid: exact, variant, fuzzy
	Entry  string `json:"entry,omitempty"`  // for valid: the word-list entry that matched
	Key    string `json:"key"`              // the comparison key: for valid, the matched entry's; otherwise the answer's own
}

// Category is one the game can play: a live category and the round letters that have enough
// entries in it (MinLetterWords) for a fair round.
type Category struct {
	ID      string   `json:"id"`
	Name    string   `json:"name"`
	Kind    string   `json:"kind"`
	Letters []string `json:"letters"`
}

// MinLetterWords is how many entries a letter needs in a category before rounds use it: the
// same threshold as THIN in data/tools/check_data.py.
const MinLetterWords = 3

// Candidate is a word-list entry with its stored key: one matched by spelling, or considered for
// a typo match.
type Candidate struct {
	Word string
	Key  string
}

// Store is the word-list lookup the validator needs.
type Store interface {
	CategoryExists(ctx context.Context, category string) (bool, error)
	FindByKey(ctx context.Context, category, key string) (word string, found bool, err error)
	FindBySpellingKey(ctx context.Context, category, spellingKey string) (entry Candidate, found bool, err error)
	// InRefused reports whether an entry of a category that category refuses has this key, or this
	// spelling key ("" for an answer too short to have one).
	InRefused(ctx context.Context, category, key, spellingKey string) (bool, error)
	// FuzzyCandidates returns up to limit entries that start with firstLetter and whose keys have
	// minLen to maxLen letters, in byte order (whatever the database's collation): the first one that
	// matches wins a tie, as in rarebit-cli. FindByKey and FindBySpellingKey pick by the same order.
	FuzzyCandidates(ctx context.Context, category, firstLetter string, minLen, maxLen, limit int) ([]Candidate, error)
	// RandomWords returns up to limit distinct entries of a live category whose keys start with
	// firstLetter, picked at random on each call.
	RandomWords(ctx context.Context, category, firstLetter string, limit int) ([]string, error)
}

// Truncation is a typo search that found more entries than the candidate limit, so it compared
// only the first ones (in byte order): an entry after them can't match. data/tools/check_data.py
// keeps every (category, first letter) group within the default limit, so under the default a
// truncation means the limit was lowered.
type Truncation struct {
	Use      string // TruncatedMatch or TruncatedSuggest
	Category string
	Letter   string
	Limit    int
}

// The searches a Truncation comes from.
const (
	TruncatedMatch   = "match"   // Validate's one-edit typo match
	TruncatedSuggest = "suggest" // Suggest's closest entry
)

// Request errors: the caller sent something the game should never send.
var (
	ErrUnknownCategory = errors.New("unknown category")
	ErrBadLetter       = errors.New("letter must be one Hebrew letter, not a final form")
)

// Letters are the 22 letters a round can use.
const Letters = "אבגדהוזחטיכלמנסעפצקרשת"

// CategoryID is the form of a category id, here, in the data files and in the schema's CHECK.
var CategoryID = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,63}$`)

// Minimum key lengths, in letters, for a variant and a typo match (the library's thresholds).
const (
	minVariantLetters = 3
	minFuzzyLetters   = 4
)

// Validator answers validation requests against a Store.
type Validator struct {
	store           Store
	maxRunes        int
	fuzzyCandidates int
	onTruncated     func(Truncation)
}

// New returns a Validator. maxRunes caps the answer length; fuzzyCandidates caps the typo search.
func New(store Store, maxRunes, fuzzyCandidates int) *Validator {
	return &Validator{store: store, maxRunes: maxRunes, fuzzyCandidates: fuzzyCandidates}
}

// OnTruncated sets the function called for every typo search cut at the candidate limit (the
// server counts and logs them). Set it before the Validator serves requests.
func (v *Validator) OnTruncated(f func(Truncation)) { v.onTruncated = f }

// candidates returns the entries a typo search compares: at most the limit, the first ones in the
// store's order. It asks the store for one more, to tell a band that fills the limit exactly
// (nothing cut) from one that doesn't fit, and reports only the second.
func (v *Validator) candidates(ctx context.Context, use, category, letter string, minLen, maxLen int) ([]Candidate, error) {
	found, err := v.store.FuzzyCandidates(ctx, category, letter, minLen, maxLen, v.fuzzyCandidates+1)
	if err != nil || len(found) <= v.fuzzyCandidates {
		return found, err
	}
	if v.onTruncated != nil {
		v.onTruncated(Truncation{Use: use, Category: category, Letter: letter, Limit: v.fuzzyCandidates})
	}
	return found[:v.fuzzyCandidates], nil
}

// checkRound refuses a letter a round can't use (ErrBadLetter) and a category that isn't live
// (ErrUnknownCategory).
func (v *Validator) checkRound(ctx context.Context, category, letter string) error {
	if utf8.RuneCountInString(letter) != 1 || !strings.Contains(Letters, letter) {
		return ErrBadLetter
	}
	if !CategoryID.MatchString(category) { // no query for ids that can't exist (a NUL fails in Postgres)
		return ErrUnknownCategory
	}
	ok, err := v.store.CategoryExists(ctx, category)
	if err != nil {
		return err
	}
	if !ok {
		return ErrUnknownCategory
	}
	return nil
}

// Validate checks one answer.
func (v *Validator) Validate(ctx context.Context, category, letter, answer string) (Outcome, error) {
	if err := v.checkRound(ctx, category, letter); err != nil {
		return Outcome{}, err
	}
	if utf8.RuneCountInString(answer) > v.maxRunes {
		return Outcome{Result: Invalid, Reason: "too_long"}, nil
	}

	key, err := hebrew.Normalize(answer)
	if err != nil {
		return Outcome{Result: Invalid, Reason: "too_long"}, nil
	}
	if key == "" {
		return Outcome{Result: Invalid, Reason: "empty", Key: key}, nil
	}
	first, _ := utf8.DecodeRuneInString(key)
	if string(first) != letter {
		return Outcome{Result: Invalid, Reason: "wrong_letter", Key: key}, nil
	}

	// A match answers with the key of the entry it matched, whatever the spelling: the game counts
	// answers with the same key as the same answer, so a misspelling of an entry shares its points.
	// An exact match's key is the entry's already.
	if word, found, err := v.store.FindByKey(ctx, category, key); err != nil || found {
		return valid(word, "exact", key), err
	}
	letters := utf8.RuneCountInString(key)
	var spelling string
	if letters >= minVariantLetters {
		if spelling, err = hebrew.SpellingKey(answer); err != nil {
			return Outcome{}, err
		}
		if entry, found, err := v.store.FindBySpellingKey(ctx, category, spelling); err != nil || found {
			return valid(entry.Word, "variant", entry.Key), err
		}
	}
	// Before the typo match: many plants are one letter from a dish (פלפל, פלאפל), and a typo match
	// would forgive them all. The whole answer, never a part of it: אורז is refused, אורז לבן isn't.
	if refused, err := v.store.InRefused(ctx, category, key, spelling); err != nil {
		return Outcome{}, err
	} else if refused {
		return Outcome{Result: Invalid, Reason: Refused, Key: key}, nil
	}
	if letters >= minFuzzyLetters {
		candidates, err := v.candidates(ctx, TruncatedMatch, category, letter, letters-1, letters+1)
		if err != nil {
			return Outcome{}, err
		}
		for _, c := range candidates {
			kind, err := hebrew.MatchKeys(key, c.Key)
			if err != nil {
				return Outcome{}, err
			}
			if kind == hebrew.Fuzzy {
				return valid(c.Word, "fuzzy", c.Key), nil
			}
		}
	}
	return Outcome{Result: Unknown, Key: key}, nil
}

// valid is a match on the entry word, whose stored key is entryKey.
func valid(word, match, entryKey string) Outcome {
	return Outcome{Result: Valid, Match: match, Entry: word, Key: entryKey}
}

// Words returns up to count distinct entries of a live category whose keys start with letter
// (the first-letter rule Validate applies), picked at random on each call: answers for the
// game's bots (ADR 0127). Each one validates as an exact match. Fewer, or none, when the list
// has fewer. It checks the letter and the category as Validate does.
func (v *Validator) Words(ctx context.Context, category, letter string, count int) ([]string, error) {
	if err := v.checkRound(ctx, category, letter); err != nil {
		return nil, err
	}
	if count < 1 {
		return nil, nil
	}
	return v.store.RandomWords(ctx, category, letter, count)
}

// How far an answer that matched nothing may be from the entry the game offers instead ("did
// you mean …?", ADR 0050). One edit from four letters on is already a typo match, so suggestions
// cover what it doesn't: two edits from five letters on, one for a four-letter answer.
const (
	minSuggestLetters = 4
	maxSuggestEdits   = 2
)

// Suggest returns the word-list entry closest to an answer that matched nothing, for the game's
// "did you mean …?" prompt. It returns "" when the answer is valid or invalid, has fewer than four
// letters, or no entry is close enough. Ties go to the entry first in the store's order
// (alphabetical).
func (v *Validator) Suggest(ctx context.Context, category, letter, answer string) (string, error) {
	out, err := v.Validate(ctx, category, letter, answer)
	if err != nil || out.Result != Unknown {
		return "", err
	}
	key := []rune(out.Key)
	if len(key) < minSuggestLetters {
		return "", nil
	}
	limit := maxSuggestEdits
	if len(key) == minSuggestLetters {
		limit = 1
	}
	candidates, err := v.candidates(ctx, TruncatedSuggest, category, letter, len(key)-limit, len(key)+limit)
	if err != nil {
		return "", err
	}
	best, bestEdits := "", limit+1
	for _, c := range candidates {
		if d := edits(key, []rune(c.Key)); d < bestEdits {
			best, bestEdits = c.Word, d
		}
	}
	return best, nil
}

// edits is the optimal string alignment distance between two keys: inserting, deleting or
// replacing a letter, or swapping two neighbouring letters, each counts one.
func edits(a, b []rune) int {
	before := make([]int, len(b)+1) // the row two back, for swaps
	prev := make([]int, len(b)+1)
	cur := make([]int, len(b)+1)
	for j := range prev {
		prev[j] = j
	}
	for i := 1; i <= len(a); i++ {
		cur[0] = i
		for j := 1; j <= len(b); j++ {
			cost := 1
			if a[i-1] == b[j-1] {
				cost = 0
			}
			cur[j] = min(prev[j]+1, cur[j-1]+1, prev[j-1]+cost)
			if i > 1 && j > 1 && a[i-1] == b[j-2] && a[i-2] == b[j-1] {
				cur[j] = min(cur[j], before[j-2]+1)
			}
		}
		before, prev, cur = prev, cur, before
	}
	return prev[len(b)]
}
