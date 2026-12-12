package main

import (
	"context"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestLoadConfig(t *testing.T) {
	tests := []struct {
		name    string
		env     map[string]string
		want    config
		wantErr string // a part of the error; "" for none
	}{
		{name: "defaults", env: nil,
			want: config{Addr: ":8080", LogLevel: slog.LevelInfo, DrainDelay: 5 * time.Second, ShutdownTimeout: 20 * time.Second}},
		{name: "every setting", env: map[string]string{"ADDR": "127.0.0.1:9000", "LOG_LEVEL": "debug", "DRAIN_DELAY": "0s", "SHUTDOWN_TIMEOUT": "1m"},
			want: config{Addr: "127.0.0.1:9000", LogLevel: slog.LevelDebug, DrainDelay: 0, ShutdownTimeout: time.Minute}},
		{name: "an address without a port", env: map[string]string{"ADDR": "localhost"}, wantErr: "ADDR"},
		{name: "port 0", env: map[string]string{"ADDR": ":0"}, wantErr: "ADDR"},
		{name: "an unknown log level", env: map[string]string{"LOG_LEVEL": "loud"}, wantErr: "LOG_LEVEL"},
		{name: "a drain delay that isn't a duration", env: map[string]string{"DRAIN_DELAY": "5"}, wantErr: "DRAIN_DELAY"},
		{name: "a drain delay over a minute", env: map[string]string{"DRAIN_DELAY": "2m"}, wantErr: "DRAIN_DELAY"},
		{name: "a shutdown timeout under a second", env: map[string]string{"SHUTDOWN_TIMEOUT": "10ms"}, wantErr: "SHUTDOWN_TIMEOUT"},
		{name: "every problem at once", env: map[string]string{"ADDR": "x", "LOG_LEVEL": "x"}, wantErr: "LOG_LEVEL"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := loadConfig(func(k string) string { return tt.env[k] })
			if tt.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
					t.Fatalf("error = %v, want one about %s", err, tt.wantErr)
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
	s := newServer(slog.New(slog.NewJSONHandler(io.Discard, nil)))
	tests := []struct {
		path     string
		wantCode int
		wantBody string
	}{
		{"/v1/ping", http.StatusOK, `"status":"pong"`},
		{"/healthz", http.StatusOK, `"status":"ok"`},
		{"/readyz", http.StatusOK, `"status":"ready"`},
		{"/version", http.StatusOK, `"version":"unknown"`},
		{"/nope", http.StatusNotFound, ""},
		// After the requests above, so their counters exist
		{"/metrics", http.StatusOK, `ingest_http_requests_total{code="200",method="get",route="/v1/ping"} 1`},
		{"/metrics", http.StatusOK, `ingest_build_info{version="unknown"} 1`},
	}
	for _, tt := range tests {
		code, body := get(t, s.handler, tt.path)
		if code != tt.wantCode || !strings.Contains(body, tt.wantBody) {
			t.Errorf("GET %s = %d %q, want %d with %q", tt.path, code, body, tt.wantCode, tt.wantBody)
		}
	}
}

// The drain: once the context ends, /readyz fails and the server still answers for the drain delay; then
// run returns nil, and nothing listens any more.
func TestRunDrains(t *testing.T) {
	s := newServer(slog.New(slog.NewJSONHandler(io.Discard, nil)))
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
	if got := status("/v1/ping"); got != http.StatusOK {
		t.Errorf("draining: /v1/ping = %d, want 200 (it still serves)", got)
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
