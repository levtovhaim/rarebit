# CI runners

Each job's runner comes from one policy file. Every job runs on GitHub-hosted runners. Until 2026-12-22 the longest checks ran on a second fleet, Incredibuild's, on a free trial: [how that worked](../legacy/incredibuild-runners.md).

![CI runner routing](../diagrams/ci-runners.svg)

## What it is

A job declares a class. [`ci/runner-policy.yaml`](../../ci/runner-policy.yaml) maps the class to a fleet per OS, and [`ci/resolve-runners.sh`](../../ci/resolve-runners.sh) turns that into `runs-on` labels.

| Class | Linux | Windows, macOS |
|---|---|---|
| `heavy-build` (today: the `validator` check) | GitHub-hosted | GitHub-hosted |
| `e2e` (the browser tests: the whole stack and a fake game on Linux, the fake game elsewhere) | GitHub-hosted | GitHub-hosted; macOS twice a week (`macos.yml`) |
| `light` | GitHub-hosted | GitHub-hosted |
| `docker`, `tf-plan`, `gate` | GitHub-hosted, always (`github_only`) | none |

The classes share one fleet today, and stay apart so that one kind of job can move again with one line. `github_only` holds the classes with AWS credentials and the one that decides merges. No variable moves them. `RUNNER_FLEET` forces one of the policy's fleets for the rest, and `RUNNER_LABEL` replaces the Linux label.

```mermaid
flowchart TD
    A["class + OS"] --> B{"class in github_only?"}
    B -- yes --> G["GitHub-hosted"]
    B -- no --> C{"Linux, and RUNNER_LABEL applies?"}
    C -- yes --> L["that label"]
    C -- no --> D{"RUNNER_FLEET"}
    D -- "policy (default)" --> P["fleet named by the class"]
    D -- "a fleet in the policy" --> E{"fleet has this OS?"}
    E -- yes --> F["the forced fleet"]
    E -- no --> G
```

With `RUNNER_FLEET=github`, only a GitHub-hosted `RUNNER_LABEL` applies. An unknown value or label stops the resolver with an error: a wrong label would leave a job queued with no message. The [`runner policy`](../../.github/workflows/runner-policy.yml) workflow runs a probe per class and OS, then checks which runner group GitHub says took each one. It also runs weekly as a canary.

## Why

- Every job on GitHub-hosted runners, since the trial of the second fleet ended: [ADR 0184](../adr/0184-every-ci-job-on-github-hosted-runners.md).
- Route by job class, and keep credentials off any vendor's machines: [ADR 0005](../adr/0005-ci-runner-fleets-by-job-class.md).
- A Linux check is `heavy-build` when it takes longer than about 90 s on GitHub-hosted: [ADR 0104](../adr/0104-incredibuild-for-checks-past-the-break-even.md).
- The browser tests build three images and play the whole stack on Linux: [ADR 0119](../adr/0119-browser-tests-play-the-whole-stack-on-incredibuild-linux.md).
- On Windows and macOS the same tests play a fake game server, since those runners have no Linux containers; Linux plays both to catch drift: [ADR 0120](../adr/0120-browser-tests-on-windows-and-macos-play-a-fake-game.md).
- Time jobs from the Actions API, not from inside them: [ADR 0065](../adr/0065-runner-measurements-from-the-actions-api.md).
- A probe GitHub dropped passes when another probe proved its label: [ADR 0067](../adr/0067-runner-policy-check-accepts-a-dropped-probe-whose-label-is-proven.md).
- Every hour, each runner label's p95 wait is judged against its limit, and one issue says when a label slows or stops being served; what to do about it stays a person's call: [ADR 0167](../adr/0167-ci-queue-time-check-per-runner-label.md).
- C++ on three OSes, macOS twice a week in a workflow of its own, since GitHub often has no Mac free: [ADR 0064](../adr/0064-native-code-built-on-linux-windows-and-macos.md), [ADR 0191](../adr/0191-macos-tests-in-their-own-workflow-twice-a-week.md).

## How it fails

| Symptom | Runbook |
|---|---|
| The issue `ci: runner queue time over its limit` opens or gets a comment | its report names the labels; [what it means](../runbooks/ci-runner-fallback.md#what-it-means) for `over` and `stuck` |
| Jobs stay queued | [what it means](../runbooks/ci-runner-fallback.md#what-it-means): GitHub's pool is short, or the label isn't served |
| Jobs of a re-run stay queued on an `incredibuild-*` label | the run is older than 2026-12-22 and uses its commit's policy: [update the branch](../runbooks/ci-runner-fallback.md#fix) |
| The resolver exits with an error | [what it means](../runbooks/ci-runner-fallback.md#what-it-means) |
| A job ran in a runner group the policy doesn't name | [what it means](../runbooks/ci-runner-fallback.md#what-it-means), [fix](../runbooks/ci-runner-fallback.md#fix) |
| `verify where the probes ran` fails at 10 minutes, and the probe runs later in the right group | a slow queue, not an outage: [what it means](../runbooks/ci-runner-fallback.md#what-it-means) |

Also known:
- There is no second fleet to switch to. When GitHub-hosted runners are down, CI waits for them.
- GitHub runs at most 20 of our jobs at once, and at most 5 on macOS. Ten pull requests at once reach that limit ([bursts](../benchmarks/parallel-agents.md#the-bottlenecks-and-their-fixes)).
- Any job of a workflow run can replace the run's artifacts. So the image push loads only the file whose sha256 the build job gave as its own output ([`_build-service.yml`](../../.github/workflows/_build-service.yml)).

## Proof

**The checks that moved** on 2026-12-22 ([measurements](../benchmarks/moved-checks.md)): wait plus run, median.

| Check | GitHub-hosted, now | Incredibuild, ordinary days | Incredibuild, a busy day |
|---|---|---|---|
| `validator` | 125 s | 54 s | 228 s |
| `e2e`, the whole stack | 426 s | 249 s | 361 s |
| `e2e-fake`, Linux | 389 s | 214 s | 287 s |
| `e2e-fake`, Windows | 397 s | 325 s | 391 s |

The rest of this section is from the evaluation of the second fleet.

**Start-up and compile speed,** five runs on 2026-11-30 ([findings](../benchmarks/ci-runner-findings.md), [rows](../benchmarks/data/runner-edge.csv)). The compile is abseil-cpp, cold, median.

| | GitHub-hosted | Incredibuild |
|---|---|---|
| Linux compile (4 vs 8 vCPUs) | 48 s | 18 s (2.7×) |
| Windows compile (4 vs 4 vCPUs) | 126 s | 67 s (1.9×) |
| Linux queue in the bursts, median / p95 | 3 s / 10–15 s | 58 s / 233 s |

- With that start-up, Incredibuild's Linux runner finishes first only for builds over about 1.5 min on GitHub (median queue), or about 6 min (p95 queue).
- A re-run compiled no faster on either fleet: no cache effect was seen.

**The real checks,** from the bursts of 2026-12-01 ([rows](../benchmarks/data/parallel-agents-pass2.csv); successful Linux jobs; nearest-rank median; total = queue + run). The table is in [ADR 0104](../adr/0104-incredibuild-for-checks-past-the-break-even.md).

| Check | GitHub: run / total (jobs) | Incredibuild: run / total (jobs) | Class now |
|---|---|---|---|
| `validator` | 101 s / 108 s (6) | 35 s / 54 s (12) | `heavy-build` |
| `native` | 29 s / 34 s (4) | 20 s / 39 s (8) | `light` |

The tail matters. Half of the 12 Incredibuild `validator` jobs finished within 54 s; the other half took 89–180 s, mostly queue. p95 total: 180 s, against 140 s on GitHub. These are few jobs from one day.

**The browser tests,** their first day on 2026-12-03 ([measurements](../benchmarks/e2e-runners.md), [rows](../benchmarks/data/e2e-jobs-2026-12-03.csv); nearest-rank median):

| Check | Runner | Jobs (passed) | Queue median / max | Run median |
|---|---|---|---|---|
| `e2e`, the whole stack | Incredibuild Linux | 11 (11) | 40 s / 328 s | 141 s |
| `e2e-fake`, Linux | Incredibuild Linux | 4 (4) | 13 s / 313 s | 78 s |
| `e2e-fake`, Windows | Incredibuild Windows | 4 (3) | 40 s / 658 s | 83 s |
| `e2e-fake`, macOS | GitHub-hosted | 2 (2) | 4 s / 306 s | 184 s |

- Incredibuild's queue had two modes that day: 13 of 19 jobs waited 11–44 s, and 5 waited about 5 minutes.
- The slow mode is the normal start plus a 300-second step in the vendor's service, since 2026-12-02. The machine itself is up 6–7 s before the job's first step ([how a runner arrives](../benchmarks/ci-runner-lifecycle.md)).
- The failed Windows job was one WebKit test whose page never finished loading in 120 s; the same test passed in the other three runs.

**Ten pull requests at once** took 6.0 min to the last `ci-ok` on `github` and 8.0 min on `incredibuild` ([pass 2](../benchmarks/parallel-agents.md#bursts-pass-2-on-main-with-the-fixes-2026-12-01-12211321-utc)). The `policy` burst took 17.1 min, set by a macOS job that never got a runner.
