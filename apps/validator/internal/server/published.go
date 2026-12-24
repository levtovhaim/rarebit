package server

import (
	"context"
	"encoding/json"
	"net/http"
	"strconv"
	"sync"
	"time"
)

const (
	publishedFresh  = 10 * time.Minute // how long an answer is served again without asking Postgres
	publishedRetry  = 30 * time.Second // how long a failure is
	publishedAtOnce = 16               // requests for one path at once, waiting ones and slow readers included
)

// published is what one public path serves: the last answer, kept. Anyone may ask for it, so however many do, Postgres
// is asked by one request at a time, once per publishedFresh, or once per publishedRetry while it fails. Each path
// has slots of its own, not the game's (MaxInFlight): slow clients on the internet hold neither what checks answers
// nor the pod's memory.
type published struct {
	what  string // for its messages: "the counts"
	read  func(ctx context.Context) (any, error)
	slots chan struct{}

	mu    sync.Mutex
	body  []byte // nil after a failure
	until time.Time
}

func newPublished(what string, read func(ctx context.Context) (any, error)) *published {
	return &published{what: what, read: read, slots: make(chan struct{}, publishedAtOnce)}
}

// publish serves p as JSON that a cache may keep as long as this one does.
func (s *Server) publish(p *published) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		select {
		case p.slots <- struct{}{}:
			defer func() { <-p.slots }()
		default:
			w.Header().Set("Retry-After", strconv.Itoa(int(publishedRetry.Seconds())))
			w.Header().Set("Connection", "close")
			writeJSON(w, http.StatusServiceUnavailable, apiError{"busy", "too many requests for " + p.what + " at once"})
			return
		}
		body := s.publishedBody(r.Context(), p)
		if body == nil {
			w.Header().Set("Retry-After", strconv.Itoa(int(publishedRetry.Seconds())))
			writeJSON(w, http.StatusServiceUnavailable, apiError{"unavailable", p.what + " can't be read right now"})
			return
		}
		h := w.Header()
		h.Set("Content-Type", "application/json")
		h.Set("Cache-Control", "public, max-age="+strconv.Itoa(int(publishedFresh.Seconds())))
		h.Set("X-Content-Type-Options", "nosniff")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(body)
	}
}

// publishedBody is the kept answer, asked for again when it's too old; nil when Postgres didn't give one.
func (s *Server) publishedBody(ctx context.Context, p *published) []byte {
	p.mu.Lock()
	defer p.mu.Unlock()
	if s.now().Before(p.until) {
		return p.body
	}
	// Not the client's own context: one that hangs up must not turn into a failure served to the next.
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), s.opts.RequestTimeout)
	defer cancel()
	answer, err := p.read(ctx)
	var body []byte
	if err == nil {
		body, err = json.Marshal(answer)
	}
	if err != nil {
		s.opts.Log.Error("reading "+p.what+" failed", "err", err)
		p.body, p.until = nil, s.now().Add(publishedRetry)
		return nil
	}
	p.body, p.until = body, s.now().Add(publishedFresh)
	return body
}
