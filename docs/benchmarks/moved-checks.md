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
5. **GitHub's Windows runner needed two changes.** 2 of its first 6 `e2e-fake` runs failed in the first tests after Firefox started. The next section says why. No Windows run on Incredibuild in these samples failed.

## Why the browser tests stalled on GitHub's Windows runner

Both failures looked the same: for some seconds every step of the page took far longer than usual, with the processor nearly idle. Four sets of runs on 2026-12-22 (72 jobs, [rows](data/windows-disk-2026-12-22.csv)) measured the disks and then kept `C:` busy on purpose. "Steps" is the median time a later test spent on typing and clicking.

| `C:` | Temporary files on | Rounds | Failed | Steps |
|---|---|---|---|---|
| no added load | `C:` | 8 s | 1 of 9 | 0.6 s |
| no added load | `D:` | 8 s | 0 of 9 | 0.7 s |
| some load, uneven | `C:` | 8 s | 0 of 6 | 0.7 s |
| some load, uneven | `D:` | 8 s | 0 of 6 | 0.5 s |
| some load, uneven | `D:` | 5 s | 4 of 6 | 0.5 s |
| overloaded (36–59 requests waiting) | `C:` | 8 s | 4 of 9 | 2.2 s |
| overloaded | `D:` | 8 s | 3 of 18 | 0.7 s |
| overloaded, each browser opened once before the suite | `D:` | 8 s | 2 of 9 | 0.7 s |

- **The disk was the limit.** In the one failure with no added load, `C:` had up to 22 requests waiting, against 7 to 14 in the eight runs that passed. Windows' own servicing had started in the same seconds as Firefox.
- **The browsers' profiles moved to `D:`,** the job's disk. That takes about 95 MB of writes off `C:` while Firefox starts, and later tests no longer notice a busy `C:`. Firefox still loads system files from there, so the first tests can stall when it's overloaded.
- **8-second rounds are needed too.** With 5 seconds, 4 of 6 runs failed under a load that 8-second rounds passed 12 times out of 12.
- **Opening the browsers once before the suite** made no clear difference, so it isn't done.

**With both settings the whole check then ran 18 times** on that runner, with no added load (run 51091137903). Firefox's tests passed in all 18. One run failed on something else: WebKit's pages stopped drawing during one test ([runbook](../runbooks/e2e.md#what-it-means)).

## Limits

- **The GitHub sample is small,** one afternoon and one pull request. Two of its jobs failed and aren't in the medians: the Windows one above, and an `e2e` whose image build asked for a BusyBox package Alpine had withdrawn.
- **The tests differ a little between the samples:** the suite was 96 tests on 2026-12-22, and changes merged between the samples.
- **The Windows runs on GitHub mix 5-second and 8-second rounds,** and all had their temporary files on `C:`.
- **These aren't the numbers of 2026-12-03** in [the browser tests' page](e2e-runners.md): the suite has grown about fourfold since.
