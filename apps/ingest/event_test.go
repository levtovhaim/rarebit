package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"maps"
	"os"
	"strings"
	"testing"
	"time"
)

// sample is the game's answer event ingest's tests start from: apps/ingest/testdata/answer-event.json, the
// contract the game's own tests check its events against (ADR 0169).
func sample(t *testing.T) map[string]any {
	t.Helper()
	b, err := os.ReadFile("testdata/answer-event.json")
	if err != nil {
		t.Fatal(err)
	}
	var fields map[string]string
	if err := json.Unmarshal(b, &fields); err != nil {
		t.Fatal(err)
	}
	v := map[string]any{}
	for k, s := range fields {
		v[k] = s
	}
	return v
}

// december is a window around the sample's time (2026-12-12T08:15:42.123Z).
var december = window{
	From: time.Date(2026, 11, 1, 0, 0, 0, 0, time.UTC),
	To:   time.Date(2027, 3, 1, 0, 0, 0, 0, time.UTC),
}

func TestParseTheGamesEvent(t *testing.T) {
	v := sample(t)
	r, err := parseEntry(v, december)
	if err != nil {
		t.Fatalf("parseEntry(the game's sample) = %v", err)
	}
	want := sha256.Sum256([]byte(v["answer_id"].(string)))
	if !bytes.Equal(r.Hash, want[:]) {
		t.Errorf("hash = %x, want sha256(answer_id)", r.Hash)
	}
	if got := r.At; !got.Equal(time.Date(2026, 12, 12, 8, 0, 0, 0, time.UTC)) || got.Location() != time.UTC {
		t.Errorf("at = %s, want the hour, in UTC", got)
	}
	if r.Category != "country" || r.Letter != "י" || r.Key != "ישראל" || r.Verdict != "valid" || r.Typed != "" {
		t.Errorf("row = %+v", r)
	}
	// Nothing of the room, the player or the answer's own text reaches the row
	for _, field := range []string{"room", "player", "answer_id"} {
		s := v[field].(string)
		for _, kept := range []string{r.Category, r.Letter, r.Key, r.Verdict, string(r.Hash)} {
			if strings.Contains(kept, s) {
				t.Errorf("the row keeps %s", field)
			}
		}
	}
}

// The answer as typed is kept only for a word a room voted in, written as the lists write words, outside the
// categories of real people's names (ADR 0195).
func TestTheTypedWord(t *testing.T) {
	letters := strings.Repeat("א", 30)
	tests := []struct {
		name                           string
		category, verdict, key, answer string
		want                           string
	}{
		{"one word", "object", "accepted", "מזלג", "מזלג", "מזלג"},
		{"another word's key", "object", "accepted", "מחשב", "מחשבון", ""},
		{"a space and final letters", "city", "accepted", "כפרהימ", "כפר הים", "כפר הים"},
		{"a hyphen", "city", "accepted", "תלאביב", "תל-אביב", "תל-אביב"},
		{"a geresh as a phone types it", "object", "accepted", "ציפס", "צ'יפס", "צ'יפס"},
		{"the Hebrew geresh, at a word's end", "object", "accepted", "סנדוויצ", "סנדוויץ׳", "סנדוויץ׳"},
		{"30 characters", "object", "accepted", letters, letters, letters},
		{"31 characters", "object", "accepted", letters + "א", letters + "א", ""},
		{"one letter", "object", "accepted", "א", "א", ""},
		{"a valid answer", "object", "valid", "מזלג", "מזלג", ""},
		{"a rejected answer", "object", "rejected", "מזלג", "מזלג", ""},
		{"an invalid answer", "object", "invalid", "מזלג", "מזלג", ""},
		{"a blocked answer", "object", "blocked", "", "", ""},
		{"an answer the validator never saw: no key", "object", "accepted", "~מזלג", "מזלג", ""},
		{"a well-known person", "famous", "accepted", "ישראלישראלי", "ישראל ישראלי", ""},
		{"a historical figure", "historical-figure", "accepted", "ישראלישראלי", "ישראל ישראלי", ""},
		{"digits", "object", "accepted", "מזלג", "מזלג 2", ""},
		{"Latin letters", "object", "accepted", "מזלג", "מזלג fork", ""},
		{"gershayim", "object", "accepted", "צהל", `צה"ל`, ""},
		{"niqqud", "object", "accepted", "שלומ", "שָׁלוֹם", ""},
		{"a maqaf", "city", "accepted", "תלאביב", "תל־אביב", ""},
		{"two spaces", "city", "accepted", "תלאביב", "תל  אביב", ""},
		{"a space at the end", "object", "accepted", "מזלג", "מזלג ", ""},
		{"a hyphen first", "object", "accepted", "מזלג", "-מזלג", ""},
		{"a geresh first", "object", "accepted", "מזלג", "'מזלג", ""},
		{"a newline", "object", "accepted", "מזלגכפ", "מזלג\nכף", ""},
		{"a newline at the end", "object", "accepted", "מזלג", "מזלג\n", ""},
		{"a right-to-left mark", "object", "accepted", "מזלג", "\u200fמזלג", ""},
		{"markup", "object", "accepted", "מזלג", "<b>מזלג</b>", ""},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			v := maps.Clone(sample(t))
			v["category"], v["verdict"], v["key"], v["answer"] = tt.category, tt.verdict, tt.key, tt.answer
			r, err := parseEntry(v, december)
			if err != nil {
				t.Fatal(err)
			}
			if r.Typed != tt.want {
				t.Errorf("typed = %q, want %q", r.Typed, tt.want)
			}
		})
	}
	// An answer that isn't text is no word, and no reason to lose the row
	v := maps.Clone(sample(t))
	v["verdict"], v["answer"] = "accepted", nil
	if r, err := parseEntry(v, december); err != nil || r.Typed != "" || r.Key != "ישראל" {
		t.Errorf("no answer field: %+v, %v", r, err)
	}
}

func TestParseEntry(t *testing.T) {
	tests := []struct {
		name    string
		change  map[string]any // fields set; a nil value deletes the field
		wantErr string         // "" for none
		wantKey string
	}{
		{name: "no key: a game pod from before ADR 0169", change: map[string]any{"key": nil}, wantKey: ""},
		{name: "the filter's fallback key", change: map[string]any{"key": "~ישראל"}, wantKey: ""},
		{name: "a blocked answer", change: map[string]any{"verdict": "blocked", "answer": "", "key": ""}, wantKey: ""},
		{name: "a voted answer", change: map[string]any{"verdict": "accepted", "key": "אטלנטיס"}, wantKey: "אטלנטיס"},
		// Keys that are the player's own text (ADR 0168): only Hebrew letters of an answer the room voted for stay.
		{name: "a voted answer with digits", change: map[string]any{"verdict": "accepted", "key": "0521234567"}, wantKey: ""},
		{name: "a voted answer in Latin letters", change: map[string]any{"verdict": "accepted", "key": "namegmailcom"}, wantKey: ""},
		{name: "a voted answer, Hebrew and digits", change: map[string]any{"verdict": "accepted", "key": "אבג123"}, wantKey: ""},
		{name: "an invalid answer", change: map[string]any{"verdict": "invalid", "key": "ישראלי"}, wantKey: ""},
		{name: "a rejected answer", change: map[string]any{"verdict": "rejected", "key": "יששכר"}, wantKey: ""},
		{name: "an empty answer", change: map[string]any{"verdict": "empty", "key": ""}, wantKey: ""},
		{name: "a valid answer's key in Latin letters: a list entry's", change: map[string]any{"key": "iphone15"}, wantKey: "iphone15"},
		{name: "a time with an offset", change: map[string]any{"at": "2026-12-12T10:15:42+02:00"}, wantKey: "ישראל"},
		{name: "no answer_id", change: map[string]any{"answer_id": nil}, wantErr: "answer_id"},
		{name: "an answer_id too long", change: map[string]any{"answer_id": strings.Repeat("x", 201)}, wantErr: "answer_id"},
		{name: "an answer_id that isn't text", change: map[string]any{"answer_id": 12}, wantErr: "answer_id"},
		{name: "a category in capitals", change: map[string]any{"category": "Country"}, wantErr: "category"},
		{name: "a category starting with a digit", change: map[string]any{"category": "1st"}, wantErr: "category"},
		{name: "two letters", change: map[string]any{"letter": "יא"}, wantErr: "letter"},
		{name: "a Latin letter", change: map[string]any{"letter": "y"}, wantErr: "letter"},
		{name: "no letter", change: map[string]any{"letter": ""}, wantErr: "letter"},
		{name: "a verdict the game doesn't write", change: map[string]any{"verdict": "unknown"}, wantErr: "verdict"},
		{name: "a key that isn't UTF-8", change: map[string]any{"key": "\xff\xfe"}, wantErr: "key"},
		{name: "a key over 256 bytes", change: map[string]any{"key": strings.Repeat("א", 129)}, wantErr: "key"},
		{name: "a time that isn't one", change: map[string]any{"at": "yesterday"}, wantErr: "at isn't"},
		{name: "before the window", change: map[string]any{"at": "2026-10-31T23:59:59Z"}, wantErr: "window"},
		{name: "at the window's end", change: map[string]any{"at": "2027-03-01T00:00:00Z"}, wantErr: "window"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			v := maps.Clone(sample(t))
			for k, x := range tt.change {
				if x == nil {
					delete(v, k)
				} else {
					v[k] = x
				}
			}
			r, err := parseEntry(v, december)
			if tt.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
					t.Fatalf("error = %v, want one about %s", err, tt.wantErr)
				}
				// An error names the field, never its value: entries hold players' answers
				for _, x := range tt.change {
					if s, ok := x.(string); ok && len(s) > 2 && strings.Contains(err.Error(), s) {
						t.Fatalf("the error quotes the value: %v", err)
					}
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if r.Key != tt.wantKey {
				t.Fatalf("key = %q, want %q", r.Key, tt.wantKey)
			}
		})
	}
}
