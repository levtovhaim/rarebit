package server

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"
)

// fakeVoted answers with what it holds, and counts how often it was asked.
type fakeVoted struct {
	words map[string]map[string]int64
	err   error
	asked atomic.Int64
}

func (f *fakeVoted) VotedWords(context.Context) (map[string]map[string]int64, error) {
	f.asked.Add(1)
	if f.words == nil && f.err == nil {
		return map[string]map[string]int64{}, nil
	}
	return f.words, f.err
}

func newVotedServer(f *fakeVoted) *Server {
	s := newServer(fakeValidator{}, fakeReady{})
	s.opts.Counts, s.opts.VotedWords = &fakeCounts{}, f
	return s
}

func TestVotedWords(t *testing.T) {
	tests := []struct {
		name       string
		voted      *fakeVoted
		wantCode   int
		wantBody   string
		wantHeader map[string]string
	}{
		{
			"words per category, with their games", &fakeVoted{words: map[string]map[string]int64{
				"object": {"צ'יפס": 2, "מחבת": 3}, "city": {"כפר הים": 2},
			}}, 200,
			`{"words":{"city":{"כפר הים":2},"object":{"מחבת":3,"צ'יפס":2}}}`,
			map[string]string{"Content-Type": "application/json", "Cache-Control": "public, max-age=600", "X-Content-Type-Options": "nosniff"},
		},
		{"none", &fakeVoted{}, 200, `{"words":{}}`, nil},
		{
			"the database is down", &fakeVoted{err: errors.New("connection refused to 10.0.0.1")}, 503,
			`{"error":"unavailable","message":"the voted words can't be read right now"}` + "\n",
			map[string]string{"Retry-After": "30", "Cache-Control": ""},
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			rec := httptest.NewRecorder()
			newVotedServer(tt.voted).Handler().ServeHTTP(rec, httptest.NewRequest("GET", votedWordsPath, nil))
			if rec.Code != tt.wantCode || rec.Body.String() != tt.wantBody {
				t.Errorf("got %d %s, want %d %s", rec.Code, rec.Body, tt.wantCode, tt.wantBody)
			}
			for name, want := range tt.wantHeader {
				if got := rec.Header().Get(name); got != want {
					t.Errorf("%s = %q, want %q", name, got, want)
				}
			}
		})
	}
	if code, _ := do(t, newVotedServer(&fakeVoted{}), "POST", votedWordsPath, ""); code != http.StatusMethodNotAllowed {
		t.Errorf("POST %s = %d, want 405", votedWordsPath, code)
	}
}

// The two paths are kept apart: each asks Postgres for its own answer, once per publishedFresh, and one failing
// doesn't fail the other.
func TestVotedWordsAreKeptApart(t *testing.T) {
	voted := &fakeVoted{err: errors.New("down")}
	counts := &fakeCounts{database: countsDatabase, months: monthly{}}
	s := newVotedServer(voted)
	s.opts.Counts = counts
	now := time.Date(2026, 12, 24, 10, 0, 0, 0, time.UTC)
	s.now = func() time.Time { return now }
	for range 3 {
		if code, _ := do(t, s, "GET", votedWordsPath, ""); code != 503 {
			t.Fatalf("GET %s = %d while Postgres fails, want 503", votedWordsPath, code)
		}
		if code, _ := do(t, s, "GET", answerCountsPath, ""); code != 200 {
			t.Fatalf("GET %s = %d while the voted words fail, want 200", answerCountsPath, code)
		}
	}
	if voted.asked.Load() != 1 || counts.asked.Load() != 1 {
		t.Errorf("Postgres was asked %d and %d times, want once each", voted.asked.Load(), counts.asked.Load())
	}
	voted.err = nil
	now = now.Add(publishedRetry)
	if code, _ := do(t, s, "GET", votedWordsPath, ""); code != 200 || voted.asked.Load() != 2 {
		t.Errorf("after the retry time: %d, asked %d times; want 200 and 2", code, voted.asked.Load())
	}
	now = now.Add(publishedFresh - time.Second)
	if do(t, s, "GET", votedWordsPath, ""); voted.asked.Load() != 2 {
		t.Errorf("a kept answer was asked for again: %d times", voted.asked.Load())
	}
}

// Every slot of the game's API taken: the words are still served, and never take a slot.
func TestVotedWordsOutsideTheLimit(t *testing.T) {
	s := newVotedServer(&fakeVoted{})
	for range cap(s.slots) {
		s.slots <- struct{}{}
	}
	if code, _ := do(t, s, "GET", votedWordsPath, ""); code != 200 {
		t.Errorf("GET %s with every slot taken = %d, want 200", votedWordsPath, code)
	}
}
