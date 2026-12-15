package main

import (
	"maps"
	"testing"

	"github.com/redis/go-redis/v9"
)

func TestParseAutoClaim(t *testing.T) {
	entry := []any{"1-2", []any{"answer_id", "K7MPQ2:3:p", "verdict", "valid"}}
	for _, tt := range []struct {
		name    string
		reply   []any
		want    []redis.XMessage
		next    string
		gone    int
		wantErr bool
	}{
		{"Redis 7: entries and the ids it found deleted", []any{"0-0", []any{entry}, []any{"1-1", "1-3"}},
			[]redis.XMessage{{ID: "1-2", Values: map[string]any{"answer_id": "K7MPQ2:3:p", "verdict": "valid"}}}, "0-0", 2, false},
		{"Redis 7: nothing to claim, nothing deleted", []any{"0-0", []any{}, []any{}}, []redis.XMessage{}, "0-0", 0, false},
		{"Redis 6.2: two elements, no deleted ids", []any{"5-0", []any{entry}},
			[]redis.XMessage{{ID: "1-2", Values: map[string]any{"answer_id": "K7MPQ2:3:p", "verdict": "valid"}}}, "5-0", 0, false},
		{"an entry with no fields", []any{"0-0", []any{[]any{"1-2", nil}}, []any{}},
			[]redis.XMessage{{ID: "1-2", Values: map[string]any{}}}, "0-0", 0, false},
		{"Redis 6.2: a deleted entry claimed as nil", []any{"0-0", []any{nil, entry}},
			[]redis.XMessage{{ID: "1-2", Values: map[string]any{"answer_id": "K7MPQ2:3:p", "verdict": "valid"}}}, "0-0", 0, false},
		{"too short", []any{"0-0"}, nil, "", 0, true},
		{"too long", []any{"0-0", []any{}, []any{}, []any{}}, nil, "", 0, true},
		{"cursor not a string", []any{int64(0), []any{}}, nil, "", 0, true},
		{"entries not a list", []any{"0-0", "x"}, nil, "", 0, true},
		{"an entry without its fields", []any{"0-0", []any{[]any{"1-2"}}}, nil, "", 0, true},
		{"an odd field list", []any{"0-0", []any{[]any{"1-2", []any{"answer_id"}}}}, nil, "", 0, true},
		{"fields as a map, not a list", []any{"0-0", []any{[]any{"1-2", map[any]any{"answer_id": "K7MPQ2:3:p"}}}, []any{}}, nil, "", 0, true},
		{"a bad entry: the deleted ids still counted", []any{"0-0", []any{[]any{"1-2"}}, []any{"1-1"}}, nil, "", 1, true},
		{"deleted ids not a list", []any{"0-0", []any{}, "1-1"}, nil, "", 0, true},
	} {
		t.Run(tt.name, func(t *testing.T) {
			msgs, next, gone, err := parseAutoClaim(tt.reply)
			if tt.wantErr {
				if err == nil || gone != tt.gone {
					t.Fatalf("parseAutoClaim = %v, %q, %d, %v; want an error and %d gone", msgs, next, gone, err, tt.gone)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if next != tt.next || gone != tt.gone || len(msgs) != len(tt.want) {
				t.Fatalf("parseAutoClaim = %v, %q, %d; want %v, %q, %d", msgs, next, gone, tt.want, tt.next, tt.gone)
			}
			for i := range msgs {
				if msgs[i].ID != tt.want[i].ID || !maps.Equal(msgs[i].Values, tt.want[i].Values) {
					t.Fatalf("entry %d = %v, want %v", i, msgs[i], tt.want[i])
				}
			}
		})
	}
}
