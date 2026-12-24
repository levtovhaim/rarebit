// Package server is the validator's HTTP API, its two public paths (the counts of the answers, /answer-counts.json,
// and the words players voted in, /voted-words.json) and the runtime endpoints (/healthz, /readyz, /metrics,
// /version), and runs them with a graceful drain.
package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"sync/atomic"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/collectors"
	"github.com/prometheus/client_golang/prometheus/promhttp"

	"github.com/levtovhaim/rarebit/apps/validator/internal/validate"
)

// Validator checks one answer, finds the entry closest to it, or picks entries for the game's
// bots (validate.Validator in production). New hands it the function that counts and logs a typo
// search cut at the candidate limit.
type Validator interface {
	Validate(ctx context.Context, category, letter, answer string) (validate.Outcome, error)
	Suggest(ctx context.Context, category, letter, answer string) (string, error)
	Words(ctx context.Context, category, letter string, count int) ([]string, error)
	OnTruncated(func(validate.Truncation))
}

// Catalog lists the playable categories (store.Store in production).
type Catalog interface {
	Categories(ctx context.Context) ([]validate.Category, error)
}

// ReadyChecker reports whether the dependencies can serve requests (store.Store in production).
type ReadyChecker interface {
	Ready(ctx context.Context) error
	// KeysBehind reports whether the latest content load wrote another normalizer build's key
	// set, so this process serves its own build's set from an earlier load (ADR 0152), and names
	// the latest load's build; as of the last successful Ready (false and "" before one).
	KeysBehind() (behind bool, latest string)
	// WordsLoaded is the entries per live category, counted when Ready saw a new content load
	// (nil before the first count).
	WordsLoaded() map[string]int
}

// Version is what /version reports.
type Version struct {
	Version    string `json:"version"`
	Normalizer string `json:"normalizer"`
	Unicode    string `json:"unicode"`
	Go         string `json:"go"`
}

// Options configures a Server.
type Options struct {
	Validator         Validator
	Catalog           Catalog
	Counts            AnswerCounter
	VotedWords        VotedWordLister
	Ready             ReadyChecker
	Log               *slog.Logger
	Version           Version
	BodyLimit         int64
	RequestTimeout    time.Duration // per validation, database included
	ReadyTimeout      time.Duration // per readiness check
	ReadHeaderTimeout time.Duration
	// MaxInFlight is how many API requests (/v1/*) are served at once, at least 1; past it a request
	// is shed at once with 503 busy and Retry-After (ADR 0128). The runtime endpoints are never shed.
	MaxInFlight int
}

// Drain is the shutdown sequence Run follows once its context ends.
type Drain struct {
	Delay           time.Duration // /readyz fails and keep-alives are off, requests still served
	ShutdownTimeout time.Duration // then in-flight requests get this long
	OnStart         func()        // called when the drain starts, e.g. to restore signal handling
}

// maxConcurrentSuggestions caps the suggestion lookups in flight, so they can never take the
// database pool from validation (ADR 0050): with the default DB_MAX_CONNS of 10, six connections
// stay for answers. A request beyond it gets 503 busy at once, and the game shows no suggestion.
const maxConcurrentSuggestions = 4

// suggestTimeout bounds a suggestion lookup below the game's 1 s wait, so the validator answers
// "no suggestion in time" before the game gives up on it.
const suggestTimeout = 800 * time.Millisecond

// maxWords is the most entries one /v1/words request may ask for: the game asks once per round
// for a few answers for its bots (ADR 0127).
const maxWords = 8

// retryAfterSeconds is the Retry-After a shed request gets: by then the requests in flight, each a few
// milliseconds of database work or 3 s at the most, have made room. The game adds jitter to it.
const retryAfterSeconds = "1"

// Server serves the API. Create it with New.
type Server struct {
	opts         Options
	draining     atomic.Bool
	answers      *prometheus.CounterVec
	suggestions  *prometheus.CounterVec
	truncated    *prometheus.CounterVec
	suggestSlots chan struct{}
	slots        chan struct{} // one per API request being served (MaxInFlight)
	shed         *prometheus.CounterVec
	counts       *published
	votedWords   *published
	now          func() time.Time // time.Now but in tests
	handler      http.Handler
}

// New builds the handler and registers the metrics on a registry of its own.
func New(opts Options) *Server {
	if opts.MaxInFlight < 1 {
		panic("server: MaxInFlight must be at least 1")
	}
	s := &Server{
		opts:         opts,
		suggestSlots: make(chan struct{}, maxConcurrentSuggestions),
		slots:        make(chan struct{}, opts.MaxInFlight),
		now:          time.Now,
	}
	s.counts = newPublished("the counts", s.readCounts)
	s.votedWords = newPublished("the voted words", s.readVotedWords)
	reg := prometheus.NewRegistry()
	reg.MustRegister(collectors.NewGoCollector(), collectors.NewProcessCollector(collectors.ProcessCollectorOpts{}))

	requests := prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "validator_http_requests_total", Help: "HTTP requests by route, method and status code.",
	}, []string{"route", "method", "code"})
	duration := prometheus.NewHistogramVec(prometheus.HistogramOpts{
		Name: "validator_http_request_duration_seconds", Help: "HTTP request latency by route and status code.",
		Buckets: []float64{.001, .0025, .005, .01, .025, .05, .1, .25, .5, 1, 2.5},
	}, []string{"route", "code"})
	s.answers = prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "validator_answers_total",
		Help: "Validated answers by result, and by match (valid) or reason (invalid).",
	}, []string{"result", "detail"})
	s.suggestions = prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "validator_suggestions_total",
		Help: "Suggestion requests by outcome: suggested, none, busy (refused: too many at once), timeout.",
	}, []string{"outcome"})
	s.truncated = prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "validator_fuzzy_candidates_truncated_total",
		Help: "Typo searches that found more entries than VALIDATOR_FUZZY_CANDIDATES and compared only the first ones, by use: match, suggest.",
	}, []string{"use"})
	for _, use := range []string{validate.TruncatedMatch, validate.TruncatedSuggest} {
		s.truncated.WithLabelValues(use) // both series from the start, at 0, so increase() sees the first one
	}
	draining := prometheus.NewGaugeFunc(prometheus.GaugeOpts{
		Name: "validator_draining", Help: "1 while the process is shutting down and /readyz fails.",
	}, func() float64 { return boolGauge(s.draining.Load()) })
	mismatch := prometheus.NewGaugeFunc(prometheus.GaugeOpts{
		Name: "validator_content_normalizer_mismatch",
		Help: "1 when the latest word-list load came from another normalizer build than this binary's: it serves its own build's keys, from an earlier load.",
	}, func() float64 { return boolGauge(s.normalizerMismatch()) })
	inFlight := prometheus.NewGaugeFunc(prometheus.GaugeOpts{
		Name: "validator_requests_in_flight",
		Help: "API requests being served (VALIDATOR_MAX_IN_FLIGHT at most).",
	}, func() float64 { return float64(len(s.slots)) })
	s.shed = prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "validator_requests_shed_total",
		Help: "API requests refused with 503 busy because VALIDATOR_MAX_IN_FLIGHT were already being served, by route.",
	}, []string{"route"})
	words := wordsLoaded{ready: opts.Ready, desc: prometheus.NewDesc("validator_words_loaded",
		"Word-list entries served per live category, counted when the readiness check sees a new content load.",
		[]string{"category"}, nil)}
	reg.MustRegister(requests, duration, s.answers, s.suggestions, s.truncated, draining, mismatch, inFlight, s.shed, words)
	opts.Validator.OnTruncated(s.fuzzyCandidatesTruncated)

	mux := http.NewServeMux()
	route := func(pattern, name string, h http.HandlerFunc) {
		labels := prometheus.Labels{"route": name}
		mux.Handle(pattern, promhttp.InstrumentHandlerDuration(duration.MustCurryWith(labels),
			promhttp.InstrumentHandlerCounter(requests.MustCurryWith(labels), h)))
	}
	// The API shares the in-flight limit; the runtime endpoints below never wait on it or get shed.
	api := func(pattern, name string, h http.HandlerFunc) {
		s.shed.WithLabelValues(name) // every series from the start, at 0, so increase() sees the first one
		route(pattern, name, s.limit(name, h))
	}
	api("POST /v1/validate", "/v1/validate", s.validate)
	api("POST /v1/suggest", "/v1/suggest", s.suggest)
	api("POST /v1/words", "/v1/words", s.words)
	api("GET /v1/categories", "/v1/categories", s.categories)
	// Public where an Ingress says so, so they're outside the API's limit (published.go). The series the alert on a
	// job that stopped saving the counts reads is there from the start.
	requests.WithLabelValues(answerCountsPath, "get", "200")
	route("GET "+answerCountsPath, answerCountsPath, s.publish(s.counts))
	route("GET "+votedWordsPath, votedWordsPath, s.publish(s.votedWords))
	route("GET /healthz", "/healthz", s.healthz)
	route("GET /readyz", "/readyz", s.readyz)
	route("GET /version", "/version", s.version)
	mux.Handle("GET /metrics", promhttp.HandlerFor(reg, promhttp.HandlerOpts{Registry: reg}))
	s.handler = mux
	return s
}

// Handler is the root HTTP handler.
func (s *Server) Handler() http.Handler { return s.handler }

// StartDrain makes /readyz fail, so the load balancer stops sending new requests while the
// ones in flight finish.
func (s *Server) StartDrain() { s.draining.Store(true) }

// Run serves on ln until ctx ends, then drains: /readyz fails and keep-alive connections are
// closed after their next response, so clients move to other pods while this one still serves
// for d.Delay; then it stops accepting connections and waits up to d.ShutdownTimeout for the
// requests in flight. It returns nil after a clean drain.
func (s *Server) Run(ctx context.Context, ln net.Listener, d Drain) error {
	srv := &http.Server{
		Handler:           s.handler,
		ReadHeaderTimeout: s.opts.ReadHeaderTimeout,
		ReadTimeout:       10 * time.Second,
		WriteTimeout:      10 * time.Second,
		IdleTimeout:       60 * time.Second,
		ErrorLog:          slog.NewLogLogger(s.opts.Log.Handler(), slog.LevelWarn),
	}
	failed := make(chan error, 1)
	go func() { failed <- srv.Serve(ln) }()
	s.opts.Log.Info("listening", "addr", ln.Addr().String())

	select {
	case err := <-failed:
		return err
	case <-ctx.Done():
	}
	s.StartDrain()
	srv.SetKeepAlivesEnabled(false)
	if d.OnStart != nil { // after the switches, so anything it triggers sees the server draining
		d.OnStart()
	}
	s.opts.Log.Info("draining", "drain_delay", d.Delay.String(), "shutdown_timeout", d.ShutdownTimeout.String())
	select {
	case err := <-failed:
		return err
	case <-time.After(d.Delay):
	}
	shutdownCtx, cancel := context.WithTimeout(context.Background(), d.ShutdownTimeout)
	defer cancel()
	if err := srv.Shutdown(shutdownCtx); err != nil {
		return fmt.Errorf("shutdown: %w", err)
	}
	s.opts.Log.Info("stopped")
	return nil
}

// limit serves h while a slot is free, and sheds the request otherwise: 503 busy with Retry-After, at
// once, before the body is read. Queueing past the limit would only hold the game's call until its
// own timeout while the database pool works through the line; a fast 503 lets it retry with jitter,
// or send the answer to the vote, while the requests already in flight finish (ADR 0128). The shed
// response closes its connection: the Service balances connections, not requests, so the retry opens
// a new one and may reach a replica with a free slot instead of this full one.
func (s *Server) limit(route string, h http.HandlerFunc) http.HandlerFunc {
	shed := s.shed.WithLabelValues(route)
	return func(w http.ResponseWriter, r *http.Request) {
		select {
		case s.slots <- struct{}{}:
			defer func() { <-s.slots }()
		default:
			shed.Inc()
			w.Header().Set("Retry-After", retryAfterSeconds)
			w.Header().Set("Connection", "close")
			writeJSON(w, http.StatusServiceUnavailable, apiError{"busy", "too many requests at once: try again shortly"})
			return
		}
		h(w, r)
	}
}

type request struct {
	Category string `json:"category"`
	Letter   string `json:"letter"`
	Answer   string `json:"answer"`
}

type apiError struct {
	Error   string `json:"error"`
	Message string `json:"message"`
}

// wordsRequest is the body of /v1/words.
type wordsRequest struct {
	Category string `json:"category"`
	Letter   string `json:"letter"`
	Count    int    `json:"count"`
}

// decode reads a {category, letter, answer} body, or writes the error and returns false.
func (s *Server) decode(w http.ResponseWriter, r *http.Request) (request, bool) {
	var req request
	return req, s.decodeJSON(w, r, &req, "{category, letter, answer}")
}

// decodeJSON reads a JSON body into v, refusing unknown fields, or writes the error and returns
// false. shape names the fields the endpoint takes, for the error message.
func (s *Server) decodeJSON(w http.ResponseWriter, r *http.Request, v any, shape string) bool {
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, s.opts.BodyLimit))
	dec.DisallowUnknownFields()
	if err := dec.Decode(v); err != nil {
		var tooBig *http.MaxBytesError
		if errors.As(err, &tooBig) {
			writeJSON(w, http.StatusRequestEntityTooLarge, apiError{"too_large", "request body is too large"})
			return false
		}
		writeJSON(w, http.StatusBadRequest, apiError{"bad_request", "body must be " + shape})
		return false
	}
	return true
}

// failed writes the response for a lookup error and reports whether there was one.
func (s *Server) failed(w http.ResponseWriter, category, what string, err error) bool {
	switch {
	case err == nil:
		return false
	case errors.Is(err, validate.ErrUnknownCategory):
		writeJSON(w, http.StatusBadRequest, apiError{"unknown_category", err.Error()})
	case errors.Is(err, validate.ErrBadLetter):
		writeJSON(w, http.StatusBadRequest, apiError{"bad_letter", err.Error()})
	default:
		// The answer text stays out of the logs: it's player input.
		s.opts.Log.Error(what+" failed", "category", category, "err", err)
		writeJSON(w, http.StatusServiceUnavailable, apiError{"unavailable", "the word lists can't be read right now"})
	}
	return true
}

func (s *Server) validate(w http.ResponseWriter, r *http.Request) {
	req, ok := s.decode(w, r)
	if !ok {
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), s.opts.RequestTimeout)
	defer cancel()
	out, err := s.opts.Validator.Validate(ctx, req.Category, req.Letter, req.Answer)
	if s.failed(w, req.Category, "validation", err) {
		return
	}
	detail := out.Match
	if out.Result == validate.Invalid {
		detail = out.Reason
	}
	s.answers.WithLabelValues(string(out.Result), detail).Inc()
	writeJSON(w, http.StatusOK, out)
}

// suggest answers {"suggestion": entry} with the word-list entry closest to an answer that
// matched nothing, or {"suggestion": null} (ADR 0050).
func (s *Server) suggest(w http.ResponseWriter, r *http.Request) {
	req, ok := s.decode(w, r)
	if !ok {
		return
	}
	select {
	case s.suggestSlots <- struct{}{}:
		defer func() { <-s.suggestSlots }()
	default:
		s.suggestions.WithLabelValues("busy").Inc()
		w.Header().Set("Retry-After", retryAfterSeconds)
		writeJSON(w, http.StatusServiceUnavailable, apiError{"busy", "too many suggestions at once"})
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), min(s.opts.RequestTimeout, suggestTimeout))
	defer cancel()
	word, err := s.opts.Validator.Suggest(ctx, req.Category, req.Letter, req.Answer)
	if err != nil && ctx.Err() != nil {
		// Out of time, or the game gave up: a slow bonus, not a database fault to page on.
		s.opts.Log.Debug("suggestion timed out", "category", req.Category)
		s.suggestions.WithLabelValues("timeout").Inc()
		writeJSON(w, http.StatusServiceUnavailable, apiError{"timeout", "no suggestion in time"})
		return
	}
	if s.failed(w, req.Category, "suggestion", err) {
		return
	}
	body := struct {
		Suggestion *string `json:"suggestion"`
	}{}
	outcome := "none"
	if word != "" {
		body.Suggestion, outcome = &word, "suggested"
	}
	s.suggestions.WithLabelValues(outcome).Inc()
	writeJSON(w, http.StatusOK, body)
}

// words answers {"words": [...]}: up to count distinct entries of the category that start with
// the letter, picked at random on each call, for the game's bots to answer with (ADR 0127);
// fewer, or [], when the list has fewer.
func (s *Server) words(w http.ResponseWriter, r *http.Request) {
	var req wordsRequest
	if !s.decodeJSON(w, r, &req, "{category, letter, count}") {
		return
	}
	if req.Count < 1 || req.Count > maxWords {
		writeJSON(w, http.StatusBadRequest, apiError{"bad_request", fmt.Sprintf("count must be 1 to %d", maxWords)})
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), s.opts.RequestTimeout)
	defer cancel()
	list, err := s.opts.Validator.Words(ctx, req.Category, req.Letter, req.Count)
	if s.failed(w, req.Category, "picking words", err) {
		return
	}
	if list == nil {
		list = []string{} // an empty array, not null
	}
	writeJSON(w, http.StatusOK, map[string][]string{"words": list})
}

// fuzzyCandidatesTruncated counts and logs a typo search that compared only the first
// VALIDATOR_FUZZY_CANDIDATES entries of its band: a typo of an entry after them is reported
// unknown, or gets no suggestion. The answer stays out of the log; the letter is one of the 22.
func (s *Server) fuzzyCandidatesTruncated(t validate.Truncation) {
	s.truncated.WithLabelValues(t.Use).Inc()
	s.opts.Log.Warn("typo search cut at the candidate limit: entries after it can't match",
		"use", t.Use, "category", t.Category, "letter", t.Letter, "limit", t.Limit)
}

func (s *Server) categories(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), s.opts.RequestTimeout)
	defer cancel()
	list, err := s.opts.Catalog.Categories(ctx)
	if err != nil {
		s.opts.Log.Error("listing categories failed", "err", err)
		writeJSON(w, http.StatusServiceUnavailable, apiError{"unavailable", "the word lists can't be read right now"})
		return
	}
	if list == nil {
		list = []validate.Category{} // an empty array, not null
	}
	writeJSON(w, http.StatusOK, map[string]any{"categories": list, "min_letter_words": validate.MinLetterWords})
}

func (s *Server) healthz(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

func (s *Server) readyz(w http.ResponseWriter, r *http.Request) {
	if s.draining.Load() {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"status": "draining"})
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), s.opts.ReadyTimeout)
	defer cancel()
	if err := s.opts.Ready.Ready(ctx); err != nil {
		s.opts.Log.Warn("not ready", "err", err)
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"status": "not_ready"})
		return
	}
	if behind, latest := s.opts.Ready.KeysBehind(); behind {
		// Not a readiness failure: during a rollout the old pods would all drop out at once, and their
		// own build's keys still match their answers (ADR 0152).
		s.opts.Log.Warn("serving this build's word-list keys from an earlier load: the latest load came from another normalizer build",
			"latest", latest, "running", s.opts.Version.Normalizer+"+unicode-"+s.opts.Version.Unicode)
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ready"})
}

func (s *Server) normalizerMismatch() bool {
	behind, _ := s.opts.Ready.KeysBehind()
	return behind
}

func (s *Server) version(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, s.opts.Version)
}

// wordsLoaded reports validator_words_loaded at each scrape: one series per live category, from
// the readiness check's latest count, and none before its first.
type wordsLoaded struct {
	desc  *prometheus.Desc
	ready ReadyChecker
}

func (c wordsLoaded) Describe(ch chan<- *prometheus.Desc) { ch <- c.desc }

func (c wordsLoaded) Collect(ch chan<- prometheus.Metric) {
	for category, n := range c.ready.WordsLoaded() {
		ch <- prometheus.MustNewConstMetric(c.desc, prometheus.GaugeValue, float64(n), category)
	}
}

func boolGauge(b bool) float64 {
	if b {
		return 1
	}
	return 0
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

// CheckReady asks a running server's /readyz on this host, for health checks in an image with no
// shell or curl (`validator check-ready`). addr is the server's listen address, as in
// VALIDATOR_ADDR; an empty host means the loopback address.
func CheckReady(addr string, timeout time.Duration) error {
	host, port, err := net.SplitHostPort(addr)
	if err != nil {
		return fmt.Errorf("listen address %q: %w", addr, err)
	}
	if host == "" || host == "0.0.0.0" || host == "::" {
		host = "127.0.0.1"
	}
	client := &http.Client{Timeout: timeout}
	resp, err := client.Get("http://" + net.JoinHostPort(host, port) + "/readyz")
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("/readyz returned %d", resp.StatusCode)
	}
	return nil
}
