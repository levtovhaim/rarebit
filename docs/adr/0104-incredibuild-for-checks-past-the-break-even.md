# 0104. A Linux check runs on Incredibuild when its median on GitHub-hosted runners is past the break-even

- **Status:** accepted; supersedes part of ADR 0064 (native's Linux build on Incredibuild)
- **Date:** 2026-12-02
- **Deciders:** platform owner

## Context

- **ADR 0005 sends long compiles (`heavy-build`) on Linux to Incredibuild,** because an Incredibuild machine compiles faster but takes time to start. `native` and `validator` were both put in that class before any real check was timed.
- **The runner evaluation measured both sides** (`docs/benchmarks/ci-runner-findings.md`):
  - compiles run 2.7× faster on Incredibuild's Linux machines (8 vCPUs against 4);
  - a cold Incredibuild job waits about a minute for a machine in the median, and 4 to 5 minutes at the 95th percentile, against 2 to 3 seconds on GitHub;
  - so Incredibuild finishes first only for jobs whose run on GitHub-hosted Linux is longer than about 1.5 minutes (median) to 6 minutes (95th percentile).
- **The real checks, timed on each fleet** in the bursts of pull requests of 2026-12-01 (`docs/benchmarks/data/parallel-agents-pass2.csv`, Linux jobs that succeeded):

  | Check | GitHub-hosted: run / total median / total p95 | Incredibuild: run / total median / total p95 |
  |---|---|---|
  | `native` | 29 s / 34 s / 71 s (4 jobs) | 20 s / 39 s / 119 s (8 jobs) |
  | `validator` (build, race tests, integration) | 101 s / 108 s / 140 s (6 jobs) | 35 s / 54 s / 180 s (12 jobs) |

  Total is queue plus run. `native` runs too briefly to win back the start-up. `validator` finishes in half the time in the median.

## Decision

**A Linux check belongs in `heavy-build`, on Incredibuild, when its median run on GitHub-hosted Linux is longer than about 90 seconds.** Shorter checks use a GitHub-hosted class.
- **Today, `validator` stays in `heavy-build`,** at 101 s on GitHub and 35 s on Incredibuild.
- **`native` moves to `light`** (`.github/workflows/_build-native.yml`). On Windows and macOS that's the same GitHub-hosted runner as before; only Linux changes.
- **The rule is re-checked when a check's time changes.** `runner-edge.yml` measures the fleets weekly, and `plat bench agents --remeasure` reads the real checks' times back from the Actions API. A check that crosses the line moves with a one-line change to its class, recorded here or in a new ADR.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep both on Incredibuild | `native` waits longer for a machine than it runs, and its p95 total is 119 s against 71 s |
| Move both to GitHub-hosted | `validator` would take twice as long in the median, on every pull request that touches Go, `native/` or `data/` |
| Decide on the p95 instead of the median | Incredibuild's cold-start tail (up to 145 s of queue for `validator`) would rule it out for every check today, even one it halves in the median. The tail is the cost we accept for the median gain |

## Consequences

- **Good:**
  - each check runs where it finishes first in the median;
  - the class choice is a number with a source, not a guess.
- **Bad / risks:**
  - **`validator`'s p95 is worse on Incredibuild** (180 s against 140 s), from cold-start queues. In a burst of many pull requests, the tail is what people notice;
  - **the measurements are few:** 4 to 12 jobs per cell, on one day;
  - **the line moves** as checks grow, and only a re-measurement notices.

## How we'll know it was right

- `validator`'s median total stays under its GitHub-hosted median in the weekly re-measurement.
- A check that grows past about 90 s on GitHub-hosted Linux gets moved to `heavy-build`, and one that shrinks gets moved out.
