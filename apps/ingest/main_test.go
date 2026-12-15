package main

import (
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

	"github.com/prometheus/client_golang/prometheus"
)

const (
	testRedisURL = "redis://:secret-redis@127.0.0.1:6379/0"
	testDBURL    = "postgres://ingest:secret-pg@127.0.0.1:5432/app"
)

func discard() *slog.Logger { return slog.New(slog.NewJSONHandler(io.Discard, nil)) }

func TestLoadConfig(t *testing.T) {
	base := map[string]string{"REDIS_URL": testRedisURL, "DATABASE_URL": testDBURL, "HOSTNAME": "ingest-5d9f-x2"}
	defaults := config{
		Addr: ":8080", LogLevel: slog.LevelInfo, DrainDelay: 5 * time.Second, ShutdownTimeout: 20 * time.Second,
		RedisURL: testRedisURL, DatabaseURL: testDBURL, Stream: "rb:answers", Group: "ingest", Consumer: "ingest-5d9f-x2",
		BatchSize: 100, ReadBlock: 2 * time.Second, ClaimIdle: time.Minute, MaintainEvery: time.Hour,
	}
	every := defaults
	every.Addr, every.LogLevel, every.DrainDelay, every.ShutdownTimeout = "127.0.0.1:9000", slog.LevelDebug, 0, time.Minute
	every.Stream, every.Group, every.Consumer = "test:answers", "ingest-test", "pod-a"
	every.BatchSize, every.ReadBlock, every.ClaimIdle, every.MaintainEvery = 10, 500*time.Millisecond, 30*time.Second, time.Minute
	tests := []struct {
		name    string
		env     map[string]string
		want    config
		wantErr string // a part of the error; "" for none
	}{
		{name: "defaults", want: defaults},
		{name: "every setting", env: map[string]string{
			"ADDR": "127.0.0.1:9000", "LOG_LEVEL": "debug", "DRAIN_DELAY": "0s", "SHUTDOWN_TIMEOUT": "1m",
			"ANSWER_STREAM": "test:answers", "CONSUMER_GROUP": "ingest-test", "CONSUMER_NAME": "pod-a",
			"BATCH_SIZE": "10", "READ_BLOCK": "500ms", "CLAIM_IDLE": "30s", "MAINTAIN_EVERY": "1m"}, want: every},
		{name: "an address without a port", env: map[string]string{"ADDR": "localhost"}, wantErr: "ADDR"},
		{name: "port 0", env: map[string]string{"ADDR": ":0"}, wantErr: "ADDR"},
		{name: "an unknown log level", env: map[string]string{"LOG_LEVEL": "loud"}, wantErr: "LOG_LEVEL"},
		{name: "a drain delay that isn't a duration", env: map[string]string{"DRAIN_DELAY": "5"}, wantErr: "DRAIN_DELAY"},
		{name: "a shutdown timeout under a second", env: map[string]string{"SHUTDOWN_TIMEOUT": "10ms"}, wantErr: "SHUTDOWN_TIMEOUT"},
		{name: "no Redis", env: map[string]string{"REDIS_URL": ""}, wantErr: "REDIS_URL is required"},
		{name: "no Postgres", env: map[string]string{"DATABASE_URL": ""}, wantErr: "DATABASE_URL is required"},
		{name: "a Redis URL that isn't one", env: map[string]string{"REDIS_URL": "http://:pw@host"}, wantErr: "REDIS_URL isn't"},
		{name: "a Postgres URL that isn't one", env: map[string]string{"DATABASE_URL": "postgres://u:pw@host:port/db"}, wantErr: "DATABASE_URL isn't"},
		{name: "a stream name with a space", env: map[string]string{"ANSWER_STREAM": "rb answers"}, wantErr: "ANSWER_STREAM"},
		{name: "a group in capitals", env: map[string]string{"CONSUMER_GROUP": "Ingest"}, wantErr: "CONSUMER_GROUP"},
		{name: "no consumer name", env: map[string]string{"HOSTNAME": ""}, wantErr: "CONSUMER_NAME"},
		{name: "a batch of 0", env: map[string]string{"BATCH_SIZE": "0"}, wantErr: "BATCH_SIZE"},
		{name: "a batch of 5000", env: map[string]string{"BATCH_SIZE": "5000"}, wantErr: "BATCH_SIZE"},
		{name: "a read block of a minute", env: map[string]string{"READ_BLOCK": "1m"}, wantErr: "READ_BLOCK"},
		// Under storeTimeout's reach: a live pod's batch could be taken over while still in hand
		{name: "a claim idle of 10 s", env: map[string]string{"CLAIM_IDLE": "10s"}, wantErr: "CLAIM_IDLE"},
		{name: "every problem at once", env: map[string]string{"ADDR": "x", "BATCH_SIZE": "x"}, wantErr: "BATCH_SIZE"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			env := map[string]string{}
			for k, v := range base {
				env[k] = v
			}
			for k, v := range tt.env {
				env[k] = v
			}
			got, err := loadConfig(func(k string) string { return env[k] })
			if tt.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
					t.Fatalf("error = %v, want one about %s", err, tt.wantErr)
				}
				// A URL holds a password: no error may quote it.
				if strings.Contains(err.Error(), "pw") || strings.Contains(err.Error(), "secret") {
					t.Fatalf("the error quotes a URL: %v", err)
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if got != tt.want {
				t.Fatalf("config = %+v, want %+v", got, tt.want)
			}
		})
	}
}

func get(t *testing.T, h http.Handler, path string) (int, string) {
	t.Helper()
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, path, nil))
	return rec.Code, rec.Body.String()
}

func TestRoutes(t *testing.T) {
	var redisErr, pgErr error
	checks := []check{
		{"redis", func(context.Context) error { return redisErr }},
		{"postgres", func(context.Context) error { return pgErr }},
	}
	s := newServer(discard(), prometheus.NewRegistry(), checks)
	tests := []struct {
		path     string
		before   func()
		wantCode int
		wantBody string
	}{
		{"/healthz", nil, http.StatusOK, `"status":"ok"`},
		{"/readyz", nil, http.StatusOK, `"status":"ready"`},
		{"/readyz", func() { redisErr = errors.New("connection refused") }, http.StatusServiceUnavailable, `"failed":["redis"]`},
		{"/readyz", func() { pgErr = errors.New("no table") }, http.StatusServiceUnavailable, `"failed":["redis","postgres"]`},
		// The answer names the dependency, never its error
		{"/readyz", nil, http.StatusServiceUnavailable, `"status":"not ready"`},
		{"/healthz", nil, http.StatusOK, `"status":"ok"`}, // liveness never looks at a dependency
		{"/readyz", func() { redisErr, pgErr = nil, nil }, http.StatusOK, `"status":"ready"`},
		{"/version", nil, http.StatusOK, `"version":"unknown"`},
		{"/nope", nil, http.StatusNotFound, ""},
		// After the requests above, so their counters exist
		{"/metrics", nil, http.StatusOK, `ingest_http_requests_total{code="503",method="get",route="/readyz"} 3`},
		{"/metrics", nil, http.StatusOK, `ingest_build_info{version="unknown"} 1`},
	}
	for _, tt := range tests {
		if tt.before != nil {
			tt.before()
		}
		code, body := get(t, s.handler, tt.path)
		if code != tt.wantCode || !strings.Contains(body, tt.wantBody) {
			t.Errorf("GET %s = %d %q, want %d with %q", tt.path, code, body, tt.wantCode, tt.wantBody)
		}
		if strings.Contains(body, "connection refused") || strings.Contains(body, "no table") {
			t.Errorf("GET %s answered a dependency's error: %q", tt.path, body)
		}
	}
}

// A check that hangs doesn't hang readiness: it fails after readyTimeout.
func TestReadyzTimesOut(t *testing.T) {
	s := newServer(discard(), prometheus.NewRegistry(), []check{{"postgres", func(ctx context.Context) error {
		<-ctx.Done()
		return ctx.Err()
	}}})
	start := time.Now()
	code, body := get(t, s.handler, "/readyz")
	if code != http.StatusServiceUnavailable || !strings.Contains(body, `"failed":["postgres"]`) {
		t.Fatalf("GET /readyz = %d %q, want 503 naming postgres", code, body)
	}
	if took := time.Since(start); took > 2*readyTimeout {
		t.Fatalf("readiness took %s", took)
	}
}

// The drain: once the context ends, /readyz fails and the server still answers for the drain delay; then run
// returns nil, and nothing listens any more.
func TestRunDrains(t *testing.T) {
	s := newServer(discard(), prometheus.NewRegistry(), nil)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	url := "http://" + ln.Addr().String()
	ctx, cancel := context.WithCancel(context.Background())
	drained := make(chan struct{})
	done := make(chan error, 1)
	cfg := config{DrainDelay: 300 * time.Millisecond, ShutdownTimeout: time.Second}
	go func() { done <- s.run(ctx, ln, cfg, func() { close(drained) }) }()

	status := func(path string) int {
		resp, err := http.Get(url + path)
		if err != nil {
			return 0
		}
		_ = resp.Body.Close()
		return resp.StatusCode
	}
	if got := status("/readyz"); got != http.StatusOK {
		t.Fatalf("before the drain: /readyz = %d, want 200", got)
	}
	cancel()
	<-drained
	if got := status("/readyz"); got != http.StatusServiceUnavailable {
		t.Errorf("draining: /readyz = %d, want 503", got)
	}
	if got := status("/healthz"); got != http.StatusOK {
		t.Errorf("draining: /healthz = %d, want 200 (it still serves)", got)
	}
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("run = %v, want nil after a clean drain", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("run didn't return after the drain")
	}
	if got := status("/healthz"); got != 0 {
		t.Errorf("after the drain: /healthz = %d, want no answer", got)
	}
}

// The Redis client's own lines come out as JSON warnings on our logger, not as text on stderr.
func TestRedisLog(t *testing.T) {
	var b strings.Builder
	redisLog{slog.New(slog.NewJSONHandler(&b, nil))}.Printf(context.Background(),
		"redis: connection pool: failed to dial after %d attempts: %v", 1, errors.New("connection refused"))
	got := b.String()
	for _, want := range []string{`"level":"WARN"`, `"msg":"redis client"`,
		`"detail":"connection pool: failed to dial after 1 attempts: connection refused"`} {
		if !strings.Contains(got, want) {
			t.Errorf("log line %s lacks %s", got, want)
		}
	}
}
