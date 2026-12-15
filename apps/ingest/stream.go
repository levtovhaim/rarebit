package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"time"

	"github.com/redis/go-redis/v9"
)

// stream is the game's answer stream as one consumer of the group sees it: Redis (redisStream), or a fake in
// the unit tests. Every call returns at once except read with own false, which waits up to its block time.
type stream interface {
	// createGroup makes the group, reading from the stream's start, and the stream if it isn't there yet.
	// A group that's there already is no error.
	createGroup(ctx context.Context) error
	// read returns up to count entries: with own, this consumer's own entries read before and not acked yet
	// (an entry trimmed from the stream since comes back with no fields); without, new entries, waiting up
	// to block for one. No entry is no error.
	read(ctx context.Context, own bool, count int, block time.Duration) ([]redis.XMessage, error)
	// claim takes over up to count entries other consumers read and haven't acked for minIdle, from the
	// cursor start; it returns them and the next cursor ("0-0" once the whole list was seen).
	claim(ctx context.Context, minIdle time.Duration, start string, count int) ([]redis.XMessage, string, error)
	// ack marks the entries done for the group.
	ack(ctx context.Context, ids []string) error
	// info returns the group's lag (-1 when Redis can't tell) and its pending entries, every consumer's.
	info(ctx context.Context) (lag, pending int64, err error)
	// leave takes this consumer out of the group when it has nothing pending; it reports whether it did.
	leave(ctx context.Context) (bool, error)
	// ready checks Redis answers.
	ready(ctx context.Context) error
}

type redisStream struct {
	rdb                     *redis.Client
	stream, group, consumer string
}

// openRedis parses the URL and makes the client; it connects on first use.
func openRedis(url string, cfg config) (*redisStream, error) {
	opt, err := redis.ParseURL(url)
	if err != nil {
		return nil, errors.New("REDIS_URL isn't a valid Redis URL") // the parse error may quote it
	}
	opt.DialTimeout = connectTimeout
	opt.ReadTimeout = 3 * time.Second
	opt.WriteTimeout = 3 * time.Second
	opt.ContextTimeoutEnabled = true // each call's own deadline, the blocking read's included
	// No retry inside the client: a read whose reply was lost has delivered its entries to this consumer all
	// the same, and only an error makes the loop read its own pending entries again.
	opt.MaxRetries = -1
	opt.DialerRetries = 1 // one dial per call too: the loop's backoff is the only retry
	opt.PoolSize = 4
	opt.ClientName = "ingest"
	opt.DisableIdentity = true // no CLIENT SETINFO on connect
	return &redisStream{rdb: redis.NewClient(opt), stream: cfg.Stream, group: cfg.Group, consumer: cfg.Consumer}, nil
}

// redisLog takes the Redis client's own log lines (a failed dial, a bad connection dropped), which it would
// write as plain text to stderr, and logs them as JSON on stdout like every other line.
type redisLog struct{ log *slog.Logger }

func (l redisLog) Printf(_ context.Context, format string, v ...any) {
	l.log.Warn("redis client", "detail", strings.TrimPrefix(fmt.Sprintf(format, v...), "redis: "))
}

func (s *redisStream) close() error { return s.rdb.Close() }

func (s *redisStream) createGroup(ctx context.Context) error {
	err := s.rdb.XGroupCreateMkStream(ctx, s.stream, s.group, "0").Err()
	if err != nil && strings.HasPrefix(err.Error(), "BUSYGROUP") {
		return nil
	}
	return err
}

func (s *redisStream) read(ctx context.Context, own bool, count int, block time.Duration) ([]redis.XMessage, error) {
	args := &redis.XReadGroupArgs{Group: s.group, Consumer: s.consumer, Streams: []string{s.stream, ">"},
		Count: int64(count), Block: block}
	if own {
		args.Streams[1] = "0"
		args.Block = -1 // reading by id never waits; no BLOCK argument at all
	}
	res, err := s.rdb.XReadGroup(ctx, args).Result()
	if errors.Is(err, redis.Nil) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var msgs []redis.XMessage
	for _, st := range res {
		msgs = append(msgs, st.Messages...)
	}
	return msgs, nil
}

// noGroup is true for Redis's answer when the stream or the group is gone (a Redis that lost its data, or a
// stream deleted by hand): the group is made again.
func noGroup(err error) bool {
	return err != nil && strings.HasPrefix(err.Error(), "NOGROUP")
}

func (s *redisStream) claim(ctx context.Context, minIdle time.Duration, start string, count int) ([]redis.XMessage, string, error) {
	return s.rdb.XAutoClaim(ctx, &redis.XAutoClaimArgs{Stream: s.stream, Group: s.group, Consumer: s.consumer,
		MinIdle: minIdle, Start: start, Count: int64(count)}).Result()
}

func (s *redisStream) ack(ctx context.Context, ids []string) error {
	if len(ids) == 0 {
		return nil
	}
	return s.rdb.XAck(ctx, s.stream, s.group, ids...).Err()
}

func (s *redisStream) info(ctx context.Context) (int64, int64, error) {
	groups, err := s.rdb.XInfoGroups(ctx, s.stream).Result()
	if err != nil {
		return 0, 0, err
	}
	for _, g := range groups {
		if g.Name == s.group {
			return g.Lag, g.Pending, nil
		}
	}
	return 0, 0, errors.New("the consumer group isn't there")
}

// leaveScript deletes a consumer only if nothing is pending to it, in one step: XGROUP DELCONSUMER drops a
// consumer's pending entries with it, so an entry delivered between a check and the delete would be lost.
var leaveScript = redis.NewScript(`
if #redis.call('XPENDING', KEYS[1], ARGV[1], '-', '+', 1, ARGV[2]) > 0 then
  return 0
end
redis.call('XGROUP', 'DELCONSUMER', KEYS[1], ARGV[1], ARGV[2])
return 1
`)

func (s *redisStream) leave(ctx context.Context) (bool, error) {
	left, err := leaveScript.Run(ctx, s.rdb, []string{s.stream}, s.group, s.consumer).Int()
	return left == 1, err
}

func (s *redisStream) ready(ctx context.Context) error {
	return s.rdb.Ping(ctx).Err()
}

var _ stream = (*redisStream)(nil)
