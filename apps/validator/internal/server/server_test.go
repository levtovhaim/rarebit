package server

import (
	"bytes"
	"context"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/levtovhaim/rarebit/apps/validator/internal/validate"
)

type fakeValidator struct {
	out        validate.Outcome
	suggestion string
	words      []string // the entries Words picks from, the first count of them
	err        error
}

func (f fakeValidator) Validate(context.Context, string, string, string) (validate.Outcome, error) {
	return f.out, f.err
}

func (f fakeValidator) Suggest(context.Context, string, string, string) (string, error) {
	return f.suggestion, f.err
}

func (f fakeValidator) Words(_ context.Context, _, _ string, count int) ([]string, error) {
	if f.err != nil {
		return nil, f.err
	}
	return f.words[:min(count, len(f.words))], nil
}

func (fakeValidator) OnTruncated(func(validate.Truncation)) {}

// truncatingValidator keeps the function New hands it, so a test can report a cut search.
type truncatingValidator struct {
	fakeValidator
	report func(validate.Truncation)
}

func (v *truncatingValidator) OnTruncated(f func(validate.Truncation)) { v.report = f }

type fakeReady struct {
	err    error
	behind bool
	latest string
	words  map[string]int
}

func (f fakeReady) Ready(context.Context) error              { return f.err }
func (f fakeReady) KeysBehind() (behind bool, latest string) { return f.behind, f.latest }
func (f fakeReady) WordsLoaded() map[string]int              { return f.words }

func newServer(v Validator, ready ReadyChecker) *Server {
	return New(Options{
		Validator: v, Catalog: fakeCatalog{}, Ready: ready, Log: slog.New(slog.NewJSONHandler(io.Discard, nil)),
		Version: Version{Version: "abc1234", Normalizer: "0.1.0", Unicode: "16.0.0"}, BodyLimit: 256,
		RequestTimeout: time.Second, ReadyTimeout: time.Second, ReadHeaderTimeout: time.Second, MaxInFlight: 32,
	})
}

func do(t *testing.T, s *Server, method, path, body string) (int, string) {
	t.Helper()
	rec := httptest.NewRecorder()
	s.Handler().ServeHTTP(rec, httptest.NewRequest(method, path, strings.NewReader(body)))
	return rec.Code, rec.Body.String()
}

func TestValidate(t *testing.T) {
	valid := validate.Outcome{Result: validate.Valid, Match: "exact", Entry: "ישראל", Key: "ישראל"}
	tests := []struct {
		name     string
		v        fakeValidator
		body     string
		wantCode int
		wantBody string
	}{
		{"valid", fakeValidator{out: valid}, `{"category":"country","letter":"י","answer":"ישראל"}`, 200, `"result":"valid"`},
		{"malformed json", fakeValidator{}, `{"category":`, 400, `"bad_request"`},
		{"unknown field", fakeValidator{}, `{"category":"c","extra":1}`, 400, `"bad_request"`},
		{"body too large", fakeValidator{}, `{"answer":"` + strings.Repeat("א", 200) + `"}`, 413, `"too_large"`},
		{"unknown category", fakeValidator{err: validate.ErrUnknownCategory}, `{}`, 400, `"unknown_category"`},
		{"bad letter", fakeValidator{err: validate.ErrBadLetter}, `{}`, 400, `"bad_letter"`},
		{"store down", fakeValidator{err: errors.New("connection refused")}, `{}`, 503, `"unavailable"`},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			code, body := do(t, newServer(tt.v, fakeReady{}), "POST", "/v1/validate", tt.body)
			if code != tt.wantCode || !strings.Contains(body, tt.wantBody) {
				t.Errorf("got %d %s, want %d with %s", code, body, tt.wantCode, tt.wantBody)
			}
		})
	}
}

func TestValidateRejectsGet(t *testing.T) {
	if code, _ := do(t, newServer(fakeValidator{}, fakeReady{}), "GET", "/v1/validate", ""); code != http.StatusMethodNotAllowed {
		t.Errorf("GET /v1/validate = %d, want 405", code)
	}
}

func TestSuggest(t *testing.T) {
	answer := `{"category":"country","letter":"נ","answer":"נורבגיה"}`
	tests := []struct {
		name     string
		v        fakeValidator
		body     string
		wantCode int
		wantBody string
	}{
		{"an entry is close", fakeValidator{suggestion: "נורווגיה"}, answer, 200, `{"suggestion":"נורווגיה"}`},
		{"nothing close", fakeValidator{}, answer, 200, `{"suggestion":null}`},
		{"malformed json", fakeValidator{}, `{"category":`, 400, `"bad_request"`},
		{"body too large", fakeValidator{}, `{"answer":"` + strings.Repeat("א", 200) + `"}`, 413, `"too_large"`},
		{"unknown category", fakeValidator{err: validate.ErrUnknownCategory}, `{}`, 400, `"unknown_category"`},
		{"bad letter", fakeValidator{err: validate.ErrBadLetter}, `{}`, 400, `"bad_letter"`},
		{"store down", fakeValidator{err: errors.New("connection refused")}, `{}`, 503, `"unavailable"`},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			code, body := do(t, newServer(tt.v, fakeReady{}), "POST", "/v1/suggest", tt.body)
			if code != tt.wantCode || !strings.Contains(body, tt.wantBody) {
				t.Errorf("got %d %s, want %d with %s", code, body, tt.wantCode, tt.wantBody)
			}
		})
	}
	if code, _ := do(t, newServer(fakeValidator{}, fakeReady{}), "GET", "/v1/suggest", ""); code != http.StatusMethodNotAllowed {
		t.Errorf("GET /v1/suggest = %d, want 405", code)
	}
}

func TestSuggestionsMetric(t *testing.T) {
	s := newServer(fakeValidator{suggestion: "נורווגיה"}, fakeReady{})
	do(t, s, "POST", "/v1/suggest", `{"category":"country","letter":"נ","answer":"נורבגיה"}`)
	if _, body := do(t, s, "GET", "/metrics", ""); !strings.Contains(body, `validator_suggestions_total{outcome="suggested"} 1`) {
		t.Errorf("/metrics has no suggested count:\n%s", body)
	}
}

// With every slot taken, a suggestion is refused at once, and validation still answers: the
// suggestions can't take the database pool from it.
func TestSuggestBusy(t *testing.T) {
	s := newServer(fakeValidator{suggestion: "נורווגיה", out: validate.Outcome{Result: validate.Unknown}}, fakeReady{})
	for range maxConcurrentSuggestions {
		s.suggestSlots <- struct{}{}
	}
	answer := `{"category":"country","letter":"נ","answer":"נורבגיה"}`
	if code, body := do(t, s, "POST", "/v1/suggest", answer); code != http.StatusServiceUnavailable || !strings.Contains(body, `"busy"`) {
		t.Errorf("POST /v1/suggest with no slot = %d %s, want 503 busy", code, body)
	}
	if code, _ := do(t, s, "POST", "/v1/validate", answer); code != http.StatusOK {
		t.Errorf("POST /v1/validate with no suggestion slot = %d, want 200", code)
	}
	if _, body := do(t, s, "GET", "/metrics", ""); !strings.Contains(body, `validator_suggestions_total{outcome="busy"} 1`) {
		t.Errorf("/metrics has no busy count:\n%s", body)
	}
	<-s.suggestSlots // one slot free again: served
	if code, body := do(t, s, "POST", "/v1/suggest", answer); code != http.StatusOK || !strings.Contains(body, "נורווגיה") {
		t.Errorf("POST /v1/suggest with a free slot = %d %s, want 200 with the suggestion", code, body)
	}
}

func TestWords(t *testing.T) {
	fruit := fakeValidator{words: []string{"אגס", "אננס", "אפרסק"}}
	tests := []struct {
		name     string
		v        fakeValidator
		body     string
		wantCode int
		wantBody string
	}{
		{"fewer than the list holds", fruit, `{"category":"fruit","letter":"א","count":2}`, 200, `{"words":["אגס","אננס"]}`},
		{"more than the list holds: all of it", fruit, `{"category":"fruit","letter":"א","count":8}`, 200, `{"words":["אגס","אננס","אפרסק"]}`},
		{"count 1", fruit, `{"category":"fruit","letter":"א","count":1}`, 200, `{"words":["אגס"]}`},
		{"none: an empty array", fakeValidator{}, `{"category":"fruit","letter":"ג","count":3}`, 200, `{"words":[]}`},
		{"count 0", fruit, `{"category":"fruit","letter":"א","count":0}`, 400, `"bad_request"`},
		{"count missing", fruit, `{"category":"fruit","letter":"א"}`, 400, `"bad_request"`},
		{"count 9", fruit, `{"category":"fruit","letter":"א","count":9}`, 400, `"bad_request"`},
		{"count negative", fruit, `{"category":"fruit","letter":"א","count":-1}`, 400, `"bad_request"`},
		{"count not a whole number", fruit, `{"category":"fruit","letter":"א","count":2.5}`, 400, `"bad_request"`},
		{"count as a string", fruit, `{"category":"fruit","letter":"א","count":"2"}`, 400, `"bad_request"`},
		{"an answer field", fruit, `{"category":"fruit","letter":"א","count":2,"answer":"אגס"}`, 400, `"bad_request"`},
		{"malformed json", fruit, `{"category":`, 400, `"bad_request"`},
		{"body too large", fruit, `{"category":"` + strings.Repeat("א", 200) + `"}`, 413, `"too_large"`},
		{"unknown category", fakeValidator{err: validate.ErrUnknownCategory}, `{"category":"planet","letter":"א","count":2}`, 400, `"unknown_category"`},
		{"bad letter", fakeValidator{err: validate.ErrBadLetter}, `{"category":"fruit","letter":"ם","count":2}`, 400, `"bad_letter"`},
		{"store down", fakeValidator{err: errors.New("connection refused")}, `{"category":"fruit","letter":"א","count":2}`, 503, `"unavailable"`},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			code, body := do(t, newServer(tt.v, fakeReady{}), "POST", "/v1/words", tt.body)
			if code != tt.wantCode || !strings.Contains(body, tt.wantBody) {
				t.Errorf("got %d %s, want %d with %s", code, body, tt.wantCode, tt.wantBody)
			}
		})
	}
	if code, _ := do(t, newServer(fruit, fakeReady{}), "GET", "/v1/words", ""); code != http.StatusMethodNotAllowed {
		t.Errorf("GET /v1/words = %d, want 405", code)
	}
}

// /v1/words is counted and timed by route, like the other API routes.
func TestWordsMetrics(t *testing.T) {
	s := newServer(fakeValidator{words: []string{"אגס"}}, fakeReady{})
	do(t, s, "POST", "/v1/words", `{"category":"fruit","letter":"א","count":1}`)
	do(t, s, "POST", "/v1/words", `{"category":"fruit","letter":"א","count":9}`)
	_, body := do(t, s, "GET", "/metrics", "")
	for _, want := range []string{
		`validator_http_requests_total{code="200",method="post",route="/v1/words"} 1`,
		`validator_http_requests_total{code="400",method="post",route="/v1/words"} 1`,
		`validator_http_request_duration_seconds_count{code="200",route="/v1/words"} 1`,
	} {
		if !strings.Contains(body, want) {
			t.Errorf("/metrics is missing %s", want)
		}
	}
}

func TestReadyz(t *testing.T) {
	s := newServer(fakeValidator{}, fakeReady{})
	if code, _ := do(t, s, "GET", "/readyz", ""); code != 200 {
		t.Errorf("ready: got %d, want 200", code)
	}
	if code, _ := do(t, newServer(fakeValidator{}, fakeReady{err: errors.New("db down")}), "GET", "/readyz", ""); code != 503 {
		t.Errorf("database down: got %d, want 503", code)
	}
	s.StartDrain()
	if code, body := do(t, s, "GET", "/readyz", ""); code != 503 || !strings.Contains(body, "draining") {
		t.Errorf("draining: got %d %s, want 503 draining", code, body)
	}
	if code, _ := do(t, s, "GET", "/healthz", ""); code != 200 {
		t.Errorf("healthz while draining: got %d, want 200 (liveness must not fail on drain)", code)
	}
}

func TestVersionAndMetrics(t *testing.T) {
	s := newServer(fakeValidator{out: validate.Outcome{Result: validate.Unknown}}, fakeReady{})
	if _, body := do(t, s, "GET", "/version", ""); !strings.Contains(body, `"version":"abc1234"`) {
		t.Errorf("/version = %s", body)
	}
	do(t, s, "POST", "/v1/validate", `{}`)
	_, body := do(t, s, "GET", "/metrics", "")
	for _, want := range []string{
		`validator_answers_total{detail="",result="unknown"} 1`,
		`validator_http_requests_total{code="200",method="post",route="/v1/validate"} 1`,
		`validator_draining 0`,
		`go_goroutines`,
	} {
		if !strings.Contains(body, want) {
			t.Errorf("/metrics is missing %s", want)
		}
	}
}

// A typo search cut at the candidate limit is counted by its use and logged once, at warn, with
// what's needed to find the band; both series exist from the start.
func TestFuzzyCandidatesTruncated(t *testing.T) {
	tests := []struct {
		use           string
		want, wantNot string
	}{
		{validate.TruncatedMatch, `validator_fuzzy_candidates_truncated_total{use="match"} 1`, `validator_fuzzy_candidates_truncated_total{use="suggest"} 0`},
		{validate.TruncatedSuggest, `validator_fuzzy_candidates_truncated_total{use="suggest"} 1`, `validator_fuzzy_candidates_truncated_total{use="match"} 0`},
	}
	for _, tt := range tests {
		t.Run(tt.use, func(t *testing.T) {
			v := &truncatingValidator{}
			var logs bytes.Buffer
			s := New(Options{
				Validator: v, Catalog: fakeCatalog{}, Ready: fakeReady{}, Log: slog.New(slog.NewJSONHandler(&logs, nil)),
				BodyLimit: 256, RequestTimeout: time.Second, ReadyTimeout: time.Second, ReadHeaderTimeout: time.Second,
				MaxInFlight: 32,
			})
			if v.report == nil {
				t.Fatal("New didn't hand the validator a function for cut searches")
			}
			_, before := do(t, s, "GET", "/metrics", "")
			for _, use := range []string{"match", "suggest"} {
				if want := `validator_fuzzy_candidates_truncated_total{use="` + use + `"} 0`; !strings.Contains(before, want) {
					t.Errorf("/metrics before any cut is missing %s", want)
				}
			}
			v.report(validate.Truncation{Use: tt.use, Category: "object", Letter: "מ", Limit: 500})
			_, body := do(t, s, "GET", "/metrics", "")
			if !strings.Contains(body, tt.want) || !strings.Contains(body, tt.wantNot) {
				t.Errorf("/metrics after one %s cut: want %s and %s", tt.use, tt.want, tt.wantNot)
			}
			lines := strings.Split(strings.TrimSpace(logs.String()), "\n")
			if len(lines) != 1 {
				t.Fatalf("got %d log lines, want 1:\n%s", len(lines), logs.String())
			}
			for _, want := range []string{`"level":"WARN"`, `"use":"` + tt.use + `"`, `"category":"object"`, `"letter":"מ"`, `"limit":500`} {
				if !strings.Contains(lines[0], want) {
					t.Errorf("log line %s is missing %s", lines[0], want)
				}
			}
		})
	}
}

// The latest load wrote another build's key set: the pod serves its own build's set from an earlier load.
// That is a metric and a warning, never a readiness failure (ADR 0152).
func TestNormalizerMismatchMetric(t *testing.T) {
	tests := []struct {
		name    string
		ready   fakeReady
		want    string
		warning bool
	}{
		{"this build wrote the latest load", fakeReady{latest: "0.1.0+unicode-16.0.0"}, "validator_content_normalizer_mismatch 0", false},
		{"another build wrote the latest load", fakeReady{behind: true, latest: "0.2.0+unicode-16.0.0"}, "validator_content_normalizer_mismatch 1", true},
		{"nothing loaded yet", fakeReady{}, "validator_content_normalizer_mismatch 0", false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			var logs bytes.Buffer
			s := newServer(fakeValidator{}, tt.ready)
			s.opts.Log = slog.New(slog.NewJSONHandler(&logs, nil))
			if code, _ := do(t, s, "GET", "/readyz", ""); code != 200 {
				t.Errorf("/readyz = %d, want 200: serving keys from an earlier load must not fail readiness", code)
			}
			if _, body := do(t, s, "GET", "/metrics", ""); !strings.Contains(body, tt.want) {
				t.Errorf("/metrics is missing %q", tt.want)
			}
			warned := strings.Contains(logs.String(), "from an earlier load")
			if warned != tt.warning {
				t.Errorf("warning logged = %v, want %v: %s", warned, tt.warning, logs.String())
			}
			if tt.warning {
				for _, want := range []string{`"latest":"0.2.0+unicode-16.0.0"`, `"running":"0.1.0+unicode-16.0.0"`} {
					if !strings.Contains(logs.String(), want) {
						t.Errorf("the warning is missing %s: %s", want, logs.String())
					}
				}
			}
		})
	}
}

func TestWordsLoadedMetric(t *testing.T) {
	tests := []struct {
		name    string
		words   map[string]int
		want    []string
		wantNot string
	}{
		{"nothing counted yet", nil, nil, "validator_words_loaded"},
		{"each live category", map[string]int{"country": 245, "city": 180},
			[]string{`validator_words_loaded{category="city"} 180`, `validator_words_loaded{category="country"} 245`}, ""},
		{"a category left with no words", map[string]int{"country": 245, "surname": 0},
			[]string{`validator_words_loaded{category="surname"} 0`}, ""},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, body := do(t, newServer(fakeValidator{}, fakeReady{words: tt.words}), "GET", "/metrics", "")
			for _, want := range tt.want {
				if !strings.Contains(body, want) {
					t.Errorf("/metrics is missing %s", want)
				}
			}
			if tt.wantNot != "" && strings.Contains(body, tt.wantNot) {
				t.Errorf("/metrics has %s before any count", tt.wantNot)
			}
			if got := strings.Count(body, "\nvalidator_words_loaded{"); got != len(tt.words) {
				t.Errorf("/metrics has %d validator_words_loaded series, want %d", got, len(tt.words))
			}
		})
	}
}

// blockingValidator holds one request until release is closed, to have a request in flight.
type blockingValidator struct {
	started chan struct{}
	release chan struct{}
}

func (b blockingValidator) Validate(ctx context.Context, _, _, _ string) (validate.Outcome, error) {
	close(b.started)
	select {
	case <-b.release:
		return validate.Outcome{Result: validate.Unknown}, nil
	case <-ctx.Done():
		return validate.Outcome{}, ctx.Err()
	}
}

func (b blockingValidator) Suggest(context.Context, string, string, string) (string, error) {
	return "", nil
}

func (b blockingValidator) Words(context.Context, string, string, int) ([]string, error) {
	return nil, nil
}

func (blockingValidator) OnTruncated(func(validate.Truncation)) {}

func TestRunDrains(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	base := "http://" + ln.Addr().String()
	v := blockingValidator{started: make(chan struct{}), release: make(chan struct{})}
	s := newServer(v, fakeReady{})
	ctx, cancel := context.WithCancel(context.Background())
	drainStarted := make(chan struct{})
	const delay = 300 * time.Millisecond
	done := make(chan error, 1)
	go func() {
		done <- s.Run(ctx, ln, Drain{Delay: delay, ShutdownTimeout: 3 * time.Second, OnStart: func() { close(drainStarted) }})
	}()

	// A request that is still in flight when the drain starts, and when Shutdown starts.
	inflight := make(chan int, 1)
	go func() {
		resp, err := http.Post(base+"/v1/validate", "application/json", strings.NewReader(`{}`))
		if err != nil {
			inflight <- 0
			return
		}
		resp.Body.Close()
		inflight <- resp.StatusCode
	}()
	<-v.started
	cancel()
	<-drainStarted

	// While draining: still serving, /readyz fails, and every response closes its connection.
	resp, err := http.Get(base + "/readyz")
	if err != nil {
		t.Fatalf("GET /readyz while draining: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != 503 || !resp.Close {
		t.Errorf("/readyz while draining = %d, close=%v; want 503 with Connection: close", resp.StatusCode, resp.Close)
	}
	resp, err = http.Get(base + "/healthz")
	if err != nil || resp.StatusCode != 200 {
		t.Errorf("/healthz while draining = %v %v, want 200", resp, err)
	} else {
		resp.Body.Close()
	}

	time.Sleep(delay + 100*time.Millisecond) // Shutdown has begun; the request is still running
	close(v.release)
	if code := <-inflight; code != 200 {
		t.Errorf("in-flight request = %d, want 200: Shutdown must let it finish", code)
	}
	if err := <-done; err != nil {
		t.Errorf("Run() = %v, want nil after a clean drain", err)
	}
	if _, err := http.Get(base + "/healthz"); err == nil {
		t.Error("the server still accepts connections after Run returned")
	}
}

func TestRunReturnsServeErrors(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ln.Close()
	err = newServer(fakeValidator{}, fakeReady{}).Run(context.Background(), ln, Drain{Delay: time.Millisecond, ShutdownTimeout: time.Second})
	if err == nil {
		t.Error("Run() on a closed listener = nil, want the error")
	}
}

func TestCheckReady(t *testing.T) {
	ready := httptest.NewServer(newServer(fakeValidator{}, fakeReady{}).Handler())
	defer ready.Close()
	notReady := httptest.NewServer(newServer(fakeValidator{}, fakeReady{err: errors.New("db down")}).Handler())
	defer notReady.Close()
	port := func(s *httptest.Server) string { _, p, _ := net.SplitHostPort(s.Listener.Addr().String()); return p }

	tests := []struct {
		name, addr string
		wantErr    bool
	}{
		{"ready, any-host address", ":" + port(ready), false},
		{"ready, explicit host", "127.0.0.1:" + port(ready), false},
		{"not ready", ":" + port(notReady), true},
		{"nothing listening", "127.0.0.1:1", true},
		{"bad address", "no-port", true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if err := CheckReady(tt.addr, time.Second); (err != nil) != tt.wantErr {
				t.Errorf("CheckReady(%q) = %v, want error: %v", tt.addr, err, tt.wantErr)
			}
		})
	}
}

type fakeCatalog struct {
	list []validate.Category
	err  error
}

func (f fakeCatalog) Categories(context.Context) ([]validate.Category, error) { return f.list, f.err }

func TestCategories(t *testing.T) {
	country := validate.Category{ID: "country", Name: "ארץ", Kind: "regular", Letters: []string{"א", "ב"}}
	tests := []struct {
		name     string
		catalog  fakeCatalog
		wantCode int
		wantBody string
	}{
		{"listed", fakeCatalog{list: []validate.Category{country}}, 200, `"categories":[{"id":"country","name":"ארץ","kind":"regular","letters":["א","ב"]}]`},
		{"none loaded: an empty array", fakeCatalog{}, 200, `"categories":[]`},
		{"store down", fakeCatalog{err: errors.New("connection refused")}, 503, `"unavailable"`},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			s := New(Options{
				Validator: fakeValidator{}, Catalog: tt.catalog, Ready: fakeReady{},
				Log: slog.New(slog.NewJSONHandler(io.Discard, nil)), BodyLimit: 256,
				RequestTimeout: time.Second, ReadyTimeout: time.Second, MaxInFlight: 32,
			})
			code, body := do(t, s, "GET", "/v1/categories", "")
			if code != tt.wantCode || !strings.Contains(body, tt.wantBody) {
				t.Errorf("got %d %s, want %d with %s", code, body, tt.wantCode, tt.wantBody)
			}
		})
	}
}

// TestShedsPastTheLimit fills every slot, as MaxInFlight requests being served would: each API route
// then answers 503 busy with Retry-After at once, while the runtime endpoints still answer (ADR 0128).
func TestShedsPastTheLimit(t *testing.T) {
	answer := `{"category":"country","letter":"י","answer":"ישראל"}`
	tests := []struct {
		method, path, body string
	}{
		{"POST", "/v1/validate", answer},
		{"POST", "/v1/suggest", answer},
		{"POST", "/v1/words", `{"category":"country","letter":"י","count":3}`},
		{"GET", "/v1/categories", ""},
	}
	s := newServer(fakeValidator{out: validate.Outcome{Result: validate.Valid}, words: []string{"ישראל"}}, fakeReady{})
	for range cap(s.slots) {
		s.slots <- struct{}{}
	}
	for _, tt := range tests {
		t.Run(tt.path, func(t *testing.T) {
			rec := httptest.NewRecorder()
			s.Handler().ServeHTTP(rec, httptest.NewRequest(tt.method, tt.path, strings.NewReader(tt.body)))
			if rec.Code != http.StatusServiceUnavailable || !strings.Contains(rec.Body.String(), `"busy"`) {
				t.Errorf("%s %s with every slot taken = %d %s, want 503 busy", tt.method, tt.path, rec.Code, rec.Body.String())
			}
			if got := rec.Header().Get("Retry-After"); got != "1" {
				t.Errorf("Retry-After = %q, want 1", got)
			}
			if got := rec.Header().Get("Connection"); got != "close" {
				t.Errorf("Connection = %q, want close: the retry must open a new connection", got)
			}
		})
	}
	for _, path := range []string{"/healthz", "/readyz", "/version", "/metrics"} {
		if code, _ := do(t, s, "GET", path, ""); code != http.StatusOK {
			t.Errorf("GET %s with every slot taken = %d, want 200: the runtime endpoints are never shed", path, code)
		}
	}
	_, metrics := do(t, s, "GET", "/metrics", "")
	for _, want := range []string{
		`validator_requests_in_flight 32`,
		`validator_requests_shed_total{route="/v1/validate"} 1`,
		`validator_requests_shed_total{route="/v1/suggest"} 1`,
		`validator_requests_shed_total{route="/v1/words"} 1`,
		`validator_requests_shed_total{route="/v1/categories"} 1`,
	} {
		if !strings.Contains(metrics, want) {
			t.Errorf("/metrics lacks %s", want)
		}
	}
	<-s.slots // one request done: the next is served
	if code, body := do(t, s, "POST", "/v1/validate", answer); code != http.StatusOK {
		t.Errorf("POST /v1/validate with a slot free = %d %s, want 200", code, body)
	}
}

// holdingValidator holds every validation until release is closed, and signals each on started, so a
// test can keep several requests in flight (blockingValidator holds one).
type holdingValidator struct {
	fakeValidator
	started chan struct{}
	release chan struct{}
}

func (b holdingValidator) Validate(ctx context.Context, _, _, _ string) (validate.Outcome, error) {
	b.started <- struct{}{}
	select {
	case <-b.release:
		return validate.Outcome{Result: validate.Valid, Key: "ישראל"}, nil
	case <-ctx.Done():
		return validate.Outcome{}, ctx.Err()
	}
}

// TestShedsConcurrentRequests runs real requests: with MaxInFlight of them held in the database, the
// next one is shed at once, and once they finish the slots serve again.
func TestShedsConcurrentRequests(t *testing.T) {
	v := holdingValidator{started: make(chan struct{}, 2), release: make(chan struct{})}
	s := New(Options{
		Validator: v, Catalog: fakeCatalog{}, Ready: fakeReady{}, Log: slog.New(slog.NewJSONHandler(io.Discard, nil)),
		BodyLimit: 256, RequestTimeout: 5 * time.Second, ReadyTimeout: time.Second, ReadHeaderTimeout: time.Second,
		MaxInFlight: 2,
	})
	srv := httptest.NewServer(s.Handler())
	defer srv.Close()
	post := func() (*http.Response, error) {
		return http.Post(srv.URL+"/v1/validate", "application/json",
			strings.NewReader(`{"category":"country","letter":"י","answer":"ישראל"}`))
	}

	held := make(chan int, 2)
	for range 2 {
		go func() {
			res, err := post()
			if err != nil {
				held <- 0
				return
			}
			res.Body.Close()
			held <- res.StatusCode
		}()
	}
	for range 2 {
		select {
		case <-v.started:
		case <-time.After(5 * time.Second):
			t.Fatal("the first two requests never reached the validator")
		}
	}

	start := time.Now()
	res, err := post()
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(res.Body)
	res.Body.Close()
	if res.StatusCode != http.StatusServiceUnavailable || res.Header.Get("Retry-After") != "1" || !bytes.Contains(body, []byte(`"busy"`)) {
		t.Errorf("third request = %d (Retry-After %q) %s, want 503 busy with Retry-After 1", res.StatusCode, res.Header.Get("Retry-After"), body)
	}
	if !res.Close {
		t.Error("the shed response kept its connection open: the retry would reuse it, to the same full replica")
	}
	if took := time.Since(start); took > time.Second {
		t.Errorf("shedding took %s: it must answer at once, not wait for a slot", took)
	}

	close(v.release)
	for range 2 {
		if code := <-held; code != http.StatusOK {
			t.Errorf("a held request ended with %d, want 200", code)
		}
	}
	// The slots are free again: the gauge is back at 0, and the next request is served.
	if _, metrics := do(t, s, "GET", "/metrics", ""); !strings.Contains(metrics, "validator_requests_in_flight 0") {
		t.Errorf("/metrics still shows requests in flight:\n%s", metrics)
	}
	res, err = post()
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusOK {
		t.Errorf("after the held requests = %d, want 200", res.StatusCode)
	}
}

func TestNewRefusesNoSlots(t *testing.T) {
	defer func() {
		if recover() == nil {
			t.Error("New with MaxInFlight 0 didn't panic")
		}
	}()
	New(Options{Validator: fakeValidator{}, Log: slog.New(slog.NewJSONHandler(io.Discard, nil))})
}
