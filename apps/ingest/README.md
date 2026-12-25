# ingest

Reads the game's scored answers from the Redis stream and stores them in Postgres, with no room, player or address, for the rarity job and for the words players voted in.

The data pipeline's worker (ADRs 0168, 0177, 0178, 0195): game → `rb:answers` → **ingest** → `ingest.answers` → the rarity job ([#450](https://github.com/levtovhaim/rarebit/issues/450)). Made by `plat new-service` (ADR 0102), a Go service on the golden path with the runtime contract (CLAUDE.md rule 7).

## What it does

- **Reads** the game's answer stream (`ANSWER_STREAM`, `rb:answers`; the events are in the [game's README](../game/README.md) → State in Redis) as one consumer of the group `CONSUMER_GROUP` (`ingest`), named after its pod. It reads its own unacknowledged entries first, then new ones, `BATCH_SIZE` at a time, waiting up to `READ_BLOCK` for one. Every `CLAIM_IDLE`/2 it takes over the entries other consumers read and left unacknowledged for `CLAIM_IDLE` (`XAUTOCLAIM`): a killed pod's batch.
- **Stores** each batch in one transaction: one row per answer in `ingest.answers`, `INSERT … ON CONFLICT DO NOTHING`. A row is the hour (UTC), sha256 of `answer_id`, the category, the letter, the validator's key (ADR 0169) where it isn't the player's own text, and the verdict. The key is kept for a valid answer (its word-list entry's), and for an answer the room voted for only when it's Hebrew letters alone; every other answer is stored with `""` (`keptKey`). Only an answer the room voted for is also kept as it was typed (`keptTyped`, ADR 0195): 2 to 30 characters, Hebrew letters with single spaces, hyphens and geresh, never in `famous` or `historical-figure`; everything else has none. Nothing about the room, the player, the nickname, the points or the address (`event.go`).
- **Acknowledges** the batch's entries only after the commit. On any failure it acknowledges nothing and reads its own entries again after a backoff (doubling from 0.2 s to 5 s, with jitter): a redelivered entry is the same row, so nothing is counted twice. The Redis client neither retries a command nor dials twice for one; its own log lines come out as JSON warnings (`"msg":"redis client"`) like every other line.
- **Drops, counted,** what it can never store: a malformed entry, one outside the partitions' window, one Postgres refuses for what it holds (SQLSTATE 22 or 23, found by storing the batch one row at a time), one deleted from the stream before it was stored (its own entry read back without its fields, or another consumer's that `XAUTOCLAIM` reports deleted, which Redis then drops from the pending list). Each leaves the pending list (acknowledged, or dropped by Redis) and is logged with its stream id and the field or the constraint, never a value; Redis's drops are logged as a count.
- **Keeps the partitions:** `ingest.maintain_partitions()` at start and every `MAINTAIN_EVERY`, which also tells it the window rows may fall in (last month to two months ahead).
- **Makes the group again** when Redis answers `NOGROUP` (it restarted empty, or the stream was deleted), from the stream's start.

The table, the function and the role's grants are `validator migrate`'s (migrations `0003_ingest_answers.sql` and `0006_voted_words.sql`, `VALIDATOR_INGEST_ROLE`, ADR 0177): ingest connects as the role `ingest`, which may only insert into `ingest.answers` and call that function.

**The schema goes first.** An ingest that meets a table without its columns isn't ready and reads nothing from the stream, so during a rollout the older pods go on until `migrate` has run; an older ingest writes to the newer table as before.

## Run it

```bash
make ingest                  # go vet, go test -race, go build into build/
make ingest-integration      # against a throwaway Redis and Postgres (Docker): events in, rows out, kills, takeovers, a lost stream, the drain
make ingest-image-smoke      # the image, run non-root and read-only: its contract, endpoints and drain
```

`make ingest-integration` applies the validator's migrations to a fresh database per test, as `migrate` does, and grants a writer role as `migrate` grants it.

## Settings

Environment variables, checked at start: a bad value stops the process with every problem named in one JSON log line. No error or log line quotes a URL.

| Variable | Default | Meaning |
|---|---|---|
| `REDIS_URL` | required | The game's Redis, `redis://:password@host:6379`; holds a password |
| `DATABASE_URL` | required | Postgres as the role `ingest` (`rarebit-pg-ingest`'s `uri` in Kubernetes); holds a password |
| `ANSWER_STREAM` | `rb:answers` | The stream the game writes (ADR 0148) |
| `CONSUMER_GROUP` | `ingest` | The consumer group every ingest pod reads in |
| `CONSUMER_NAME` | `HOSTNAME` | This consumer's name in the group: the pod's name |
| `BATCH_SIZE` | `100` | Entries per read, and so per transaction (1 to 1000) |
| `READ_BLOCK` | `2s` | How long a read waits for a new entry (100ms to 10s) |
| `CLAIM_IDLE` | `1m` | Another consumer's entry unacknowledged this long is taken over (30s to 1h): above any batch's time in hand (10 s at most) |
| `MAINTAIN_EVERY` | `1h` | How often the partitions are kept (1m to 24h) |
| `ADDR` | `:8080` | Where it listens, `host:port` or `:port` |
| `LOG_LEVEL` | `info` | `debug`, `info`, `warn` or `error` |
| `DRAIN_DELAY` | `5s` | On SIGTERM, how long `/readyz` fails while it still serves (0 to 1m) |
| `SHUTDOWN_TIMEOUT` | `20s` | Then how long the requests in flight get (1s to 5m) |
| `GOMEMLIMIT` | (Go's) | Go's heap target; the deployment sets it below the memory limit |

## Endpoints

| Path | Answer |
|---|---|
| `GET /healthz` | 200 while the process answers (liveness: never a dependency's check) |
| `GET /readyz` | 200 when ready; 503 while draining (`draining`), or naming what failed (`redis`: no `PING`; `postgres`: can't insert into `ingest.answers`, or the table has no column `typed` yet, on a pool of its own; `consumer`: its group or its partitions' window isn't set up yet), within 0.8 s |
| `GET /version` | the git SHA it was built from |
| `GET /metrics` | Prometheus: the ones below, `ingest_http_requests_total`, `ingest_http_request_duration_seconds`, `ingest_draining`, `ingest_build_info`, and Go's and the process's |

| Metric | Labels | What |
|---|---|---|
| `ingest_entries_total` | `result` | entries acknowledged: `stored` (a new row), `duplicate` (its row was there: read again), `malformed`, `out_of_window`, `rejected` (Postgres refused the row), `gone` (deleted from the stream first; near, not exact: when a trim races a takeover, one entry can count twice, or on one pod while the other stored it) |
| `ingest_entries_redelivered_total` | | entries read again: its own after a failure or a restart, or another consumer's, taken over |
| `ingest_errors_total` | `op` | failed calls, each retried: `read`, `claim`, `store`, `ack`, `group`, `maintain`, `info` |
| `ingest_batch_duration_seconds` | | storing and acknowledging one batch |
| `ingest_stream_lag_entries` | | entries the group hasn't read yet, as Redis reports it (every 15 s); -1 when Redis can't tell; NaN before the first read and after a failed one |
| `ingest_stream_pending_entries` | | entries the group read and hasn't acknowledged, every consumer's; NaN like the lag |
| `ingest_partitions_until_seconds` | | the end of the partitions' window (Unix time): rows are stored up to it |

Alerts on them: `IngestBehind`, `IngestDroppingAnswers`, `IngestLagUnknown` and `IngestDown`, and `IngestNotReady` on its pods' readiness (`deploy/platform/alerts/ingest.yaml`, runbook `docs/runbooks/ingest.md`).

## Deploy

The shared chart (`deploy/charts/service`) runs it with `deploy/apps/ingest/values.yaml`, each environment's layer in `deploy/envs/<env>/ingest/` (its `DATABASE_URL`), and the image pins of the server (`ovh`) and prod, which CI's promotion writes (ADR 0084). Argo CD deploys it to every environment from git (ADR 0051), and a preview runs one, on its own Redis and Postgres (ADR 0081).

### Settings the deployment must get right

- **The grace period** outlasts the preStop pause + `DRAIN_DELAY` + `SHUTDOWN_TIMEOUT` + 3 s, or the kubelet kills the batch in hand. The consumer's own drain (the read in flight, the batch stored and acknowledged, leaving the group) takes 21 s at most and runs inside it. `make deploy` checks it.
- **A preStop pause or `DRAIN_DELAY`, not both:** either keeps the pod serving while the Service drops it.
- **`DATABASE_URL` is the role `ingest`'s login**, never the owner's (`rarebit-pg-app`): the owner could change or drop the answers. `make deploy` checks it.
- **`REDIS_URL` takes the password from the Secret `redis`** through `$(REDIS_PASSWORD)`, as the game's does.
- **Readiness `timeoutSeconds` 2 or more:** the checks take up to 0.8 s.
- **The memory limit** sits above `GOMEMLIMIT`, so Go collects garbage before the kernel kills the container.
- **Read-only root filesystem, non-root:** the image needs neither a writable disk nor a shell.

Operating it: [runbook](../../docs/runbooks/ingest.md).
