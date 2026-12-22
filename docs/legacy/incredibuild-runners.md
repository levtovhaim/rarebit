# Legacy: CI on Incredibuild's hosted runners

From 2026-11-23 to 2026-12-22, some of this repository's CI jobs ran on [Incredibuild](https://www.incredibuild.com/)'s hosted runners, on a free trial. The trial's last day was 2026-12-23, and the day before it every job moved to GitHub-hosted runners ([ADR 0184](../adr/0184-every-ci-job-on-github-hosted-runners.md)). This page keeps how it worked, what it was good at and how to do it again.

Thanks to Incredibuild for the trial. For a month its machines ran this repository's longest checks.

> Nothing here describes CI today. For that, see [the tour](../tour/02-ci-runners.md).

![How a job found its runner, with two fleets](diagrams/ci-runners.svg)

## What ran there

| Check | What it does | Runner | When |
|---|---|---|---|
| `native`, Linux | builds and tests the C++ code | `incredibuild-ubuntu-2404` | 2026-11-27 to 2026-12-02, when its half-minute build moved to GitHub ([ADR 0104](../adr/0104-incredibuild-for-checks-past-the-break-even.md)) |
| `validator` | builds the Go service, runs its tests with the race detector and against Postgres | `incredibuild-ubuntu-2404` | from 2026-11-27 |
| `e2e` | builds the images, starts the whole stack, plays it in three browsers | `incredibuild-ubuntu-2404` | from 2026-12-03 ([ADR 0119](../adr/0119-browser-tests-play-the-whole-stack-on-incredibuild-linux.md)) |
| `e2e-fake` | plays the same browser tests against a fake game server | `incredibuild-ubuntu-2404` and `incredibuild-windows-2022` | from 2026-12-03 ([ADR 0120](../adr/0120-browser-tests-on-windows-and-macos-play-a-fake-game.md)) |

Everything else stayed on GitHub-hosted runners: short checks, macOS, and always the jobs that hold AWS credentials or decide merges.

## How it worked

- **One policy file named two fleets.** [`ci/runner-policy.yaml`](../../ci/runner-policy.yaml) gave each fleet a runner label per OS, and sent each job class to a fleet ([ADR 0005](../adr/0005-ci-runner-fleets-by-job-class.md)). `heavy-build` on Linux and `e2e` on Linux and Windows went to `incredibuild`.
- **A job asked by label.** `runs-on: incredibuild-ubuntu-2404` was enough. Incredibuild's GitHub App saw the queued job, started a machine and registered it as a runner for that one job.
- **A number decided who went there.** A Linux check moved when its median on a GitHub-hosted runner was over about 90 seconds, the point where a faster machine won back the wait for it ([ADR 0104](../adr/0104-incredibuild-for-checks-past-the-break-even.md)).
- **One variable brought everything back.** `RUNNER_FLEET=github` moved every class to GitHub-hosted runners with no commit. It was tried on 2026-11-27, and a full re-run of the same workflow landed on GitHub.
- **Three checks watched it:**
  - a weekly probe asked GitHub which runner group took each job;
  - an hourly check compared each label's wait with a limit ([ADR 0167](../adr/0167-ci-queue-time-check-per-runner-label.md));
  - a weekly measurement timed both fleets on the same work.

The other pictures of that time: [CI, runners and agents end to end](diagrams/ci-end-to-end.svg) ([PNG](diagrams/ci-end-to-end.png)), [many agents](diagrams/agents.svg), and [their draw.io source](diagrams/rarebit-platform.drawio).

## What worked well

- **The machines were fast.** The same C++ compile took 18 s on its Linux runner and 48 s on GitHub's, **2.7× faster** with 8 vCPUs against 4. On Windows it took 67 s against 126 s, **1.9× faster** with the same 4 vCPUs ([findings](../benchmarks/ci-runner-findings.md#compile)).
- **Real checks felt it.** In the bursts of 2026-12-01, `validator` ran in 35 s against 101 s, and finished in 54 s against 108 s with the wait included ([ADR 0104](../adr/0104-incredibuild-for-checks-past-the-break-even.md), [rows](../benchmarks/data/parallel-agents-pass2.csv)).
- **On an ordinary day the checks finished sooner, wait included.** From 2026-12-10 to 12-12 the medians were 54 s for `validator` and 249 s for `e2e`. On GitHub's runners they take 125 s and 426 s ([moved checks](../benchmarks/moved-checks.md)).
- **It took one label to use.** Same workflow, same steps, and on Linux the same preinstalled tools as GitHub's image, a few releases behind ([spike](../benchmarks/ci-runners.md#runners)).
- **Every job got a clean machine.** No runner ran two jobs, and none of the 568 jobs that started there lost its machine ([lifecycle](../benchmarks/ci-runner-lifecycle.md#our-side)).
- **It took load off GitHub's limit** of 20 jobs at once. With ten pull requests at once and 28 jobs moved, the jobs left on GitHub waited 2 s on average, not 14 s ([bursts](../benchmarks/parallel-agents.md)).
- **It made our CI better.** Its runners run `make` goals in parallel, which showed that two of our targets only worked in order; the Makefile now says so. A slow clock on its Windows machines showed that the fake game server trusted the wall clock; it no longer does.

## What didn't

- **The wait for a machine.** The median start on Linux was 58 s and the 95th percentile 233 s, against 3 s and 10–15 s on GitHub ([findings](../benchmarks/ci-runner-findings.md#start-up)).
- **It got worse during the trial.** From 2026-12-02, a slow start was a normal start plus 300 seconds, sometimes 600 or 900. The machine itself was up 6–7 seconds before the job's first step, so the time went before it existed ([lifecycle](../benchmarks/ci-runner-lifecycle.md#the-wait)). Most jobs still started in seconds. But on a busy day, 2026-12-14, `validator` waited 183 s in the median for a 46-second run ([moved checks](../benchmarks/moved-checks.md)).
- **Part of the speed was a shared cache.** Every Linux machine came with a cache volume that Go and npm used unasked. 143 of 168 `validator` jobs took their unit tests' results from it and didn't run them. With empty caches the same targets took 43.5 s, not 26.6 s; GitHub's runner took 93–95 s ([lifecycle](../benchmarks/ci-runner-lifecycle.md#the-machine)).
- **Less memory on Windows:** 8 GB, against 16 GB. The browser tests fit, with a peak of 3.7 GB ([browser tests](../benchmarks/e2e-runners.md)).
- **No macOS.** The console listed macOS labels, but no job on one ever got a machine ([lifecycle](../benchmarks/ci-runner-lifecycle.md#macos-labels)).
- **Broad permissions.** Its GitHub App asks for write access to repository administration, webhooks, Actions and commit statuses. That's why no job with credentials ran there, and why the App was installed on this repository only ([ADR 0005](../adr/0005-ci-runner-fleets-by-job-class.md)).

## Why it ended

The free trial ran until 2026-12-23. GitHub-hosted runners are free for a public repository, and three checks didn't justify paying for a second fleet. It wasn't about speed: most days, the checks were quicker there.

## How to bring a vendor's fleet back

It's one pull request, with an ADR. The steps are the same for any vendor whose runners answer to a label.

1. **Install the vendor's GitHub App** on this repository only, and restrict its runner group to it. An organization owner does this. Read what permissions it asks for first.
2. **Check that a label is really served.** Add it to the matrix in [`spike-runner.yml`](../../.github/workflows/spike-runner.yml) and to `.github/actionlint.yaml` on a branch, and run that workflow from it. A label nobody serves waits with no error.
3. **Add the fleet to [`ci/runner-policy.yaml`](../../ci/runner-policy.yaml):** its labels under `fleets`, and the group GitHub reports for its jobs under `runner_groups`. The old entry was:

   ```yaml
   fleets:
     incredibuild:
       linux: incredibuild-ubuntu-2404
       windows: incredibuild-windows-2022
   runner_groups:
     incredibuild: incredibuild
   ```

4. **Give it limits in [`ci/queue-time.yaml`](../../ci/queue-time.yaml),** each with its reason. The check refuses to run without them. Incredibuild's were 10 minutes on Linux and on Windows.
5. **Put its labels in [`.github/actionlint.yaml`](../../.github/actionlint.yaml),** exactly the ones in the policy.
6. **Measure before moving anything:** run [`runner-edge.yml`](../../.github/workflows/runner-edge.yml), which reads the fleets from the policy, then `plat bench ci`. `plat` knows Incredibuild's runner group and labels; another vendor's need a line in `platform/cli/src/plat/bench.py`.
7. **Move one class** by changing its line under `classes`, and update the tests that hold the repository to ADR 0184, in `ci/test-resolve-runners.sh`: part 3, and for Incredibuild itself part 2's "no workflow asks for an incredibuild-* label". `docker`, `tf-plan` and `gate` stay in `github_only`.
8. **Run the `runner policy` workflow** and check that its `verify` job shows the class in the vendor's runner group.

The change that removed the fleet is the best list of the places to touch: `git log --oneline -- docs/legacy/incredibuild-runners.md` finds it.
