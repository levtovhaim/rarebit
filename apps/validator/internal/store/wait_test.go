package store

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgconn"
)

func TestRetry(t *testing.T) {
	refused := errors.New("dial tcp 10.0.0.1:5432: connect: connection refused")
	login := fmt.Errorf("failed to connect: %w", &pgconn.PgError{Code: "28P01", Message: "password authentication failed"})
	noDB := fmt.Errorf("failed to connect: %w", &pgconn.PgError{Code: "3D000", Message: "database does not exist"})
	starting := fmt.Errorf("failed to connect: %w", &pgconn.PgError{Code: "57P03", Message: "the database system is starting up"})

	tests := []struct {
		name         string
		wait         time.Duration
		failures     []error // what the attempts return, in order; then success
		wantAttempts int
		wantErr      string // substring; empty for success
	}{
		{"up at once", time.Minute, nil, 1, ""},
		{"up on the third attempt", time.Minute, []error{refused, refused}, 3, ""},
		{"starting up, then up", time.Minute, []error{starting, refused}, 3, ""},
		{"a malformed URL isn't retried", time.Minute, []error{errBadURL}, 1, "isn't a valid Postgres URL"},
		{"a refused login isn't retried", time.Minute, []error{login}, 1, "password authentication failed"},
		{"a missing database isn't retried", time.Minute, []error{noDB}, 1, "database does not exist"},
		// Waits 1, 2, 4, 8, 10 s: the 6th attempt is at 25 s, and the next would start at 35 s, past 30 s.
		{"gives up when the next attempt would start past the wait", 30 * time.Second,
			repeat(refused, 10), 6, "didn't accept connections within 30s"},
		{"no wait: one attempt", 0, []error{refused}, 1, "didn't accept connections within 0s"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			clock := time.Unix(0, 0)
			attempts := 0
			_, err := retry(context.Background(), tt.wait,
				func(context.Context) (int, error) {
					attempts++
					if attempts <= len(tt.failures) {
						return 0, tt.failures[attempts-1]
					}
					return 1, nil
				},
				func(error, time.Duration) {},
				func() time.Time { return clock },
				func(_ context.Context, d time.Duration) error { clock = clock.Add(d); return nil },
			)
			if attempts != tt.wantAttempts {
				t.Errorf("attempts = %d, want %d", attempts, tt.wantAttempts)
			}
			switch {
			case tt.wantErr == "" && err != nil:
				t.Errorf("err = %v, want nil", err)
			case tt.wantErr != "" && (err == nil || !strings.Contains(err.Error(), tt.wantErr)):
				t.Errorf("err = %v, want one containing %q", err, tt.wantErr)
			}
		})
	}
}

// A SIGTERM while waiting ends the wait at once, without another attempt.
func TestRetryStopsWhenCancelled(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	attempts := 0
	_, err := retry(ctx, time.Hour,
		func(context.Context) (int, error) { attempts++; return 0, errors.New("connection refused") },
		func(error, time.Duration) {},
		time.Now,
		func(ctx context.Context, _ time.Duration) error { cancel(); return ctx.Err() },
	)
	if attempts != 1 || !errors.Is(err, context.Canceled) {
		t.Errorf("attempts = %d, err = %v; want 1 and context.Canceled", attempts, err)
	}
}

func repeat(err error, n int) []error {
	out := make([]error, n)
	for i := range out {
		out[i] = err
	}
	return out
}
