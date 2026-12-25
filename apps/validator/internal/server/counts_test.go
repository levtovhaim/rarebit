package server

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

type monthly = map[string]map[string]map[string]int64

// fakeCounts answers with what it holds, and counts how often it was asked.
type fakeCounts struct {
	database string
	months   monthly
	err      error
	asked    atomic.Int64
	wait     chan struct{} // when set, each call blocks until it's closed or its context ends
}

func (f *fakeCounts) AnswerCounts(ctx context.Context) (string, monthly, error) {
	f.asked.Add(1)
	if f.wait != nil {
		select {
		case <-f.wait:
		case <-ctx.Done():
			return "", nil, ctx.Err()
		}
	}
	return f.database, f.months, f.err
}

func newCountsServer(f *fakeCounts) *Server {
	s := newServer(fakeValidator{}, fakeReady{})
	s.opts.Counts, s.opts.VotedWords = f, &fakeVoted{}
	return s
}

const countsDatabase = "0f0e0d0c-0b0a-4908-8706-050403020100"

func TestAnswerCounts(t *testing.T) {
	tests := []struct {
		name       string
		counts     *fakeCounts
		wantCode   int
		wantBody   string
		wantHeader map[string]string
	}{
		{
			"counts per month, category and word", &fakeCounts{database: countsDatabase, months: monthly{
				"2026-12": {"country": {"ישראל": 3, "צרפת": 1}, "city": {"חיפה": 2}}, "2026-11": {"country": {"יוונ": 1}},
			}}, 200,
			`{"database":"` + countsDatabase + `","months":{"2026-11":{"country":{"יוונ":1}},"2026-12":{"city":{"חיפה":2},"country":{"ישראל":3,"צרפת":1}}}}`,
			map[string]string{"Content-Type": "application/json", "Cache-Control": "public, max-age=600", "X-Content-Type-Options": "nosniff"},
		},
		{
			"no answer yet", &fakeCounts{database: countsDatabase, months: monthly{}}, 200,
			`{"database":"` + countsDatabase + `","months":{}}`, nil,
		},
		{
			"the database is down", &fakeCounts{err: errors.New("connection refused to 10.0.0.1")}, 503,
			`{"error":"unavailable","message":"the counts can't be read right now"}` + "\n",
			map[string]string{"Retry-After": "30", "Cache-Control": ""},
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			rec := httptest.NewRecorder()
			newCountsServer(tt.counts).Handler().ServeHTTP(rec, httptest.NewRequest("GET", answerCountsPath, nil))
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
	if code, _ := do(t, newCountsServer(&fakeCounts{}), "POST", answerCountsPath, ""); code != http.StatusMethodNotAllowed {
		t.Errorf("POST %s = %d, want 405", answerCountsPath, code)
	}
}

// Postgres is asked once per publishedFresh, however many ask here; once per publishedRetry while it fails.
func TestAnswerCountsAskPostgresRarely(t *testing.T) {
	f := &fakeCounts{database: countsDatabase, months: monthly{}}
	s := newCountsServer(f)
	now := time.Date(2026, 12, 24, 10, 0, 0, 0, time.UTC)
	s.now = func() time.Time { return now }
	steps := []struct {
		name      string
		advance   time.Duration
		err       error
		wantCode  int
		wantAsked int64
	}{
		{"the first request asks", 0, nil, 200, 1},
		{"the next one doesn't", 0, nil, 200, 1},
		{"nor one just before the ten minutes end", publishedFresh - time.Second, nil, 200, 1},
		{"after them it asks again, and fails", time.Second, errors.New("down"), 503, 2},
		{"a failure is served again too", publishedRetry - time.Second, nil, 503, 2},
		{"for half a minute", time.Second, nil, 200, 3},
	}
	for _, step := range steps {
		now = now.Add(step.advance)
		f.err = step.err
		if code, _ := do(t, s, "GET", answerCountsPath, ""); code != step.wantCode || f.asked.Load() != step.wantAsked {
			t.Errorf("%s: %d after asking Postgres %d times, want %d after %d", step.name, code, f.asked.Load(), step.wantCode, step.wantAsked)
		}
	}
}

// Many at once: one of them asks Postgres, the first client hanging up doesn't fail the others, and past the
// limit a request is refused at once instead of waiting.
func TestAnswerCountsManyAtOnce(t *testing.T) {
	f := &fakeCounts{database: countsDatabase, months: monthly{}, wait: make(chan struct{})}
	s := newCountsServer(f)
	gone, hangUp := context.WithCancel(context.Background())
	first := make(chan int, 1)
	go func() {
		rec := httptest.NewRecorder()
		s.Handler().ServeHTTP(rec, httptest.NewRequest("GET", answerCountsPath, nil).WithContext(gone))
		first <- rec.Code
	}()
	for f.asked.Load() == 0 {
		time.Sleep(time.Millisecond)
	}
	hangUp()
	var wg sync.WaitGroup
	var served atomic.Int64
	for range publishedAtOnce - 1 {
		wg.Go(func() {
			if code, _ := do(t, s, "GET", answerCountsPath, ""); code == 200 {
				served.Add(1)
			}
		})
	}
	for deadline := time.Now().Add(10 * time.Second); len(s.counts.slots) < publishedAtOnce; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("%d requests hold a slot, want %d: some gave up waiting", len(s.counts.slots), publishedAtOnce)
		}
	}
	refused := make(chan string, 1)
	go func() {
		code, body := do(t, s, "GET", answerCountsPath, "")
		refused <- strconv.Itoa(code) + " " + body
	}()
	select {
	case got := <-refused:
		if !strings.HasPrefix(got, "503") || !strings.Contains(got, `"busy"`) {
			t.Errorf("one past the limit got %s, want 503 busy", got)
		}
	case <-time.After(10 * time.Second):
		t.Error("one past the limit waits, want 503 busy at once")
	}
	// The voted words have slots of their own: the counts' being taken holds none of them.
	if code, _ := do(t, s, "GET", votedWordsPath, ""); code != 200 {
		t.Errorf("GET %s with every slot of the counts taken = %d, want 200", votedWordsPath, code)
	}
	close(f.wait)
	wg.Wait()
	if code := <-first; code != 200 || served.Load() != publishedAtOnce-1 || f.asked.Load() != 1 {
		t.Errorf("the first got %d and %d of %d others 200, asking Postgres %d times; want 200, all of them and once",
			code, served.Load(), publishedAtOnce-1, f.asked.Load())
	}
	if code, _ := do(t, s, "GET", answerCountsPath, ""); code != 200 || len(s.counts.slots) != 0 {
		t.Errorf("afterwards it got %d with %d slots taken, want 200 and none", code, len(s.counts.slots))
	}
}

// Every slot of the game's API taken: the counts are still served, and never take a slot.
func TestAnswerCountsOutsideTheLimit(t *testing.T) {
	s := newCountsServer(&fakeCounts{database: countsDatabase, months: monthly{}})
	for range cap(s.slots) {
		s.slots <- struct{}{}
	}
	if code, _ := do(t, s, "GET", answerCountsPath, ""); code != 200 {
		t.Errorf("GET %s with every slot taken = %d, want 200", answerCountsPath, code)
	}
}

// The alert on a job that stopped saving reads this series (ADR 0192): it's there from the start, so increase()
// sees the first save.
func TestAnswerCountsMetric(t *testing.T) {
	s := newCountsServer(&fakeCounts{database: countsDatabase, months: monthly{}})
	series := `validator_http_requests_total{code="200",method="get",route="` + answerCountsPath + `"} `
	if _, body := do(t, s, "GET", "/metrics", ""); !strings.Contains(body, series+"0") {
		t.Errorf("/metrics before any request is missing %s0", series)
	}
	do(t, s, "GET", answerCountsPath, "")
	if _, body := do(t, s, "GET", "/metrics", ""); !strings.Contains(body, series+"1") {
		t.Errorf("/metrics after one request is missing %s1", series)
	}
}
