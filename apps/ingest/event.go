package main

import (
	"crypto/sha256"
	"errors"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"
)

// row is what ingest keeps of one answer event (ADR 0168): no room, no player, no nickname, no address, and
// the time only to the hour.
type row struct {
	At       time.Time // the round's result, to the hour (UTC)
	Hash     []byte    // sha256 of answer_id: one row per answer, whatever the deliveries
	Category string
	Letter   string
	Key      string // the validator's key the game scored the answer with (ADR 0169); "" for none
	Verdict  string
}

// window is the range of times the answers' partitions cover, as ingest.maintain_partitions returned it.
type window struct{ From, To time.Time }

const (
	maxAnswerID = 200 // <room>:<round>:<player>: about 50 bytes today
	maxKey      = 256 // the table's check
)

var (
	categoryID = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,63}$`) // the validator's category ids
	verdicts   = map[string]bool{"valid": true, "invalid": true, "accepted": true, "rejected": true, "empty": true, "blocked": true}

	errOutOfWindow = errors.New("its time is outside the partitions' window")
)

// parseEntry checks a stream entry's fields (the game's README → Answer events) and makes its row. The errors
// name the field, never its value: an entry holds a player's answer and ids.
func parseEntry(v map[string]any, w window) (row, error) {
	field := func(k string) string {
		s, _ := v[k].(string)
		return s
	}
	id := field("answer_id")
	if id == "" || len(id) > maxAnswerID {
		return row{}, errors.New("answer_id is missing or too long")
	}
	r := row{Category: field("category"), Letter: field("letter"), Key: field("key"), Verdict: field("verdict")}
	if !categoryID.MatchString(r.Category) {
		return row{}, errors.New("category isn't a category id")
	}
	if l, size := utf8.DecodeRuneInString(r.Letter); size == 0 || size != len(r.Letter) || l < 'א' || l > 'ת' {
		return row{}, errors.New("letter isn't one Hebrew letter")
	}
	if !verdicts[r.Verdict] {
		return row{}, errors.New("verdict isn't one the game writes")
	}
	// No key: a game pod from before ADR 0169. A key in the filter's fallback form ("~…") isn't the validator's:
	// the game sends none for it, and ingest keeps none either.
	if !utf8.ValidString(r.Key) || len(r.Key) > maxKey {
		return row{}, errors.New("key isn't text of at most 256 bytes")
	}
	if strings.HasPrefix(r.Key, "~") {
		r.Key = ""
	}
	at, err := time.Parse(time.RFC3339Nano, field("at"))
	if err != nil {
		return row{}, errors.New("at isn't an ISO 8601 time")
	}
	r.At = at.UTC().Truncate(time.Hour)
	if r.At.Before(w.From) || !r.At.Before(w.To) {
		return row{}, errOutOfWindow
	}
	sum := sha256.Sum256([]byte(id))
	r.Hash = sum[:]
	return r, nil
}
