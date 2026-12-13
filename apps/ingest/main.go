// Command ingest: reads the game's scored answers from the Redis stream and stores them in Postgres, with no
// room, player or address, for the rarity job (ADR 0168).
//
//	ingest           consume the stream and serve the runtime endpoints on ADDR (the Deployment runs this)
//	ingest version   print the version and exit
//
// Made by plat new-service (ADR 0102) with the runtime contract (CLAUDE.md rule 7) in place: /healthz,
// /readyz (503 while draining, or while Redis or Postgres can't be used), /metrics, /version, JSON logs on
// stdout, settings checked at start, and a drain on SIGTERM that stores and acks the batch in hand.
package main

import (
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/collectors"
	"github.com/prometheus/client_golang/prometheus/promhttp"
	"github.com/redis/go-redis/v9"
)

// version is the git SHA, set at build time: -ldflags "-X main.version=<sha7>".
var version string

const (
	name         = "ingest"
	readyTimeout = 800 * time.Millisecond // under the probe's 2 s
)

func buildVersion() string {
	if version == "" {
		return "unknown"
	}
	return version
}

// check is one dependency readiness asks about.
type check struct {
	name string
	fn   func(context.Context) error
}

type server struct {
	log      *slog.Logger
	draining atomic.Bool
	checks   []check
	handler  http.Handler

	mu        sync.Mutex
	lastReady string // the last readiness answer logged, so only a change is logged
}

func newServer(log *slog.Logger, reg *prometheus.Registry, checks []check) *server {
	s := &server{log: log, checks: checks}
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
	route("GET /healthz", "/healthz", s.healthz)
	route("GET /readyz", "/readyz", s.readyz)
	route("GET /version", "/version", s.version)
	mux.Handle("GET /metrics", promhttp.HandlerFor(reg, promhttp.HandlerOpts{Registry: reg}))
	s.handler = mux
	return s
}

// run serves on ln until ctx ends, then drains: /readyz fails and keep-alive connections close after their
// next response while it still serves for DrainDelay; then it stops accepting connections and gives the
// requests in flight up to ShutdownTimeout. onDrain runs as the drain starts. It returns nil after a clean drain.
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
	return nil
}

// healthz is liveness: the process answers. It never checks a dependency, so an outage elsewhere doesn't
// restart every pod.
func (s *server) healthz(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

// readyz is readiness: 503 while draining, or while a dependency can't be used. The checks run at once,
// within readyTimeout; the answer names the failed ones, never their errors (logged once, on a change).
func (s *server) readyz(w http.ResponseWriter, r *http.Request) {
	if s.draining.Load() {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"status": "draining"})
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), readyTimeout)
	defer cancel()
	errs := make([]error, len(s.checks))
	var wg sync.WaitGroup
	for i, c := range s.checks {
		wg.Go(func() { errs[i] = c.fn(ctx) })
	}
	wg.Wait()
	var failed []string
	var reasons []any
	for i, err := range errs {
		if err != nil {
			failed = append(failed, s.checks[i].name)
			reasons = append(reasons, s.checks[i].name, err.Error())
		}
	}
	state := fmt.Sprint(failed)
	s.mu.Lock()
	changed := state != s.lastReady
	s.lastReady = state
	s.mu.Unlock()
	if len(failed) > 0 {
		if changed {
			s.log.Warn("not ready", reasons...)
		}
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"status": "not ready", "failed": failed})
		return
	}
	if changed {
		s.log.Info("ready")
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
	redis.SetLogger(redisLog{log})
	if err := serve(cfg, log); err != nil {
		log.Error("serve failed", "err", err)
		os.Exit(1)
	}
	log.Info("stopped")
}

// serve runs the consumer and the HTTP server until SIGTERM (or Ctrl-C), then drains both at once: the consumer
// stores and acks its batch, the server answers 503 to readiness for DrainDelay. It returns once both are done.
func serve(cfg config, log *slog.Logger) error {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()
	rs, err := openRedis(cfg.RedisURL, cfg)
	if err != nil {
		return err
	}
	defer func() { _ = rs.close() }()
	db, err := openPostgres(cfg.DatabaseURL, log)
	if err != nil {
		return err
	}
	defer db.close()

	reg := prometheus.NewRegistry()
	m := newMetrics(reg)
	c := newConsumer(cfg, rs, db, m, log)
	srv := newServer(log, reg, []check{{"redis", rs.ready}, {"postgres", db.ready}, {"consumer", c.ready}})
	ln, err := net.Listen("tcp", cfg.Addr)
	if err != nil {
		return fmt.Errorf("listen: %w", err)
	}
	log.Info("consuming", "stream", cfg.Stream, "group", cfg.Group, "consumer", cfg.Consumer)
	consumed := make(chan struct{})
	go func() {
		defer close(consumed)
		c.run(ctx)
	}()
	// stop, as the drain starts: a second SIGTERM or Ctrl-C then ends the process at once.
	var drainStart time.Time
	err = srv.run(ctx, ln, cfg, func() { drainStart = time.Now(); stop() })
	stop() // the server failed: the consumer stops too
	if drainStart.IsZero() {
		drainStart = time.Now()
	}
	// The consumer's longest drain: a read in flight, its batch stored, then acked, then leaving the group (21 s
	// with the defaults). Inside DRAIN_DELAY + SHUTDOWN_TIMEOUT, which the pod's grace period covers.
	limit := drainStart.Add(cfg.ReadBlock + callTimeout + storeTimeout + callTimeout + callTimeout)
	select {
	case <-consumed:
	case <-time.After(time.Until(limit)):
		log.Warn("the consumer didn't finish its batch in time; another pod takes it over after CLAIM_IDLE")
	}
	return err
}
