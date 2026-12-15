package main

import (
	"math"

	"github.com/prometheus/client_golang/prometheus"
)

// What happened to each stream entry, as ingest_entries_total's result label.
const (
	resultStored      = "stored"        // a new row
	resultDuplicate   = "duplicate"     // its row was already there: an entry read again
	resultMalformed   = "malformed"     // a field missing or wrong: acked, never stored
	resultOutOfWindow = "out_of_window" // older than last month, or past the partitions made ahead: acked, never stored
	resultRejected    = "rejected"      // Postgres refused the row itself (a check, a type): acked, never stored
	resultGone        = "gone"          // trimmed from the stream before it was stored: acked
)

// The operations ingest_errors_total counts by its op label.
const (
	opRead     = "read"
	opClaim    = "claim"
	opStore    = "store"
	opAck      = "ack"
	opGroup    = "group"
	opMaintain = "maintain"
	opInfo     = "info"
)

type metrics struct {
	entries     *prometheus.CounterVec
	redelivered prometheus.Counter
	errors      *prometheus.CounterVec
	batch       prometheus.Histogram
	lag         prometheus.Gauge
	pending     prometheus.Gauge
	windowTo    prometheus.Gauge
}

func newMetrics(reg prometheus.Registerer) *metrics {
	m := &metrics{
		entries: prometheus.NewCounterVec(prometheus.CounterOpts{
			Name: "ingest_entries_total", Help: "Answer stream entries processed and acked, by what happened to each.",
		}, []string{"result"}),
		redelivered: prometheus.NewCounter(prometheus.CounterOpts{
			Name: "ingest_entries_redelivered_total",
			Help: "Entries read again: this pod's own unacked entries after a failure or a restart, or another consumer's, taken over after CLAIM_IDLE.",
		}),
		errors: prometheus.NewCounterVec(prometheus.CounterOpts{
			Name: "ingest_errors_total", Help: "Failed calls to Redis or Postgres, by operation. Each is retried.",
		}, []string{"op"}),
		batch: prometheus.NewHistogram(prometheus.HistogramOpts{
			Name: "ingest_batch_duration_seconds", Help: "Time to store and ack one batch of entries.",
			Buckets: []float64{.001, .0025, .005, .01, .025, .05, .1, .25, .5, 1, 2.5, 5, 10},
		}),
		lag: prometheus.NewGauge(prometheus.GaugeOpts{
			Name: "ingest_stream_lag_entries",
			Help: "Entries in the stream the group hasn't read yet, as Redis reports it; -1 when Redis can't tell (it trimmed entries the group never read).",
		}),
		pending: prometheus.NewGauge(prometheus.GaugeOpts{
			Name: "ingest_stream_pending_entries", Help: "Entries the group has read and not acked yet, every consumer's.",
		}),
		windowTo: prometheus.NewGauge(prometheus.GaugeOpts{
			Name: "ingest_partitions_until_seconds",
			Help: "The end of the answers' partitions (Unix time) as of the last ingest.maintain_partitions: rows are stored up to it.",
		}),
	}
	reg.MustRegister(m.entries, m.redelivered, m.errors, m.batch, m.lag, m.pending, m.windowTo)
	// Unknown until the first read of the group, rather than a lag of 0.
	m.lag.Set(math.NaN())
	m.pending.Set(math.NaN())
	// Every series from the start, at 0, so a rate() over them works before the first event.
	for _, r := range []string{resultStored, resultDuplicate, resultMalformed, resultOutOfWindow, resultRejected, resultGone} {
		m.entries.WithLabelValues(r)
	}
	for _, op := range []string{opRead, opClaim, opStore, opAck, opGroup, opMaintain, opInfo} {
		m.errors.WithLabelValues(op)
	}
	return m
}
