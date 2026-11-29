package store

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
)

// The waits between connection attempts: doubling from firstRetry up to maxRetry, so a database that comes
// up is found within maxRetry, while one that's down isn't hammered.
const (
	firstRetry = time.Second
	maxRetry   = 10 * time.Second
)

// ConnectWhenUp is Connect, tried again while the database doesn't accept connections yet, for up to wait.
// `validator migrate` starts as soon as its Job does, which can be minutes before the database exists (a
// fresh cluster installs its Postgres operator first). Without waiting, each refused connection would fail
// the Job's pod and spend one of its few retries on the database's start-up instead of on a real error.
// onRetry is told each failure and the wait before the next attempt.
func ConnectWhenUp(ctx context.Context, url string, wait time.Duration, onRetry func(err error, next time.Duration)) (*pgx.Conn, error) {
	return retry(ctx, wait, func(ctx context.Context) (*pgx.Conn, error) { return Connect(ctx, url) },
		onRetry, time.Now, sleep)
}

// retry calls attempt until it succeeds, fails for good, or the next attempt would start past wait.
func retry[T any](ctx context.Context, wait time.Duration, attempt func(context.Context) (T, error),
	onRetry func(error, time.Duration), now func() time.Time, sleep func(context.Context, time.Duration) error,
) (T, error) {
	deadline := now().Add(wait)
	delay := firstRetry
	for {
		v, err := attempt(ctx)
		if err == nil || permanent(err) || ctx.Err() != nil {
			return v, err
		}
		if now().Add(delay).After(deadline) {
			return v, fmt.Errorf("the database didn't accept connections within %s: %w", wait, err)
		}
		onRetry(err, delay)
		if err := sleep(ctx, delay); err != nil {
			return v, err
		}
		delay = min(delay*2, maxRetry)
	}
}

// permanent reports the errors that waiting won't fix: a malformed URL, a refused login (SQLSTATE class
// 28) and a database that doesn't exist (3D000).
func permanent(err error) bool {
	if errors.Is(err, errBadURL) {
		return true
	}
	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) {
		return strings.HasPrefix(pgErr.Code, "28") || pgErr.Code == "3D000"
	}
	return false
}

func sleep(ctx context.Context, d time.Duration) error {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-t.C:
		return nil
	}
}
