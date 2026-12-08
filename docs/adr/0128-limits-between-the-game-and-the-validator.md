# 0128. Limits between the game and the validator: a cap per game pod, retries with jitter inside a budget, a circuit breaker, and load shedding in the validator

- **Status:** accepted
- **Date:** 2026-12-08
- **Deciders:** platform owner

## Context

- **Nothing capped the game's calls.** Every 200 ms, a pod's sweeper starts up to 20 due rooms without waiting for the ones it started before, so the rooms in evaluation have no cap. Each evaluation checks up to 8 answers at once (ADR 0021). Node's `fetch` opens a new connection for every concurrent request, with no limit.
- **The validator queued everything.** Past `DB_MAX_CONNS` (10) a request waits for a pool connection until its 3 s timeout, then answers 503 (ADR 0015). The game tried every failed answer once more right away, with no pause and no jitter. An overloaded validator got twice the load, and after up to 7 s every answer went to the room's vote anyway.
- **A pod holds a room's lease for 15 s while it evaluates it** (ADR 0021). Past that, another pod may evaluate the same room. The compare-and-set keeps one result, but the work and the wait double.
- **Some limits already exist.** Suggestions are capped at 4 at once per validator replica (800 ms) and 16 in flight per game pod, with one attempt of 1 s (ADR 0050). The bots' words are fetched with one attempt of 1.5 s at a round's start (ADR 0127).
- **A failed check already has a path:** the answer becomes `unknown` and the room votes on it. In a game with bots and no human who can vote, it costs no strike (ADR 0127). That path stays; this decision is about reaching it quickly and without adding load.

## Decision

**Each game pod caps its validator calls, retries only what can succeed within a time budget, and stops calling while the validator keeps failing. Each validator replica serves a fixed number of requests at once and refuses the rest at once with 503 and `Retry-After`.**

### The game (`apps/game/src/validator.ts`), per pod

- **Slots.** At most `VALIDATOR_MAX_IN_FLIGHT` (32) calls are in flight, across all four endpoints. That also caps the pod's connections to the validator.
  - Other calls wait in line, first come first served, up to `VALIDATOR_MAX_QUEUED` (256). Past that, a call is refused at once (`queue_full`).
  - A call waits for a slot only within its own budget. If no slot frees in time, it's refused (`queue_timeout`).
  - **Suggestions never wait:** with no free slot, there's no lookup (`skipped`). They're a bonus (ADR 0050). The per-pod cap of 16 stays, so with the default 32 slots, suggestions never hold more than half of them.
- **Budgets.** An answer's check gets `VALIDATOR_BUDGET_MS` (4 s) in all: the wait for a slot, every attempt (3.5 s each at most) and the pauses between them. Words get 1.5 s, categories 4 s, and a suggestion one attempt of 1 s.
  - The budget can be set to at most 10 s. That stays under the 15 s lease, so a slow validator never lets two pods evaluate the same room.
- **Retries.** Only connection errors and 502, 503 and 504 are retried: up to 3 attempts for an answer, and 2 for words and categories.
  - The pause before a retry is the `Retry-After` value, when the validator sends one, plus **jitter**: a random time in [0, min(1 s, 100 ms × 2^(attempt−1))), or in [0, `Retry-After` / 2) when that is longer. After a shed, the calls the validator turned away together come back spread over half a second, not 100 ms.
  - A retry isn't sent if the pause plus 250 ms doesn't fit what's left of the budget.
  - **A 5xx without `Retry-After` is retried only with a fair time left:** the validator's own 3 s limit on a request, or the whole budget when that's shorter. That 503 means the validator's database didn't answer in time, and an attempt with less time would only time out after taking a slot and a wait for a database connection. A shed 503 carries `Retry-After` and came back before any work, so it needs only the 250 ms.
  - **A timed-out attempt is never retried:** the validator is slow, and another request would only add to its load.
  - A 4xx is the validator's answer, and a 500 is a fault: neither is retried.
- **A circuit breaker.** After 5 failed calls in a row, the breaker opens for 5 s. A failed call is a connection error, a 5xx or an unreadable body, after its retries, or a timeout after a fair time to answer (as above). An attempt cut short by its wait in this pod's queue that then times out doesn't count: the validator didn't get a fair chance, and counting it would open the breaker on a healthy validator whenever the queue is long. While the breaker is open:
  - answers get `unavailable` at once, so they go to the room's vote;
  - bots get no words, and sit the round out excused;
  - categories come from the cache, or from the list another pod shared;
  - suggestions are skipped.

  - calls that began before it opened stop at their next step (a slot from the queue, a retry), without a request.

  After the 5 s, the next call is let through as a probe. If it succeeds, the breaker closes; if it fails, the breaker opens again. A probe that never reached the validator (no slot in time) hands the probe to the next call.

  Four kinds of result never move the breaker: a 4xx, a suggestion's outcome, a refusal by the slots, and a timeout cut short by the queue. A 4xx is an answer, but a bad letter says nothing about the validator's database. A suggestion's 503 is the validator's own cap (ADR 0050). A refusal by the slots means this pod is busy, not that the validator is down.
- **Metrics,** six of them, with at most three label values each:
  - `game_validator_calls_in_flight`
  - `game_validator_calls_queued`
  - `game_validator_calls_refused_total{reason}`: `queue_full`, `queue_timeout`, `circuit_open`, for answers, words and categories (a suggestion not sent counts in `game_answer_suggestions_total{outcome="skipped"}` only)
  - `game_validator_retries_total{reason}`: `connection`, `status`
  - `game_validator_circuit_open` (it moves to half-open only when a call comes, so with no calls it stays 1 after the cool-down)
  - `game_validator_circuit_opened_total`

### The validator, per replica

- At most `VALIDATOR_MAX_IN_FLIGHT` (32) API requests (`/v1/*`) are served at once. The setting must be at least `DB_MAX_CONNS`: a lower value would refuse requests while connections sit idle.
- The next request is answered at once, before its body is read: **503 `{"error":"busy"}` with `Retry-After: 1` and `Connection: close`.** The Service balances connections, not requests, and the game reuses its connections: closing this one sends the retry through a new connection, which may reach a replica with a free slot instead of this full one. A suggestion refused by its own cap of 4 gets `Retry-After` too.
- `/healthz`, `/readyz`, `/metrics` and `/version` are never limited. A full replica still answers its probes and its scrape.
- **Metrics:** `validator_requests_in_flight` and `validator_requests_shed_total{route}`, one series for each of the 4 API routes.

### How the limits relate

| Layer | Limit (default) | In prod today |
|---|---|---|
| Postgres | `max_connections` (CloudNativePG's default, 100) | 2 replicas × `DB_MAX_CONNS` 10 = 20 connections |
| Validator replica | `VALIDATOR_MAX_IN_FLIGHT` 32 ≥ `DB_MAX_CONNS` 10 | 10 requests on a connection, up to 22 waiting for one; 2 replicas = 64 requests at once |
| Game pod | `VALIDATOR_MAX_IN_FLIGHT` 32 + `VALIDATOR_MAX_QUEUED` 256 | 2 to 6 pods (KEDA): 64 to 192 calls in flight |
| One answer's check | `VALIDATOR_BUDGET_MS` 4 s ≤ 10 s | under the 15 s lease |

- At the top of the range, the game pods can have more calls in flight (up to 192) than the validator replicas serve (64). This is deliberate: a refusal costs the validator almost nothing. The game spreads its retries with jitter, and the breaker stops the calls if they keep failing.
- **To scale up, add validator replicas.** Don't raise each replica's limit: keep the game pods' total near the replicas' total. Keep replicas × `DB_MAX_CONNS` well under Postgres's `max_connections`; the migrate Job and the operator need connections too.
- The defaults are a starting point. The load test (`docs/benchmarks/game-load.md`) is where to tune them, with these metrics.

## Alternatives considered

| Option | Why not |
|---|---|
| An undici `Agent` with a connection limit (the issue's proposal) | The slots already cap connections at `VALIDATOR_MAX_IN_FLIGHT`. A second limit would add a dependency, and nothing else. |
| Retry only connection errors (the issue's proposal) | A 503 from shedding is the validator's own signal to come back. With `Retry-After`, jitter and the budget, the retry arrives after the requests in flight have cleared. |
| Retry a timed-out attempt | The slow validator would get more requests just when it's slow. |
| Keep the connection open on a shed 503 | The retry would reuse it, back to the replica that just said it's full, while another may have free slots. |
| Jitter alone, ignoring `Retry-After` | Pods would come back within about 100 ms, while the replica that refused them is still full. |
| A queue in the validator | Waiting for a pool connection already is a queue. A longer one only holds the game's calls until they time out. A fast 503 lets the game decide within its own budget. |
| A breaker per validator replica | The game sees one Service address; a breaker per replica would need endpoint discovery. A breaker for the whole pod opens only when calls keep failing across the replicas. |
| A new alert for shedding | `ValidatorErrors` already fires on the share of 5xx on `/v1/validate`, and shed 503s count in it. The runbook tells shedding from database errors with `validator_requests_shed_total`. |

## Consequences

- **Bounded delays.** A slow validator now delays a round's results by at most the budget (4 s), not 7 s. While the breaker is open, there's no delay: the answers go to the vote at once.
- **An outage costs little.** Each pod makes the failed calls that open the breaker (5, plus the attempts already in flight when it opens), then one probe every 5 s at most. The calls waiting in line stop without a request.
- **Bursts go to the vote.** In a burst beyond 32 + 256 calls on one pod, the extra answers go to the vote at once, and `game_validator_calls_refused_total{reason="queue_full"}` shows it.
- **No deploy change.** Every new setting has a default: three on the game, one on the validator.
- **Mixed versions during a rollout work.** An old game retries a shed 503 once, at once: no worse than before. A new game against an old validator gets no shedding, but its own limits still apply.
