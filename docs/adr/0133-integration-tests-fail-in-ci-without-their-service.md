# 0133. Integration tests fail in CI without their service, and don't race a clock

- **Status:** accepted
- **Date:** 2026-12-08
- **Deciders:** platform owner

## Context

- **Integration suites skipped silently without their service** (#307). The game's and the bots' Redis tests skipped when `TEST_REDIS_URL` was missing, and the validator's Postgres tests when `VALIDATOR_TEST_DATABASE_URL` was. CI runs them through `make game-integration`, `make bots-integration` and `make validator-integration`, which start a throwaway container and set the URL. A change that dropped the URL from a target, or a job that ran the suite another way, would pass green with none of them run, and nothing would say so.
- **`npm test` in `apps/game` and `apps/bots` ran the integration files too,** skipped, so a skip was normal output.
- **A deadline test raced the clock** (#307). "takes an answer until the deadline" slept until 300 ms before a 3 s round's deadline, then until 60 ms after it. It slept on this process's clock; the deadline is on Redis's (ADR 0021), and the pod's clock offset to it is measured once. A runner that stalled for longer than the margin made it fail, and a bigger margin would only make that rarer.

## Decision

**An integration suite fails when its service's URL is missing and the run requires it; it skips loudly anywhere else. Tests about a deadline move the deadline instead of sleeping until it.**

- **Required when** `CI` is set (GitHub sets it on every runner) or `RAREBIT_REQUIRE_INTEGRATION` is (each `make *-integration` target sets it, so a target that loses its URL fails on a laptop too). Then a missing URL fails the suite: `redisSuite()` in the game's and the bots' test helpers throws at load, and `TestMain` in the validator's `internal/store` exits 1, each with the `make` target to run.
- **Anywhere else** the suite skips, with a `*** SKIPPED` banner naming the target, so a laptop without Docker still runs `npm test` and `go test ./...`.
- **Unit runs leave the integration files out:** `npm test` in `apps/game` and `apps/bots` excludes `*.integration.test.ts`. Go already needs `-tags integration`.
- **Deadline tests:** a test about a deadline starts a long round (60 s), so the sweeper's entry for it stays far ahead. It sets the room's deadline by Redis's own clock (`TIME`), with the same compare-and-set the game uses, and ends the round by making the sweeper's entry due. An answer that must arrive before the deadline gets half a second of round left, and tries again if the machine stalls for longer than that; one that must arrive after gets a deadline that already passed. Waits for the game to act are condition checks (a metric, a reply, a freed slot), not sleeps.

## Alternatives considered

| Option | Why not |
|---|---|
| Fail whenever the URL is missing | A laptop without Docker couldn't run the unit tests at all |
| A separate CI check that counts skipped tests | One more job to keep in step with every suite; the suite knows best what it needs |
| A bigger margin in the deadline test | It would only fail less often; the race stays |
| A fake clock in the game | The deadline check runs in Redis's Lua against Redis's `TIME`; a fake clock in Node wouldn't reach it, and the test would no longer check the real boundary |

## Consequences

- **Positive:** a CI job that loses its Redis or Postgres fails instead of passing empty; the deadline tests take about a second instead of a whole round, and don't depend on two clocks agreeing.
- **Negative:** a new integration suite has to use `redisSuite()` (or its own `TestMain`) to get the rule; one written with a bare `describe.skipIf` still skips silently. The offers test still waits 150 ms after each answer for its lookup; it has no deadline margin, but a lookup slower than that would fail it.
