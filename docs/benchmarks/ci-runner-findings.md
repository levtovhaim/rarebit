# CI runner findings (v1)

> History: every CI job runs on GitHub-hosted runners since 2026-12-22 ([how it used to work](../legacy/incredibuild-runners.md)).

What the runner measurements ([ADR 0065](../adr/0065-runner-measurements-from-the-actions-api.md)) found, comparing GitHub-hosted runners with Incredibuild's, the fleet being evaluated. The method, the setup and the first spike are in [`ci-runners.md`](ci-runners.md).

**Source:** five runs of [`runner-edge.yml`](../../.github/workflows/runner-edge.yml) on `main` at `ca8cff4`, on 2026-11-30 between 14:58 and 17:14 UTC, with `RUNNER_FLEET=policy`. They covered bursts of 1, 1, 10, 10 and 20 empty jobs per runner, and each burst-1 run was re-run once for the warm numbers. Runs: [46444817098](https://github.com/levtovhaim/rarebit/actions/runs/46444817098), [46448737914](https://github.com/levtovhaim/rarebit/actions/runs/46448737914), [46454136388](https://github.com/levtovhaim/rarebit/actions/runs/46454136388), [46458216974](https://github.com/levtovhaim/rarebit/actions/runs/46458216974), [46462267626](https://github.com/levtovhaim/rarebit/actions/runs/46462267626). Every job is a row in [`data/runner-edge.csv`](data/runner-edge.csv) (248 jobs), written by `plat bench ci --runs 5`.

**Queue** is a job's wait for a machine (created → started), from GitHub's own timestamps. Percentiles are nearest-rank, so each is a measured value.

## Start-up

Empty jobs, first attempt of each run. A burst starts that many jobs at once on each runner; the burst-1 and burst-10 rows each pool two runs.

| Burst | Runner | Jobs that ran | Queue median | p95 | Max | First to last start in a run |
|---|---|---|---|---|---|---|
| 1 | GitHub, Linux | 2 | 2 s | 2 s | 2 s | |
| 1 | GitHub, Windows | 2 | 2 s | 2 s | 2 s | |
| 1 | GitHub, macOS | 1 of 2 | 604 s | 604 s | 604 s | |
| 1 | Incredibuild, Linux | 2 | 168 s | 323 s | 323 s | |
| 1 | Incredibuild, Windows | 2 | 26 s | 26 s | 26 s | |
| 10 | GitHub, Linux | 20 | 3 s | 8 s | 8 s | 6 s |
| 10 | GitHub, Windows | 20 | 2 s | 8 s | 8 s | 6 s |
| 10 | GitHub, macOS | 14 of 20 | 608 s | 911 s | 911 s | 608 s |
| 10 | Incredibuild, Linux | 20 | 33 s | 168 s | 171 s | 156 s |
| 10 | Incredibuild, Windows | 20 | 31 s | 140 s | 154 s | 129 s |
| 20 | GitHub, Linux | 20 | 3 s | 13 s | 14 s | 12 s |
| 20 | GitHub, Windows | 20 | 10 s | 15 s | 15 s | 13 s |
| 20 | GitHub, macOS | 9 of 20 | 909 s | 1,535 s | 1,535 s | 926 s |
| 20 | Incredibuild, Linux | 20 | 66 s | 233 s | 233 s | 219 s |
| 20 | Incredibuild, Windows | 20 | 184 s | 299 s | 323 s | 296 s |

All bursts together, first attempts: Incredibuild Linux median **58 s**, p95 **233 s** (42 jobs); Incredibuild Windows median **44 s**, p95 **286 s** (42 jobs); GitHub Linux and Windows median **3 s**, p95 10–15 s.

## Compile

abseil-cpp 20260817.0, pinned by commit, Release, with every core: the `Compile` step's time. The queue is the compile job's own.

| Runner | Cores | Compile, cold (median) | Compile, warm (median) | Queue, cold (median / p95) |
|---|---|---|---|---|
| GitHub, Linux | 4 | **48 s** (5 runs) | 50 s (2) | 2 s / 2 s |
| Incredibuild, Linux | 8 | **18 s** (5) | 19 s (2) | 15 s / 273 s |
| GitHub, Windows | 4 | **126 s** (5) | 120 s (2) | 2 s / 2 s |
| Incredibuild, Windows | 4 | **67 s** (5) | 82 s (2) | 24 s / 24 s |
| GitHub, macOS | 3 | 55 s (3 of 5 ran) | 75 s (1 of 2 ran) | 603 s / 604 s |

## Findings

1. **Incredibuild compiles faster**: **2.7×** on Linux, with 8 vCPUs against 4, and **1.9×** on Windows with the same 4 vCPUs. So the Windows gain comes from faster machines, not more cores. Both are in line with the spike (1.9× on Linux CPU-bound work, [`ci-runners.md`](ci-runners.md)).
2. **Its start-up decides short jobs.** A cold Incredibuild job waits about a minute in the median and 4–5 minutes at p95; a GitHub-hosted job waits 2–3 seconds. With Linux's 2.7× speed-up, Incredibuild finishes first only once a build takes:
   - about **1.5 minutes** on a GitHub-hosted runner at the median queue;
   - about **6 minutes** at p95.

   On Windows, the same points are about 1.5 and 10 minutes.
3. **Today's `heavy-build` jobs are under that line.** `native` and `validator` run in under a minute ([`ci-runners.md`](ci-runners.md), 2026-11-27), so on Incredibuild they usually finish later than they would on GitHub-hosted runners. The policy ([ADR 0005](../adr/0005-ci-runner-fleets-by-job-class.md)) is unchanged here. Changing it is a decision for a new ADR, best made after `plat bench ci --workflow ci.yml` times the real checks.
4. **No cache effect.** A re-run compiled no faster on either fleet: Linux 18 → 19 s on Incredibuild, 48 → 50 s on GitHub. The vendor's built-in caching doesn't reach a CMake build directory, so speeding up rebuilds would need a compiler cache of our own, such as ccache. Re-runs didn't start faster either: the Incredibuild Linux median was 135 s (2 jobs).
5. **Incredibuild starts a machine for nearly every job, and starts them in parallel.** A burst of 20 used 16 machines per OS, and a burst of 10 used 8 to 10. The last of 20 Linux jobs started 219 s after the first. That corrects the 2026-11-27 note in `ci-runners.md`, which looked like one machine at a time. It peaked at 5 jobs running at once, but each job lasted only 2–3 seconds, so that peak shows no limit; a limit, if any, wasn't reached.
6. **GitHub-hosted Linux and Windows absorbed every burst.** 20 jobs per OS started within 15 seconds. At most 19 GitHub-hosted jobs ran at once, just under the Free plan's limit of 20 concurrent jobs.
7. **GitHub's macOS runners (`macos-26`, 3 cores) were the weak spot that day.**
   - 18 of 42 empty jobs, and 3 of 7 compile jobs, never got a runner and were cancelled after 15 to 45 minutes.
   - The macOS jobs that did run waited about 10 minutes in the median, and at most 2 ran at once.
   - The same happened to the runner policy probes and to a pull request's `native (macos)` check that afternoon, with no incident on GitHub's status page.
   - `native (macos)` is part of `ci-ok`, now a required check, so a dropped macOS job blocks a merge. Two options: run the macOS build on `main` and weekly only, or accept the wait.

## Limits

- **Coverage:** one afternoon, five runs, and two warm runs. One afternoon can't say whether macOS's wait is usual.
- **Workload:** abseil-cpp stands in for a large C++ build; it isn't ours.
- **Parallelism:** the start-up jobs last seconds, so they show start-up time and spread, not a cap on how many machines run at once.
- **macOS medians** count only the jobs that got a runner, so they flatter it.

## Next

- **The policy question** (finding 3): decided on 2026-12-02 from the real checks in the bursts of 2026-12-01 (ADR 0104): `validator` stays on Incredibuild, and `native` moves to GitHub-hosted runners.
- **macOS on pull requests** (finding 7): decided on 2026-12-02, macOS builds on `main` and in manual runs only (ADR 0103). The bursts of pull requests on 2026-12-01 ([parallel-agents.md](parallel-agents.md)) add evidence: `native (macos)` waited 5–10 minutes in 2 of 10 bursts and was dropped once, and it alone made a burst of 10 take 8.8 minutes instead of about 4.
- **Incredibuild's runners run make with parallel jobs** (found by the same bursts): `make game game-integration` started the tests before the install. The Makefile now runs a command's goals in order (`.NOTPARALLEL:`); check other multi-goal commands before moving a class to Incredibuild.
- **A queue-time alert:** built on 2026-12-14, the hourly `runner queue time` workflow, with limits set from 11 days of jobs (ADR 0167). The runner group's workflow access is still open (#67).
- **Longer jobs in bursts** for the parallelism cap: the bot swarm runs on each fleet in the parallel-agents work.
- **ccache**, against the vendor's cache, to see whether rebuilds get faster.
- **The browser tests** moved onto the fleet on 2026-12-03 (`e2e` on Linux, ADR 0119; `e2e` on Windows, ADR 0120). Their first day is in [`e2e-runners.md`](e2e-runners.md). It shows a queue with two modes: most jobs started within 44 s, and about a third waited about 5 minutes.
- **The wait and the machine, from the outside** (2026-12-06): [`ci-runner-lifecycle.md`](ci-runner-lifecycle.md). It corrects finding 5: the 16 were runner names, and by runner id each of the 20 jobs had its own runner. It also describes the vendor's cache: a volume that Go and npm use unasked, and nothing for C++ by default.
