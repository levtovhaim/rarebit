# The checks that moved off Incredibuild, before and after

Three checks ran on Incredibuild's hosted runners until 2026-12-22: `validator`, `e2e`, and `e2e-fake` on Linux and Windows. This page has their times there and on the GitHub-hosted runners they moved to ([ADR 0184](../adr/0184-every-ci-job-on-github-hosted-runners.md)). How the old setup worked: [the legacy page](../legacy/incredibuild-runners.md).

## Method

- **The jobs:** every finished job of these checks in `ci.yml`'s runs, timed from the Actions API. Wait is created to started, run is started to completed, total is both.
- **Three samples:**
  - **Ordinary days:** pull request runs created 2026-12-10 to 12-12, on Incredibuild.
  - **A busy day:** 2026-12-14 08:06 to 12-15 07:35 UTC, on Incredibuild, with many pull requests at once.
  - **GitHub-hosted:** the first runs of the pull request that made the move, 2026-12-22 12:56 to 14:06 UTC.
- **Medians and p95** are nearest rank, over jobs that passed. Rows: [`data/moved-checks-2026-12.csv`](data/moved-checks-2026-12.csv).

## Results

Wait / run / total, medians in seconds, with the number of jobs.

| Check | Incredibuild, ordinary days | Incredibuild, a busy day | GitHub-hosted |
|---|---|---|---|
| `validator` | 12 / 43 / **54** (18) | 183 / 46 / **228** (59) | 2 / 119 / **125** (4) |
| `e2e` | 12 / 235 / **249** (24) | 116 / 247 / **361** (57) | 2 / 419 / **426** (3) |
| `e2e-fake`, Linux | 13 / 200 / **214** (23) | 78 / 208 / **287** (60) | 4 / 367 / **389** (4) |
| `e2e-fake`, Windows | 27 / 295 / **325** (23) | 79 / 302 / **391** (60) | 3 / 386 / **397** (4) |

The wait at p95:

| Check | Incredibuild, ordinary days | Incredibuild, a busy day | GitHub-hosted, longest |
|---|---|---|---|
| `validator` | 498 | 946 | 6 |
| `e2e` | 395 | 1,448 | 8 |
| `e2e-fake`, Linux | 181 | 862 | 34 |
| `e2e-fake`, Windows | 80 | 517 | 26 |

## What they say

1. **On an ordinary day, Incredibuild finished every one of these checks sooner.** Moving costs about 71 s on `validator`, and 3.0 minutes on `e2e`, 2.9 on `e2e-fake` on Linux and 1.2 on Windows. They run at the same time, so a pull request waits for the slowest one.
2. **On the busy day the wait took part of that back.** `validator` took longer there than it does here. `e2e` was still about a minute quicker in the median, but one job in twenty waited 24 minutes or more. GitHub's Linux and Windows jobs waited 2 s in the median and 9–10 s at p95, over 11 days in December ([ADR 0167](../adr/0167-ci-queue-time-check-per-runner-label.md)).
3. **A pull request waits longest for the browser tests now.** They were already the longest checks; the difference shows there first.
4. **`validator`'s speed was partly a shared cache** of Go packages and test results ([lifecycle, finding 8](ci-runner-lifecycle.md#the-machine)). GitHub's runners start with empty caches (ADR 0044).
5. **GitHub's Windows runner needed longer rounds.** One of its first three `e2e-fake` runs failed: a 5-second round ended while Firefox was still starting up. The fake game plays 8-second rounds there since, and the check has passed ([runbook](../runbooks/e2e.md), "Slow machine"). No Windows run on Incredibuild in these samples failed.

## Limits

- **The GitHub sample is small,** one afternoon and one pull request. Two of its jobs failed and aren't in the medians: the Windows one above, and an `e2e` whose image build asked for a BusyBox package Alpine had withdrawn.
- **The tests differ a little between the samples:** the suite was 96 tests on 2026-12-22, and changes merged between the samples.
- **The Windows runs on GitHub mix 5-second and 8-second rounds.**
- **These aren't the numbers of 2026-12-03** in [the browser tests' page](e2e-runners.md): the suite has grown about fourfold since.
