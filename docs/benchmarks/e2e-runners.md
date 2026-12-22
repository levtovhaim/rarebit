# Browser tests on the runner fleets (first day)

> History: every CI job runs on GitHub-hosted runners since 2026-12-22 ([how it used to work](../legacy/incredibuild-runners.md)).

What the browser tests' CI jobs took on their first day:
- the `e2e` check: the whole stack, on Incredibuild Linux ([ADR 0119](../adr/0119-browser-tests-play-the-whole-stack-on-incredibuild-linux.md));
- the `e2e-fake` check: the same tests against a fake game server, on Incredibuild Linux and Windows, and on GitHub-hosted macOS on `main` ([ADR 0120](../adr/0120-browser-tests-on-windows-and-macos-play-a-fake-game.md)).

These are the jobs CI ran, not a planned measurement. They cover one day and few jobs, and there's no GitHub-hosted run of the same Linux and Windows checks to compare them with yet.

**Source:** every `e2e` and `e2e-fake` job of the 11 `ci.yml` runs that had one on 2026-12-03, between 10:24 and 13:20 UTC. These are the pull requests #270 and #273 and the `main` pushes after them. Every job is a row in [`data/e2e-jobs-2026-12-03.csv`](data/e2e-jobs-2026-12-03.csv) (21 jobs).

**Queue** is a job's wait for a machine (created → started), and **run** is started → completed, both from GitHub's own timestamps. Medians are nearest-rank, so each is a measured value. Peak memory is the whole machine's, read each second by [`run-e2e.sh`](../../tests/fake-game/run-e2e.sh) and printed at the end of each job's log.

## The checks

| Check | Runner | Jobs (passed) | Queue median / max | Run median (range), passed jobs | Peak memory in use |
|---|---|---|---|---|---|
| `e2e`: the whole stack, 24 tests | Incredibuild Linux, 8 vCPUs | 11 (11) | 40 s / 328 s | 141 s (117–201 s) | not printed |
| `e2e-fake`, Linux: 21 tests | Incredibuild Linux, 8 vCPUs | 4 (4) | 13 s / 313 s | 78 s (78–97 s) | 3.8–4.0 of 15.7 GB |
| `e2e-fake`, Windows | Incredibuild Windows, 4 vCPUs | 4 (3) | 40 s / 658 s | 83 s (73–84 s) | 3.6–3.7 of 8.0 GB |
| `e2e-fake`, macOS (`main` only) | GitHub-hosted macOS | 2 (2) | 4 s / 306 s | 184 s (184–200 s) | 6.9–7.0 of 7.0 GB |

On macOS, Node's free-memory figure leaves out the file cache, so "in use" reads near full whether or not the tests are short of memory. It isn't a sign of pressure on its own.

## Findings

1. **Every Linux and Windows browser-test job runs on Incredibuild, and 18 of 19 passed.**
   - The failure was on `main`, in run [47113476298](https://github.com/levtovhaim/rarebit/actions/runs/47113476298). One WebKit test on Windows waited the full 120 s for the page to load from the fake (`page.goto`, waiting for `load`), and the other 20 tests passed.
   - The same test passed in the other three Windows runs.
   - Its trace is in that run's `e2e-fake-windows` artifact, kept for 7 days. The cause isn't known yet.
2. **Incredibuild's queue had two modes, and one longer wait.** Of the 19 Incredibuild jobs:
   - 13 waited 11–44 s;
   - 5 waited 282–328 s, about 5 minutes;
   - 1, on Windows, waited 658 s.

   The 5-minute waits hit every check and both OSes, so they look like the fleet's, not a check's. The same afternoon, the runner policy's own Windows probe waited 642 s (run [47109397282](https://github.com/levtovhaim/rarebit/actions/runs/47109397282)). That's past `verify`'s 10-minute rule, so `verify` failed, and a re-run passed ([runbook](../runbooks/ci-runner-fallback.md#what-it-means)).
3. **The run is short next to the wait.**
   - The whole-stack check runs about 2.5 minutes: the images and `make up`, npm and three browsers, then 24 tests. ADR 0119 has the split.
   - The fake on Windows runs about 1.4 minutes.
   - A 5-minute queue more than doubles either.
4. **Windows fits in 8 GB.** Three browsers and the fake peaked at 3.6–3.7 GB of 8.0, and Linux at 3.8–4.0 of 15.7.
5. **macOS stays on GitHub-hosted runners.** The vendor's console lists macOS labels, but neither probe got a runner:
   - `incredibuild-macos-26` was cancelled after 56 minutes;
   - `incredibuild-macos-latest` was still queued when this was written (run [47099439104](https://github.com/levtovhaim/rarebit/actions/runs/47099439104), created 11:48 UTC).

   The policy names only labels that have run a job.

## Limits

- **Coverage:** one day and 21 jobs. Incredibuild's queue changes by the hour (the [runner findings](ci-runner-findings.md) saw a 1-minute median on 2026-11-30).
- **No comparison yet:** the same Linux and Windows checks haven't run on GitHub-hosted runners, so there's no speed-up figure. ADR 0119's estimate rests on the image builds alone.
- **No cache:** every run installs npm's packages and the browsers on a fresh machine ([ADR 0044](../adr/0044-ci-tools-from-mise-without-its-env.md)), and that's part of the run time.

## Next

- Run the same checks on GitHub-hosted runners for the comparison. With `RUNNER_FLEET=github`, `validator` moves too.
- Find the cause of the WebKit-on-Windows load timeout (finding 1).
- The 5-minute queue mode (finding 2) decides whether short checks belong on the fleet at all, by [ADR 0104](../adr/0104-incredibuild-for-checks-past-the-break-even.md)'s rule. Ask the vendor what causes it.
- Fit `verify`'s 10-minute rule to the queues Windows actually sees.
- Looked into on 2026-12-06 ([`ci-runner-lifecycle.md`](ci-runner-lifecycle.md)): the 5-minute mode is the normal start plus a 300-second step in the vendor's service, and a macOS label gets no runner registration at all. That page has the questions for the vendor, with run and job ids.
