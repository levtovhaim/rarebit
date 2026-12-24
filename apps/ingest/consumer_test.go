package main

import (
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"maps"
	"math"
	"slices"
	"sync"
	"testing"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/testutil"
	"github.com/redis/go-redis/v9"
)

// fakeStream is one consumer's view of a stream in memory.
type fakeStream struct {
	mu       sync.Mutex
	entries  []redis.XMessage
	next     int             // the next entry ">" delivers
	pending  map[string]bool // delivered to this consumer, not acked
	acked    []string
	readErrs []error // returned by the next reads, one each
	ackErrs  []error
	infoErrs []error
	claimErr error // returned by the next claim, with its gone count
	gone     int   // returned by the next claim: entries it found trimmed from the stream
	groups   int   // createGroup calls
	left     bool
}

func newFakeStream(msgs ...redis.XMessage) *fakeStream {
	return &fakeStream{entries: msgs, pending: map[string]bool{}}
}

func pop(errs *[]error) error {
	if len(*errs) == 0 {
		return nil
	}
	err := (*errs)[0]
	*errs = (*errs)[1:]
	return err
}

func (f *fakeStream) createGroup(context.Context) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.groups++
	return nil
}

func (f *fakeStream) read(_ context.Context, own bool, count int, block time.Duration) ([]redis.XMessage, error) {
	f.mu.Lock()
	if err := pop(&f.readErrs); err != nil {
		f.mu.Unlock()
		return nil, err
	}
	var out []redis.XMessage
	if own {
		for _, m := range f.entries {
			if f.pending[m.ID] && len(out) < count {
				out = append(out, m)
			}
		}
	} else {
		for f.next < len(f.entries) && len(out) < count {
			m := f.entries[f.next]
			f.next++
			f.pending[m.ID] = true
			out = append(out, m)
		}
	}
	f.mu.Unlock()
	if !own && len(out) == 0 {
		time.Sleep(min(block, 5*time.Millisecond))
	}
	return out, nil
}

func (f *fakeStream) claim(context.Context, time.Duration, string, int) ([]redis.XMessage, string, int, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	gone, err := f.gone, f.claimErr
	f.gone, f.claimErr = 0, nil
	return nil, "0-0", gone, err
}

func (f *fakeStream) ack(_ context.Context, ids []string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if err := pop(&f.ackErrs); err != nil {
		return err
	}
	for _, id := range ids {
		delete(f.pending, id)
		f.acked = append(f.acked, id)
	}
	return nil
}

func (f *fakeStream) info(context.Context) (int64, int64, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if err := pop(&f.infoErrs); err != nil {
		return 0, 0, err
	}
	return int64(len(f.entries) - f.next), int64(len(f.pending)), nil
}

func (f *fakeStream) leave(context.Context) (bool, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.left = len(f.pending) == 0
	return f.left, nil
}

func (f *fakeStream) ready(context.Context) error { return nil }

// fakeSink stores rows by their hash, as the table's primary key does.
type fakeSink struct {
	mu         sync.Mutex
	rows       map[string]row
	insertErrs []error
	readyErrs  []error
	inserts    int
}

func newFakeSink() *fakeSink { return &fakeSink{rows: map[string]row{}} }

func (f *fakeSink) maintain(context.Context) (window, error) { return december, nil }

func (f *fakeSink) insert(_ context.Context, rows []row) (int, int, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.inserts++
	if err := pop(&f.insertErrs); err != nil {
		return 0, 0, err
	}
	stored := 0
	for _, r := range rows {
		k := hex.EncodeToString(r.Hash)
		if _, ok := f.rows[k]; !ok {
			f.rows[k] = r
			stored++
		}
	}
	return stored, 0, nil
}

func (f *fakeSink) ready(context.Context) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	return pop(&f.readyErrs)
}

func (f *fakeSink) count() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.rows)
}

// entry is the game's sample event as stream entry id, with its own answer_id.
func entry(t *testing.T, id string) redis.XMessage {
	v := maps.Clone(sample(t))
	v["answer_id"] = "K7MPQ2:3:player-" + id
	return redis.XMessage{ID: id, Values: v}
}

func testConsumer(s stream, db sink) (*consumer, *metrics) {
	m := newMetrics(prometheus.NewRegistry())
	cfg := config{BatchSize: 2, ReadBlock: 10 * time.Millisecond, ClaimIdle: time.Minute, MaintainEvery: time.Hour}
	c := newConsumer(cfg, s, db, m, discard())
	c.window = december
	return c, m
}

func entries(m *metrics, result string) int {
	return int(testutil.ToFloat64(m.entries.WithLabelValues(result)))
}

func TestProcess(t *testing.T) {
	malformed := entry(t, "1-2")
	malformed.Values["letter"] = "x"
	old := entry(t, "1-3")
	old.Values["at"] = "2020-01-01T00:00:00Z"
	batch := []redis.XMessage{entry(t, "1-1"), malformed, old, {ID: "1-4"}} // the last one trimmed: no fields

	t.Run("stores, then acks every entry", func(t *testing.T) {
		s, db := newFakeStream(), newFakeSink()
		c, m := testConsumer(s, db)
		if !c.process(batch) {
			t.Fatal("process = false")
		}
		if db.count() != 1 || !slices.Equal(s.acked, []string{"1-1", "1-2", "1-3", "1-4"}) {
			t.Fatalf("rows %d, acked %v; want 1 row and every entry acked", db.count(), s.acked)
		}
		for result, want := range map[string]int{resultStored: 1, resultMalformed: 1, resultOutOfWindow: 1, resultGone: 1, resultDuplicate: 0} {
			if got := entries(m, result); got != want {
				t.Errorf("%s = %d, want %d", result, got, want)
			}
		}
		// The same batch again (a redelivery): no row twice
		if !c.process(batch) || db.count() != 1 || entries(m, resultDuplicate) != 1 {
			t.Fatalf("again: rows %d, duplicates %d; want 1 and 1", db.count(), entries(m, resultDuplicate))
		}
	})
	t.Run("a failed store acks nothing", func(t *testing.T) {
		s, db := newFakeStream(), newFakeSink()
		db.insertErrs = []error{errors.New("connection refused")}
		c, m := testConsumer(s, db)
		if c.process(batch) {
			t.Fatal("process = true after a failed store")
		}
		if len(s.acked) != 0 || entries(m, resultMalformed) != 0 {
			t.Fatalf("acked %v, malformed %d; want nothing acked or counted", s.acked, entries(m, resultMalformed))
		}
		if got := testutil.ToFloat64(m.errors.WithLabelValues(opStore)); got != 1 {
			t.Fatalf("store errors = %v, want 1", got)
		}
	})
	t.Run("a failed ack after the commit", func(t *testing.T) {
		s, db := newFakeStream(), newFakeSink()
		s.ackErrs = []error{errors.New("timeout")}
		c, m := testConsumer(s, db)
		if c.process(batch) {
			t.Fatal("process = true after a failed ack")
		}
		// The row is committed and counted; the skipped entries are counted once acked, at the next try
		if db.count() != 1 || entries(m, resultStored) != 1 || entries(m, resultMalformed) != 0 {
			t.Fatalf("rows %d, stored %d, malformed %d", db.count(), entries(m, resultStored), entries(m, resultMalformed))
		}
		if !c.process(batch) || entries(m, resultDuplicate) != 1 || entries(m, resultMalformed) != 1 {
			t.Fatalf("the retry: duplicates %d, malformed %d; want 1 and 1", entries(m, resultDuplicate), entries(m, resultMalformed))
		}
	})
	t.Run("a batch of nothing to store still acks", func(t *testing.T) {
		s, db := newFakeStream(), newFakeSink()
		c, _ := testConsumer(s, db)
		if !c.process([]redis.XMessage{malformed}) || db.inserts != 0 || len(s.acked) != 1 {
			t.Fatalf("inserts %d, acked %v; want no insert and the entry acked", db.inserts, s.acked)
		}
	})
}

// run until every entry is acked, then the drain: run returns, and the consumer leaves the group.
func runUntil(t *testing.T, c *consumer, s *fakeStream, want int) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { defer close(done); c.run(ctx) }()
	deadline := time.Now().Add(10 * time.Second)
	for {
		s.mu.Lock()
		n := len(s.acked)
		s.mu.Unlock()
		if n >= want {
			break
		}
		if time.Now().After(deadline) {
			cancel()
			t.Fatalf("%d of %d entries acked after 10 s", n, want)
		}
		time.Sleep(5 * time.Millisecond)
	}
	cancel()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("run didn't return after the drain")
	}
}

func TestRun(t *testing.T) {
	msgs := func(t *testing.T, n int) []redis.XMessage {
		var out []redis.XMessage
		for i := range n {
			out = append(out, entry(t, fmt.Sprintf("1-%d", i+1)))
		}
		return out
	}
	t.Run("consumes, then leaves on the drain", func(t *testing.T) {
		s, db := newFakeStream(msgs(t, 5)...), newFakeSink()
		c, m := testConsumer(s, db)
		runUntil(t, c, s, 5)
		if db.count() != 5 || entries(m, resultStored) != 5 || !s.left || s.groups != 1 {
			t.Fatalf("rows %d, stored %d, left %v, groups %d", db.count(), entries(m, resultStored), s.left, s.groups)
		}
	})
	t.Run("a failed store: the batch is read again and stored once", func(t *testing.T) {
		s, db := newFakeStream(msgs(t, 5)...), newFakeSink()
		db.insertErrs = []error{errors.New("connection reset"), errors.New("connection refused")}
		c, m := testConsumer(s, db)
		runUntil(t, c, s, 5)
		if db.count() != 5 || entries(m, resultStored) != 5 || entries(m, resultDuplicate) != 0 {
			t.Fatalf("rows %d, stored %d, duplicates %d", db.count(), entries(m, resultStored), entries(m, resultDuplicate))
		}
		if got := testutil.ToFloat64(m.redelivered); got < 2 {
			t.Fatalf("redelivered = %v, want the failed batch read again", got)
		}
	})
	t.Run("a table without this version's columns: nothing is read until migrate has run", func(t *testing.T) {
		s, db := newFakeStream(msgs(t, 3)...), newFakeSink()
		db.readyErrs = []error{errors.New("ingest.answers has no column typed")}
		c, m := testConsumer(s, db)
		if c.start() {
			t.Fatal("start = true on a table that can't take the rows")
		}
		if s.next != 0 || len(s.pending) != 0 || c.ready(context.Background()) == nil {
			t.Fatalf("read %d entries, %d pending: want none, and not ready", s.next, len(s.pending))
		}
		if got := testutil.ToFloat64(m.errors.WithLabelValues(opStore)); got != 1 {
			t.Fatalf("store errors = %v, want 1", got)
		}
		runUntil(t, c, s, 3)
		if db.count() != 3 || c.ready(context.Background()) != nil {
			t.Fatalf("after migrate: %d rows, ready: %v; want 3 and ready", db.count(), c.ready(context.Background()))
		}
	})
	t.Run("a stream or group that's gone is made again", func(t *testing.T) {
		s, db := newFakeStream(msgs(t, 3)...), newFakeSink()
		s.readErrs = []error{errors.New("NOGROUP No such key 'rb:answers' or consumer group 'ingest'")}
		c, _ := testConsumer(s, db)
		runUntil(t, c, s, 3)
		if s.groups != 2 || db.count() != 3 {
			t.Fatalf("groups %d, rows %d; want the group made twice and 3 rows", s.groups, db.count())
		}
	})
	t.Run("entries pending from before a restart come first", func(t *testing.T) {
		s, db := newFakeStream(msgs(t, 4)...), newFakeSink()
		s.next, s.pending["1-1"], s.pending["1-2"] = 2, true, true // read by this pod's last run, never acked
		c, m := testConsumer(s, db)
		runUntil(t, c, s, 4)
		if !slices.Equal(s.acked[:2], []string{"1-1", "1-2"}) || db.count() != 4 {
			t.Fatalf("acked %v, rows %d", s.acked, db.count())
		}
		if got := testutil.ToFloat64(m.redelivered); got != 2 {
			t.Fatalf("redelivered = %v, want 2", got)
		}
	})
}

func TestBackoff(t *testing.T) {
	// Each wait falls in the upper half of its step; the steps double up to the cap.
	steps := []time.Duration{200 * time.Millisecond, 400 * time.Millisecond, 800 * time.Millisecond,
		1600 * time.Millisecond, 3200 * time.Millisecond, 5 * time.Second, 5 * time.Second}
	for range 50 {
		var b backoff
		for i, step := range steps {
			if got := b.next(); got < step/2 || got > step {
				t.Fatalf("wait %d = %s, want within [%s, %s]", i, got, step/2, step)
			}
		}
	}
	// And they differ: two pods that failed together don't retry in step.
	seen := map[time.Duration]bool{}
	for range 20 {
		var b backoff
		b.next()
		seen[b.next()] = true
	}
	if len(seen) < 2 {
		t.Fatalf("20 second waits were all %v: no jitter", seen)
	}
}

// Another consumer's pending entries trimmed from the stream before it acked them: XAUTOCLAIM drops them from
// the pending list and returns their ids apart, and each counts as gone, as when a consumer reads its own.
func TestClaimCountsTrimmedEntriesAsGone(t *testing.T) {
	for _, tt := range []struct {
		name   string
		err    error
		ok     bool
		errors float64
	}{
		{"a reply read whole", nil, true, 0},
		{"a reply whose entries failed to parse: Redis dropped the deleted ids all the same", errors.New("an XAUTOCLAIM entry isn't an id and its fields"), false, 1},
	} {
		t.Run(tt.name, func(t *testing.T) {
			s := newFakeStream()
			s.gone, s.claimErr = 2, tt.err
			c, m := testConsumer(s, newFakeSink())
			if got := c.claimIdle(context.Background()); got != tt.ok {
				t.Fatalf("claimIdle = %v, want %v", got, tt.ok)
			}
			if got := entries(m, resultGone); got != 2 {
				t.Fatalf("gone = %d, want 2", got)
			}
			if got := testutil.ToFloat64(m.errors.WithLabelValues(opClaim)); got != tt.errors {
				t.Fatalf("claim errors = %v, want %v", got, tt.errors)
			}
		})
	}
}

// The group's lag and pending entries are unknown (NaN) until the first read, and again after a read that
// failed: a lag nobody reads is never shown as the last value read, or as none.
func TestLagIsUnknownUntilRead(t *testing.T) {
	s := newFakeStream(entry(t, "1-1"), entry(t, "1-2"), entry(t, "1-3"))
	c, m := testConsumer(s, newFakeSink())
	if !math.IsNaN(testutil.ToFloat64(m.lag)) || !math.IsNaN(testutil.ToFloat64(m.pending)) {
		t.Fatalf("before the first read: lag %v, pending %v; want NaN", testutil.ToFloat64(m.lag), testutil.ToFloat64(m.pending))
	}
	c.refreshInfo()
	if got := testutil.ToFloat64(m.lag); got != 3 {
		t.Fatalf("lag = %v, want 3", got)
	}
	s.infoErrs = []error{errors.New("connection refused")}
	c.refreshInfo()
	if !math.IsNaN(testutil.ToFloat64(m.lag)) || !math.IsNaN(testutil.ToFloat64(m.pending)) {
		t.Fatalf("after a failed read: lag %v, pending %v; want NaN", testutil.ToFloat64(m.lag), testutil.ToFloat64(m.pending))
	}
	if got := testutil.ToFloat64(m.errors.WithLabelValues(opInfo)); got != 1 {
		t.Fatalf("info errors = %v, want 1", got)
	}
}
