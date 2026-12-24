package server

import (
	"context"
	"encoding/json"
	"net/http"
	"strconv"
	"sync"
	"time"
)

// AnswerCounter counts the stored answers (store.Store in production).
type AnswerCounter interface {
	// AnswerCounts is the database's own name, and how many times each list word was answered in the last
	// months: month ("2026-12") → category → the word's normalized key → count.
	AnswerCounts(ctx context.Context) (database string, months map[string]map[string]map[string]int64, err error)
}

// answerCountsPath is the one path of the validator the internet reaches, and only where an environment's
// Ingress names it (ADR 0192): a scheduled job saves what it serves in the repository, which is public.
const answerCountsPath = "/answer-counts.json"

const (
	countsFresh  = 10 * time.Minute // how long an answer is served again without asking Postgres
	countsRetry  = 30 * time.Second // how long a failure is
	countsAtOnce = 16               // requests for the counts at once, waiting ones and slow readers included
)

// countsCache holds the last answer. Anyone may ask for the counts, so however many do, Postgres is asked by one
// request at a time, once per countsFresh, or once per countsRetry while it fails.
type countsCache struct {
	mu    sync.Mutex
	body  []byte // nil after a failure
	until time.Time
}

// answerCounts serves {"database": name, "months": {month: {category: {key: count}}}}. It has slots of its own, not
// the game's (MaxInFlight): slow clients on the internet hold neither what checks answers nor the pod's memory.
func (s *Server) answerCounts(w http.ResponseWriter, r *http.Request) {
	select {
	case s.countsSlots <- struct{}{}:
		defer func() { <-s.countsSlots }()
	default:
		w.Header().Set("Retry-After", strconv.Itoa(int(countsRetry.Seconds())))
		w.Header().Set("Connection", "close")
		writeJSON(w, http.StatusServiceUnavailable, apiError{"busy", "too many requests for the counts at once"})
		return
	}
	body := s.countsBody(r.Context())
	if body == nil {
		w.Header().Set("Retry-After", strconv.Itoa(int(countsRetry.Seconds())))
		writeJSON(w, http.StatusServiceUnavailable, apiError{"unavailable", "the counts can't be read right now"})
		return
	}
	h := w.Header()
	h.Set("Content-Type", "application/json")
	h.Set("Cache-Control", "public, max-age="+strconv.Itoa(int(countsFresh.Seconds())))
	h.Set("X-Content-Type-Options", "nosniff")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(body)
}

// countsBody is the cached answer, asked for again when it's too old; nil when Postgres didn't give one.
func (s *Server) countsBody(ctx context.Context) []byte {
	c := &s.counts
	c.mu.Lock()
	defer c.mu.Unlock()
	if s.now().Before(c.until) {
		return c.body
	}
	// Not the client's own context: one that hangs up must not turn into a failure served to the next.
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), s.opts.RequestTimeout)
	defer cancel()
	database, months, err := s.opts.Counts.AnswerCounts(ctx)
	var body []byte
	if err == nil {
		body, err = json.Marshal(struct {
			Database string                                 `json:"database"`
			Months   map[string]map[string]map[string]int64 `json:"months"`
		}{database, months})
	}
	if err != nil {
		s.opts.Log.Error("counting the answers failed", "err", err)
		c.body, c.until = nil, s.now().Add(countsRetry)
		return nil
	}
	c.body, c.until = body, s.now().Add(countsFresh)
	return body
}
