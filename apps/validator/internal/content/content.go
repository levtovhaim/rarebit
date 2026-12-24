// Package content reads the word lists in data/categories/*.json, computes each word's keys
// with native/hebrew-normalize, and replaces this build's key set in the database in one
// transaction. The files are checked in CI (data/tools/check_data.py); this package rejects only
// what would break the load or the lookups.
package content

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"

	"github.com/levtovhaim/rarebit/apps/validator/internal/hebrew"
	"github.com/levtovhaim/rarebit/apps/validator/internal/validate"
)

// List is one source's words in a category.
type List struct {
	Source    string   `json:"source"`
	License   string   `json:"license"`
	URL       string   `json:"url,omitempty"`
	Query     string   `json:"query,omitempty"`
	Retrieved string   `json:"retrieved,omitempty"`
	Words     []string `json:"words"`
}

// Category is one data/categories/<id>.json file.
type Category struct {
	ID    string `json:"id"`
	Name  string `json:"name"`
	Kind  string `json:"kind"`
	Lists []List `json:"lists"`
	// Refuses are the categories whose words are wrong here, with no vote (ADR 0194).
	Refuses []string `json:"refuses,omitempty"`
	// Within is a category that holds every word of this one: a rule for the files, which
	// data/tools/check_data.py checks. The database doesn't need it.
	Within string `json:"within,omitempty"`
}

// Word is a word-list entry with the keys the lookups use.
type Word struct {
	Word        string
	Key         string
	SpellingKey string // empty when the key has fewer than 3 letters
	FirstLetter string
	Letters     int
}

// Set is everything in the data directory.
type Set struct {
	Categories []Category
	Words      int
	SHA256     string // over every file, in name order: unchanged files give the same hash
}

// Read loads and checks <dir>/categories/*.json.
func Read(dir string) (Set, error) {
	paths, err := filepath.Glob(filepath.Join(dir, "categories", "*.json"))
	if err != nil {
		return Set{}, err
	}
	if len(paths) == 0 {
		return Set{}, fmt.Errorf("no category files in %s", filepath.Join(dir, "categories"))
	}
	sort.Strings(paths)
	var set Set
	hash := sha256.New()
	for _, p := range paths {
		raw, err := os.ReadFile(p)
		if err != nil {
			return Set{}, err
		}
		fmt.Fprintf(hash, "%s\x00%d\x00", filepath.Base(p), len(raw))
		hash.Write(raw)
		c, err := parse(raw, strings.TrimSuffix(filepath.Base(p), ".json"))
		if err != nil {
			return Set{}, fmt.Errorf("%s: %w", filepath.Base(p), err)
		}
		for _, l := range c.Lists {
			set.Words += len(l.Words)
		}
		set.Categories = append(set.Categories, c)
	}
	if err := checkRefuses(set.Categories); err != nil {
		return Set{}, err
	}
	set.SHA256 = hex.EncodeToString(hash.Sum(nil))
	return set, nil
}

// checkRefuses rejects a refused category that isn't one of the files, or the category itself: the
// lookup would find nothing to refuse, or never get there, and nothing would say so.
func checkRefuses(categories []Category) error {
	ids := make(map[string]bool, len(categories))
	for _, c := range categories {
		ids[c.ID] = true
	}
	var errs []error
	for _, c := range categories {
		for _, refused := range c.Refuses {
			if refused == c.ID || !ids[refused] {
				errs = append(errs, fmt.Errorf("%s.json: refuses %q, which isn't another category", c.ID, refused))
			}
		}
	}
	return errors.Join(errs...)
}

func parse(raw []byte, stem string) (Category, error) {
	var c Category
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&c); err != nil {
		return c, err
	}
	var errs []error
	if c.ID != stem || !validate.CategoryID.MatchString(c.ID) {
		errs = append(errs, fmt.Errorf("id %q must match the file name and %s", c.ID, validate.CategoryID))
	}
	if c.Name == "" {
		errs = append(errs, errors.New("name is empty"))
	}
	if c.Kind != "regular" && c.Kind != "creative" {
		errs = append(errs, fmt.Errorf("kind %q must be regular or creative", c.Kind))
	}
	if len(c.Lists) == 0 {
		errs = append(errs, errors.New("no lists"))
	}
	seen := map[string]bool{}
	for i, l := range c.Lists {
		if l.Source == "" || l.License == "" || len(l.Words) == 0 {
			errs = append(errs, fmt.Errorf("list %d: needs a source, a license and words", i))
		}
		for _, w := range l.Words {
			if seen[w] {
				errs = append(errs, fmt.Errorf("list %d: %q appears twice", i, w))
			}
			seen[w] = true
			if _, err := Keys(w); err != nil {
				errs = append(errs, fmt.Errorf("list %d: %q: %w", i, w, err))
			}
		}
	}
	return c, errors.Join(errs...)
}

// Keys computes the lookup keys of one entry.
func Keys(word string) (Word, error) {
	key, err := hebrew.Normalize(word)
	if err != nil {
		return Word{}, err
	}
	first, _ := utf8.DecodeRuneInString(key)
	if key == "" || !strings.ContainsRune(validate.Letters, first) {
		return Word{}, errors.New("its key must start with one of the 22 round letters")
	}
	w := Word{Word: word, Key: key, FirstLetter: string(first), Letters: utf8.RuneCountInString(key)}
	if w.Letters >= 3 {
		if w.SpellingKey, err = hebrew.SpellingKey(word); err != nil {
			return Word{}, err
		}
	}
	return w, nil
}

// Build is a build of native/hebrew-normalize. An entry's keys depend on it, so the word lists are
// stored once per build (a key set), and each validator reads its own build's set (ADR 0152).
type Build struct {
	Normalizer string // the library's version, hebrew.Version()
	Unicode    string // the Unicode version of its tables, hebrew.UnicodeVersion()
}

// Key labels the build's key set in the database. Migration 0002 builds the same string in SQL for
// the set that was there before it.
func (b Build) Key() string { return b.Normalizer + "+unicode-" + b.Unicode }

// ThisBuild is the build linked into this binary.
func ThisBuild() Build { return Build{Normalizer: hebrew.Version(), Unicode: hebrew.UnicodeVersion()} }

// KeepKeySets is how many builds' key sets a load keeps: its own and the most recently loaded
// others. A rollout runs the old and the new build side by side, and a rollout that starts before
// the previous one finished runs a third.
const KeepKeySets = 3

// Result is what a load did.
type Result struct {
	Changed bool     // false when the latest load already had these files and this build
	Pruned  []string // the key sets it removed, beyond the newest KeepKeySets
}

// Apply loads set as this binary's build's key set inside tx (ApplyBuild).
func Apply(ctx context.Context, tx pgx.Tx, set Set) (Result, error) {
	return ApplyBuild(ctx, tx, set, ThisBuild())
}

// ApplyBuild replaces build's key set with set inside tx and records the load. The other builds'
// key sets stay for the pods that still read them, up to KeepKeySets in all; older ones are
// removed, and so are lists an image from before migration 0002 wrote. Categories are shared by
// every set and follow the latest load: a category whose file is gone is retired (kept, with its
// lists emptied in every set), never deleted. It does nothing when the latest load had the same
// files and wrote this build's key set, so running it on every deploy is cheap. Readers keep
// seeing the previous lists until tx commits. The keys always come from this binary's library:
// a build other than ThisBuild only labels them (for tests that stand in for another image).
func ApplyBuild(ctx context.Context, tx pgx.Tx, set Set, build Build) (Result, error) {
	key := build.Key()
	var lastSHA, lastKey string
	err := tx.QueryRow(ctx, `SELECT l.content_sha256, coalesce(k.key_version, '')
		FROM content_loads l LEFT JOIN key_sets k ON k.content_load_id = l.id
		ORDER BY l.id DESC LIMIT 1`).Scan(&lastSHA, &lastKey)
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return Result{}, err
	}
	if lastSHA == set.SHA256 && lastKey == key {
		return Result{}, nil
	}

	ids := make([]string, len(set.Categories))
	for i, c := range set.Categories {
		ids[i] = c.ID
	}
	if _, err := tx.Exec(ctx, `UPDATE categories SET retired_at = now()
		WHERE retired_at IS NULL AND NOT (id = ANY($1))`, ids); err != nil {
		return Result{}, err
	}
	// No build serves a retired category, so its lists go from every key set. This build's own set
	// is then rewritten whole (its words go with its lists: ON DELETE CASCADE).
	if _, err := tx.Exec(ctx, `DELETE FROM word_lists
		WHERE category_id IN (SELECT id FROM categories WHERE retired_at IS NOT NULL) OR key_version = $1`, key); err != nil {
		return Result{}, err
	}
	for _, c := range set.Categories {
		if err := applyCategory(ctx, tx, c, key); err != nil {
			return Result{}, fmt.Errorf("category %s: %w", c.ID, err)
		}
	}
	var loadID int64
	if err := tx.QueryRow(ctx, `INSERT INTO content_loads
		(categories, words, content_sha256, normalizer_version, unicode_version)
		VALUES ($1, $2, $3, $4, $5) RETURNING id`,
		len(set.Categories), set.Words, set.SHA256, build.Normalizer, build.Unicode).Scan(&loadID); err != nil {
		return Result{}, err
	}
	if _, err := tx.Exec(ctx, `INSERT INTO key_sets (key_version, content_load_id) VALUES ($1, $2)
		ON CONFLICT (key_version) DO UPDATE SET content_load_id = EXCLUDED.content_load_id`, key, loadID); err != nil {
		return Result{}, err
	}
	pruned, err := prune(ctx, tx)
	if err != nil {
		return Result{}, err
	}
	return Result{Changed: true, Pruned: pruned}, nil
}

// prune keeps the KeepKeySets most recently loaded key sets, and removes the lists of any other
// (an older build's, or the unlabeled lists an image from before migration 0002 wrote).
func prune(ctx context.Context, tx pgx.Tx) ([]string, error) {
	rows, err := tx.Query(ctx, `DELETE FROM key_sets WHERE key_version NOT IN
		(SELECT key_version FROM key_sets ORDER BY content_load_id DESC LIMIT $1)
		RETURNING key_version`, KeepKeySets)
	if err != nil {
		return nil, err
	}
	pruned, err := pgx.CollectRows(rows, pgx.RowTo[string])
	if err != nil {
		return nil, err
	}
	if _, err := tx.Exec(ctx, `DELETE FROM word_lists
		WHERE key_version NOT IN (SELECT key_version FROM key_sets)`); err != nil {
		return nil, err
	}
	sort.Strings(pruned)
	return pruned, nil
}

func applyCategory(ctx context.Context, tx pgx.Tx, c Category, key string) error {
	if _, err := tx.Exec(ctx, `INSERT INTO categories (id, name, kind, refuses)
		VALUES ($1, $2, $3, coalesce($4::text[], '{}'))
		ON CONFLICT (id) DO UPDATE SET name = EXCLUDED.name, kind = EXCLUDED.kind,
			refuses = EXCLUDED.refuses, retired_at = NULL`,
		c.ID, c.Name, c.Kind, c.Refuses); err != nil {
		return err
	}
	var rows [][]any
	for pos, l := range c.Lists {
		var listID int64
		if err := tx.QueryRow(ctx, `INSERT INTO word_lists
			(category_id, key_version, position, source, license, url, query, retrieved)
			VALUES ($1, $2, $3, $4, $5, NULLIF($6, ''), NULLIF($7, ''), NULLIF($8, '')) RETURNING id`,
			c.ID, key, pos, l.Source, l.License, l.URL, l.Query, l.Retrieved).Scan(&listID); err != nil {
			return err
		}
		for _, word := range l.Words {
			w, err := Keys(word)
			if err != nil {
				return fmt.Errorf("%q: %w", word, err)
			}
			var spelling any
			if w.SpellingKey != "" {
				spelling = w.SpellingKey
			}
			rows = append(rows, []any{c.ID, key, w.Word, w.Key, spelling, w.FirstLetter, w.Letters, listID})
		}
	}
	_, err := tx.CopyFrom(ctx, pgx.Identifier{"words"},
		[]string{"category_id", "key_version", "word", "norm_key", "spelling_key", "first_letter", "key_letters", "list_id"},
		pgx.CopyFromRows(rows))
	return err
}
