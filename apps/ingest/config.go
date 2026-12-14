package main

import (
	"errors"
	"fmt"
	"log/slog"
	"net"
	"regexp"
	"strconv"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/redis/go-redis/v9"
)

// config holds every setting, read from the environment once at start (README.md → Settings).
type config struct {
	Addr            string
	LogLevel        slog.Level
	DrainDelay      time.Duration // /readyz fails and keep-alives are off; requests are still served
	ShutdownTimeout time.Duration // then the requests in flight, and the batch in hand, get this long

	RedisURL      string        // the game's Redis; holds a password, never logged
	DatabaseURL   string        // as ingest's own role (ADR 0177); holds a password, never logged
	Stream        string        // the game's answer stream (ADR 0148)
	Group         string        // the consumer group every ingest pod reads in
	Consumer      string        // this pod's name in the group: its hostname, the pod's name
	BatchSize     int           // entries per read, and so per transaction
	ReadBlock     time.Duration // how long a read waits for new entries
	ClaimIdle     time.Duration // an entry another consumer read and hasn't acked for this long is taken over
	MaintainEvery time.Duration // how often the answers' monthly partitions are kept
}

var (
	streamName   = regexp.MustCompile(`^[A-Za-z0-9:_.-]{1,128}$`)
	groupName    = regexp.MustCompile(`^[a-z0-9_-]{1,64}$`)
	consumerName = regexp.MustCompile(`^[A-Za-z0-9._-]{1,253}$`)
)

// loadConfig reads the settings and checks every one, so a bad value stops the process at start, with
// each problem named, instead of failing later. Errors never quote a URL: each holds a password.
func loadConfig(getenv func(string) string) (config, error) {
	cfg := config{
		Addr: ":8080", LogLevel: slog.LevelInfo, DrainDelay: 5 * time.Second, ShutdownTimeout: 20 * time.Second,
		Stream: "rb:answers", Group: "ingest", Consumer: getenv("HOSTNAME"),
		BatchSize: 100, ReadBlock: 2 * time.Second, ClaimIdle: time.Minute, MaintainEvery: time.Hour,
	}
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
	duration("READ_BLOCK", &cfg.ReadBlock, 100*time.Millisecond, 10*time.Second)
	// A live consumer's batch takes at most storeTimeout to store and ack, and its pending entries are read
	// again (which makes them fresh) after any failure: only a dead consumer's entries get this old.
	duration("CLAIM_IDLE", &cfg.ClaimIdle, 30*time.Second, time.Hour)
	duration("MAINTAIN_EVERY", &cfg.MaintainEvery, time.Minute, 24*time.Hour)

	cfg.RedisURL = getenv("REDIS_URL")
	if cfg.RedisURL == "" {
		errs = append(errs, errors.New("REDIS_URL is required"))
	} else if _, err := redis.ParseURL(cfg.RedisURL); err != nil {
		errs = append(errs, errors.New("REDIS_URL isn't a valid Redis URL")) // the parse error may quote it
	}
	cfg.DatabaseURL = getenv("DATABASE_URL")
	if cfg.DatabaseURL == "" {
		errs = append(errs, errors.New("DATABASE_URL is required"))
	} else if _, err := pgxpool.ParseConfig(cfg.DatabaseURL); err != nil {
		errs = append(errs, errors.New("DATABASE_URL isn't a valid Postgres URL")) // the parse error may quote it
	}
	if v := getenv("ANSWER_STREAM"); v != "" {
		if !streamName.MatchString(v) {
			errs = append(errs, fmt.Errorf("ANSWER_STREAM must be a Redis key of letters, digits and :_.-, got %q", v))
		}
		cfg.Stream = v
	}
	if v := getenv("CONSUMER_GROUP"); v != "" {
		if !groupName.MatchString(v) {
			errs = append(errs, fmt.Errorf("CONSUMER_GROUP must be lowercase letters, digits, _ and -, got %q", v))
		}
		cfg.Group = v
	}
	if v := getenv("CONSUMER_NAME"); v != "" {
		cfg.Consumer = v
	}
	if !consumerName.MatchString(cfg.Consumer) {
		errs = append(errs, fmt.Errorf("CONSUMER_NAME (else HOSTNAME) must be a host name, got %q", cfg.Consumer))
	}
	if v := getenv("BATCH_SIZE"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 || n > 1000 {
			errs = append(errs, fmt.Errorf("BATCH_SIZE must be a number from 1 to 1000, got %q", v))
		}
		cfg.BatchSize = n
	}
	return cfg, errors.Join(errs...)
}
