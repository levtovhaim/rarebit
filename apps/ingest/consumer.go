package main

import (
	"context"
	"errors"
	"log/slog"
	"math"
	"math/rand/v2"
	"sync/atomic"
	"time"

	"github.com/redis/go-redis/v9"
)

const (
	// storeTimeout bounds one batch's rows stored, and its entries' ack has callTimeout more: both well under
	// CLAIM_IDLE's floor, so another pod never takes over the entries of a batch still in hand.
	storeTimeout = 10 * time.Second
	callTimeout  = 3 * time.Second // every other call to Redis or Postgres
	infoEvery    = 15 * time.Second
	claimRounds  = 10 // at most this many batches taken over per claim pass; the rest at the next
	backoffMin   = 200 * time.Millisecond
	backoffMax   = 5 * time.Second
)

// consumer moves answer events from the stream to Postgres (ADR 0178). At least once and idempotent: an entry
// is acked only after its row is committed, and a row is stored once whatever the deliveries (its primary key),
// so a crash, a redelivery or a takeover never counts an answer twice.
type consumer struct {
	cfg config
	s   stream
	db  sink
	m   *metrics
	log *slog.Logger
	now func() time.Time

	window       window      // the partitions' range, from the last maintain_partitions that worked
	started      atomic.Bool // start worked (the group, the table, the window): /readyz's "consumer" check
	nextMaintain time.Time
	nextClaim    time.Time
	nextInfo     time.Time

	// afterStore runs after a batch's rows are committed and before its entries are acked. Tests only: it
	// stands in for a process killed at that moment.
	afterStore func()
}

func newConsumer(cfg config, s stream, db sink, m *metrics, log *slog.Logger) *consumer {
	return &consumer{cfg: cfg, s: s, db: db, m: m, log: log, now: time.Now}
}

// run consumes until ctx ends, then drains: the batch in hand is stored and acked (its own deadline, not ctx's),
// and the consumer leaves the group if nothing of its own is pending. It returns only then.
func (c *consumer) run(ctx context.Context) {
	b := backoff{}
	// First the group, a table that takes its rows and the partitions' window: nothing can be stored without them.
	for !c.start() {
		sleep(ctx, b.next())
		if ctx.Err() != nil {
			return // never read: nothing in hand, nothing pending
		}
	}
	c.started.Store(true)
	b = backoff{}
	own := true // this consumer's unacked entries first: a container restarted under the same name has some
	for ctx.Err() == nil {
		now := c.now()
		if !now.Before(c.nextMaintain) {
			c.maintain()
		}
		if !now.Before(c.nextInfo) {
			c.refreshInfo()
		}
		if !now.Before(c.nextClaim) {
			c.nextClaim = now.Add(c.cfg.ClaimIdle / 2)
			own = true // and look at its own again: a reply lost on the way leaves entries pending to it
			if !c.claimIdle(ctx) {
				sleep(ctx, b.next())
				continue
			}
		}
		if ctx.Err() != nil {
			break // a drain began while keeping the partitions or reading the lag: no new read
		}
		msgs, err := c.read(own)
		if err != nil {
			c.m.errors.WithLabelValues(opRead).Inc()
			c.log.Warn("reading the answer stream failed", "err", err)
			if noGroup(err) {
				c.ensureGroup()
			}
			own = true
			sleep(ctx, b.next())
			continue
		}
		if own {
			if len(msgs) == 0 {
				own = false
				continue
			}
			c.m.redelivered.Add(float64(len(msgs)))
		}
		if len(msgs) > 0 && !c.process(msgs) {
			own = true // the batch is still pending to this consumer: read it again
			sleep(ctx, b.next())
			continue
		}
		b = backoff{}
	}
	c.leave()
}

// start makes sure the group exists, that Postgres takes this version's rows, and that the partitions' window is
// known. Until migrate has made the table, or a column this version writes, it reads nothing: what it read would
// only wait, pending to it, while the pods before it in the rollout could store it.
func (c *consumer) start() bool {
	if !c.ensureGroup() || !c.storable() {
		return false
	}
	c.maintain()
	return !c.window.To.IsZero()
}

func (c *consumer) storable() bool {
	ctx, cancel := context.WithTimeout(context.Background(), callTimeout)
	defer cancel()
	if err := c.db.ready(ctx); err != nil {
		c.m.errors.WithLabelValues(opStore).Inc()
		c.log.Warn("Postgres can't take answers yet: not reading the stream", "err", err)
		return false
	}
	return true
}

func (c *consumer) ensureGroup() bool {
	ctx, cancel := context.WithTimeout(context.Background(), callTimeout)
	defer cancel()
	if err := c.s.createGroup(ctx); err != nil {
		c.m.errors.WithLabelValues(opGroup).Inc()
		c.log.Warn("making the consumer group failed", "err", err)
		return false
	}
	return true
}

// maintain keeps the partitions and learns their window; on failure it keeps the last window and tries again
// in a minute.
func (c *consumer) maintain() {
	ctx, cancel := context.WithTimeout(context.Background(), storeTimeout)
	defer cancel()
	w, err := c.db.maintain(ctx)
	if err != nil {
		c.m.errors.WithLabelValues(opMaintain).Inc()
		c.log.Warn("keeping the answers' partitions failed", "err", err)
		c.nextMaintain = c.now().Add(time.Minute)
		return
	}
	c.window = w
	c.m.windowTo.Set(float64(w.To.Unix()))
	c.nextMaintain = c.now().Add(c.cfg.MaintainEvery)
}

func (c *consumer) refreshInfo() {
	c.nextInfo = c.now().Add(infoEvery)
	ctx, cancel := context.WithTimeout(context.Background(), callTimeout)
	defer cancel()
	lag, pending, err := c.s.info(ctx)
	if err != nil {
		c.m.errors.WithLabelValues(opInfo).Inc()
		c.log.Debug("reading the group's lag failed", "err", err)
		// Unknown rather than the last value read: a lag nobody can read isn't a lag that stopped growing.
		c.m.lag.Set(math.NaN())
		c.m.pending.Set(math.NaN())
		return
	}
	c.m.lag.Set(float64(lag))
	c.m.pending.Set(float64(pending))
}

// read waits for entries with a deadline of its own: a drain that starts during the wait doesn't cut it off,
// so entries Redis has just delivered to this consumer are stored and acked, not left pending.
func (c *consumer) read(own bool) ([]redis.XMessage, error) {
	ctx, cancel := context.WithTimeout(context.Background(), c.cfg.ReadBlock+callTimeout)
	defer cancel()
	return c.s.read(ctx, own, c.cfg.BatchSize, c.cfg.ReadBlock)
}

// claimIdle takes over the entries of consumers that stopped (a pod killed or gone) and stores them, a batch
// at a time until none is left or ctx ends (a drain: what's left waits for another pod). It returns false
// when a call failed; the entries it took are then pending to this consumer.
func (c *consumer) claimIdle(ctx context.Context) bool {
	start := "0-0"
	for range claimRounds {
		if ctx.Err() != nil {
			return true
		}
		ctx, cancel := context.WithTimeout(context.Background(), callTimeout)
		msgs, next, gone, err := c.s.claim(ctx, c.cfg.ClaimIdle, start, c.cfg.BatchSize)
		cancel()
		if gone > 0 { // trimmed from the stream before the consumer that read them acked: Redis dropped them
			c.m.entries.WithLabelValues(resultGone).Add(float64(gone))
			c.log.Warn("entries another consumer left unacked were trimmed from the stream before they were stored",
				"entries", gone)
		}
		if err != nil {
			if noGroup(err) {
				c.ensureGroup()
				return true
			}
			c.m.errors.WithLabelValues(opClaim).Inc()
			c.log.Warn("taking over idle entries failed", "err", err)
			return false
		}
		if len(msgs) > 0 {
			c.m.redelivered.Add(float64(len(msgs)))
			c.log.Info("took over entries another consumer left unacked", "entries", len(msgs))
			if !c.process(msgs) {
				return false
			}
		}
		if next == "0-0" || next == "" {
			return true
		}
		start = next
	}
	return true
}

// process stores a batch's rows in one transaction, then acks every entry of the batch. Entries it can't
// store, ever (malformed, too old, refused by Postgres, trimmed), are acked and counted, never retried. It
// returns false, acking nothing, when a call failed: the whole batch is read again.
func (c *consumer) process(msgs []redis.XMessage) bool {
	start := time.Now()
	ctx, cancel := context.WithTimeout(context.Background(), storeTimeout)
	defer cancel()
	ids := make([]string, 0, len(msgs))
	rows := make([]row, 0, len(msgs))
	skipped := map[string]int{}
	for _, msg := range msgs {
		ids = append(ids, msg.ID)
		if len(msg.Values) == 0 {
			skipped[resultGone]++ // trimmed from the stream while it was pending
			continue
		}
		r, err := parseEntry(msg.Values, c.window)
		switch {
		case errors.Is(err, errOutOfWindow):
			skipped[resultOutOfWindow]++
			c.log.Warn("an answer event outside the partitions' window", "stream_id", msg.ID)
		case err != nil:
			skipped[resultMalformed]++
			c.log.Warn("a malformed answer event", "stream_id", msg.ID, "err", err)
		default:
			rows = append(rows, r)
		}
	}
	if len(rows) > 0 {
		stored, rejected, err := c.db.insert(ctx, rows)
		if err != nil {
			c.m.errors.WithLabelValues(opStore).Inc()
			c.log.Warn("storing answers failed", "rows", len(rows), "err", err)
			return false
		}
		c.m.entries.WithLabelValues(resultStored).Add(float64(stored))
		c.m.entries.WithLabelValues(resultDuplicate).Add(float64(len(rows) - stored - rejected))
		c.m.entries.WithLabelValues(resultRejected).Add(float64(rejected))
	}
	if c.afterStore != nil {
		c.afterStore()
	}
	// The ack has a budget of its own: an insert that took most of storeTimeout still leaves it time.
	ackCtx, ackCancel := context.WithTimeout(context.Background(), callTimeout)
	defer ackCancel()
	if err := c.s.ack(ackCtx, ids); err != nil {
		// The rows are committed: read again, the entries are duplicates, and acked then.
		c.m.errors.WithLabelValues(opAck).Inc()
		c.log.Warn("acking stored answers failed", "entries", len(ids), "err", err)
		return false
	}
	for result, n := range skipped {
		c.m.entries.WithLabelValues(result).Add(float64(n))
	}
	c.m.batch.Observe(time.Since(start).Seconds())
	return true
}

// leave ends the consumer's part in the group once it reads no more: with nothing pending, it deletes itself,
// so the group's consumer list doesn't grow with every pod; otherwise another pod takes the entries over after
// CLAIM_IDLE.
func (c *consumer) leave() {
	ctx, cancel := context.WithTimeout(context.Background(), callTimeout)
	defer cancel()
	left, err := c.s.leave(ctx)
	switch {
	case err != nil:
		c.log.Warn("leaving the consumer group failed; another pod takes over what's pending after CLAIM_IDLE", "err", err)
	case left:
		c.log.Info("left the consumer group, nothing pending")
	default:
		c.log.Info("stopped with entries pending; another pod takes them over after CLAIM_IDLE",
			"claim_idle", c.cfg.ClaimIdle.String())
	}
}

// backoff doubles its step from backoffMin to backoffMax; each wait is drawn from the step's upper half, so pods
// that failed together (Postgres down) don't come back together.
type backoff struct{ d time.Duration }

func (b *backoff) next() time.Duration {
	if b.d == 0 {
		b.d = backoffMin
	} else {
		b.d = min(2*b.d, backoffMax)
	}
	return b.d/2 + rand.N(b.d/2+1)
}

// ready is /readyz's "consumer" check: false until the group exists and the partitions' window is known, so a
// pod that can't start consuming (its partitions never kept, say) stays out of a rollout.
func (c *consumer) ready(context.Context) error {
	if !c.started.Load() {
		return errors.New("the consumer hasn't started: making the group, checking its table or keeping the partitions failed")
	}
	return nil
}

// sleep waits for d, or less when ctx ends.
func sleep(ctx context.Context, d time.Duration) {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
	case <-t.C:
	}
}
