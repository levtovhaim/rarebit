// Command ingest: Reads the game's scored answers from the Redis stream and stores them in Postgres, anonymous, for the rarity job.
//
//	ingest           serve HTTP on ADDR (the Deployment runs this)
//	ingest version   print the version and exit
//
// Made by plat new-service (ADR 0102) with the runtime contract (CLAUDE.md rule 7) in place: /healthz,
// /readyz (503 while draining), /metrics, /version, JSON logs on stdout, settings checked at start, and a
// drain on SIGTERM. GET /v1/ping is the example route: replace it with the service's own.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/collectors"
	"github.com/prometheus/client_golang/prometheus/promhttp"
)

// version is the git SHA, set at build time: -ldflags "-X main.version=<sha7>".
var version string

const name = "ingest"

func buildVersion() string {
	if version == "" {
		return "unknown"
	}
	return version
}

// config holds every setting, read from the environment once at start (README.md → Settings).
type config struct {
	Addr            string
	LogLevel        slog.Level
	DrainDelay      time.Duration // /readyz fails and keep-alives are off; requests are still served
	ShutdownTimeout time.Duration // then the requests in flight get this long
}

// loadConfig reads the settings and checks every one, so a bad value stops the process at start, with
// each problem named, instead of failing later.
func loadConfig(getenv func(string) string) (config, error) {
	cfg := config{Addr: ":8080", LogLevel: slog.LevelInfo, DrainDelay: 5 * time.Second, ShutdownTimeout: 20 * time.Second}
	var errs []error
	if v := getenv("ADDR"); v != "" {
		_, port, err := net.SplitHostPort(v)
		if n, perr := strconv.Atoi(port); err != nil || perr != nil || n < 1 || n > 65535 {
			errs = append(errs, fmt.Errorf("ADDR must be host:port or :port, got %q", v))
		}
		cfg.Addr = v
	}
	if v := getenv("LOG_LEVEL"); v != "" {
		if err := cfg.LogLevel.UnmarshalText([]byte(v)); err != nil {
			errs = append(errs, fmt.Errorf("LOG_LEVEL must be debug, info, warn or error, got %q", v))
		}
	}
	duration := func(key string, dst *time.Duration, lo, hi time.Duration) {
		v := getenv(key)
		if v == "" {
			return
		}
		d, err := time.ParseDuration(v)
		if err != nil || d < lo || d > hi {
			errs = append(errs, fmt.Errorf("%s must be a duration from %s to %s, got %q", key, lo, hi, v))
			return
		}
		*dst = d
	}
	duration("DRAIN_DELAY", &cfg.DrainDelay, 0, time.Minute)
	duration("SHUTDOWN_TIMEOUT", &cfg.ShutdownTimeout, time.Second, 5*time.Minute)
	return cfg, errors.Join(errs...)
}

type server struct {
	log      *slog.Logger
	draining atomic.Bool
	handler  http.Handler
}

func newServer(log *slog.Logger) *server {
	s := &server{log: log}
	reg := prometheus.NewRegistry()
	reg.MustRegister(collectors.NewGoCollector(), collectors.NewProcessCollector(collectors.ProcessCollectorOpts{}))
	requests := prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "ingest_http_requests_total", Help: "HTTP requests by route, method and status code.",
	}, []string{"route", "method", "code"})
	duration := prometheus.NewHistogramVec(prometheus.HistogramOpts{
		Name: "ingest_http_request_duration_seconds", Help: "HTTP request latency by route and status code.",
		Buckets: []float64{.001, .0025, .005, .01, .025, .05, .1, .25, .5, 1, 2.5},
	}, []string{"route", "code"})
	draining := prometheus.NewGaugeFunc(prometheus.GaugeOpts{
		Name: "ingest_draining", Help: "1 while the process is shutting down and /readyz fails.",
	}, func() float64 {
		if s.draining.Load() {
			return 1
		}
		return 0
	})
	info := prometheus.NewGauge(prometheus.GaugeOpts{
		Name: "ingest_build_info", Help: "Always 1; the version label is the git SHA it was built from.",
		ConstLabels: prometheus.Labels{"version": buildVersion()},
	})
	info.Set(1)
	reg.MustRegister(requests, duration, draining, info)

	mux := http.NewServeMux()
	route := func(pattern, label string, h http.HandlerFunc) {
		labels := prometheus.Labels{"route": label}
		mux.Handle(pattern, promhttp.InstrumentHandlerDuration(duration.MustCurryWith(labels),
			promhttp.InstrumentHandlerCounter(requests.MustCurryWith(labels), h)))
	}
	route("GET /v1/ping", "/v1/ping", s.ping)
	route("GET /healthz", "/healthz", s.healthz)
	route("GET /readyz", "/readyz", s.readyz)
	route("GET /version", "/version", s.version)
	mux.Handle("GET /metrics", promhttp.HandlerFor(reg, promhttp.HandlerOpts{Registry: reg}))
	s.handler = mux
	return s
}

// run serves on ln until ctx ends, then drains: /readyz fails and keep-alive connections close after their
// next response, so the Service moves clients to other pods while this one still serves for DrainDelay;
// then it stops accepting connections and gives the requests in flight up to ShutdownTimeout. onDrain runs
// as the drain starts. It returns nil after a clean drain.
func (s *server) run(ctx context.Context, ln net.Listener, cfg config, onDrain func()) error {
	srv := &http.Server{
		Handler:           s.handler,
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       10 * time.Second,
		WriteTimeout:      10 * time.Second,
		IdleTimeout:       60 * time.Second,
		ErrorLog:          slog.NewLogLogger(s.log.Handler(), slog.LevelWarn),
	}
	failed := make(chan error, 1)
	go func() { failed <- srv.Serve(ln) }()
	s.log.Info("listening", "addr", ln.Addr().String())

	select {
	case err := <-failed:
		return err
	case <-ctx.Done():
	}
	s.draining.Store(true)
	srv.SetKeepAlivesEnabled(false)
	if onDrain != nil {
		onDrain()
	}
	s.log.Info("draining", "drain_delay", cfg.DrainDelay.String(), "shutdown_timeout", cfg.ShutdownTimeout.String())
	select {
	case err := <-failed:
		return err
	case <-time.After(cfg.DrainDelay):
	}
	shutdownCtx, cancel := context.WithTimeout(context.Background(), cfg.ShutdownTimeout)
	defer cancel()
	if err := srv.Shutdown(shutdownCtx); err != nil {
		return fmt.Errorf("shutdown: %w", err)
	}
	s.log.Info("stopped")
	return nil
}

func (s *server) ping(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]string{"service": name, "status": "pong"})
}

// healthz is liveness: the process answers. It never checks a dependency, so an outage elsewhere doesn't
// restart every pod.
func (s *server) healthz(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

// readyz is readiness: 503 while draining. Add a check of each dependency the service needs to serve.
func (s *server) readyz(w http.ResponseWriter, _ *http.Request) {
	if s.draining.Load() {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"status": "draining"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ready"})
}

func (s *server) version(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]string{"service": name, "version": buildVersion()})
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func main() {
	switch {
	case len(os.Args) == 2 && os.Args[1] == "version":
		fmt.Println(buildVersion())
		return
	case len(os.Args) != 1:
		fmt.Fprintln(os.Stderr, "usage: "+name+" [version]")
		os.Exit(2)
	}
	cfg, err := loadConfig(os.Getenv)
	log := slog.New(slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{Level: cfg.LogLevel})).
		With("service", name, "version", buildVersion())
	if err != nil {
		log.Error("invalid configuration", "err", err)
		os.Exit(1)
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()
	ln, err := net.Listen("tcp", cfg.Addr)
	if err != nil {
		log.Error("listen failed", "err", err)
		os.Exit(1)
	}
	// stop, as the drain starts: a second SIGTERM or Ctrl-C then ends the process at once.
	if err := newServer(log).run(ctx, ln, cfg, stop); err != nil {
		log.Error("serve failed", "err", err)
		os.Exit(1)
	}
}
