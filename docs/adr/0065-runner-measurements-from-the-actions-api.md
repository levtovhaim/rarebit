# 0065. The runner measurements run in their own workflow, and their timings come from the Actions API, not from the jobs

- **Status:** accepted
- **Date:** 2026-11-30
- **Deciders:** platform owner

## Context

- **The runner policy rests on spike numbers** (ADR 0005, `docs/benchmarks/ci-runners.md`): one run per runner, on toy workloads, in November's first week. Its first real runs queued 41 s and 11 s on Incredibuild, against 2.5–3.5 min in the spike (#67).
- **What decides where a job class goes** is how long a job waits for a machine (alone, and when many start at once), and how fast it builds once it has one.
- **A job can't time its own wait:** it starts only after the wait.

## Decision

**`.github/workflows/runner-edge.yml` runs the measurements; `plat bench ci` reads them (ADR 0066).**
- **Which runners:** every OS each fleet has, with the labels from `ci/runner-policy.yaml`'s `fleets`. It's the one workflow besides the spike that names fleets' labels on purpose, through its matrix.
- **startup:** empty jobs, a burst of 1, 10 or 20 at once on each runner. A manual run picks the burst; the weekly run (Mondays) uses 1, as a cheap trend.
- **compile:** abseil-cpp, pinned by commit (the 20260817.0 LTS), built with every core. A re-run of the same workflow run repeats it warm.
- **The jobs time nothing.** `plat bench ci` reads every job's and step's timestamps from the Actions API: queue (created → started), run, and the `Compile` step. It writes one CSV row per job and sums each kind, fleet, OS and attempt as a median and a nearest-rank p95.
- **Never on a pull request:** these jobs run on the vendor's runners, and a fork's pull request runs its own workflow files. On demand and weekly only, with no secrets, no OIDC token and no cache.

## Alternatives considered

| Option | Why not |
|---|---|
| Time each job inside itself (as the spike did) | A job can't see its own queue time, and a vendor runner could report anything |
| Measure the real CI checks only | They run when code changes, not at fixed times, and mix the policy's choice with the change's size |
| A larger benchmark (LLVM, protobuf with tests) | Tens of minutes per run on each runner, out of a trial with limited minutes |

## Consequences

- **Good:** queue time and build time per fleet and OS, from GitHub's own records, repeatable on demand.
- **Bad / risks:**
  - **every run uses Incredibuild trial minutes,** and a burst of 20 on five runners meets GitHub's concurrency limit of the free plan: a limit hit is a finding, recorded as one;
  - **abseil-cpp measures compile speed, not our build:** the CI checks' own timings, which `plat bench ci` can read too, are the second source;
  - **a step's timestamps come from the runner, a job's from GitHub:** a runner with a wrong clock skews `compile_s` but not `queue_s` or `run_s`. The CSV keeps both, and a compile time longer than its job's run time marks a bad clock.

## How we'll know it was right

- `docs/benchmarks/ci-runners.md` gets medians and p95s per fleet and OS from at least 5 runs, and the policy's choices follow from them.
