# 0167. An hourly CI queue-time check, per runner label, with one issue

- **Status:** accepted
- **Date:** 2026-12-14
- **Deciders:** platform owner

## Context

- **Nothing tells us when a runner fleet stops taking jobs.** The fallback runbook (`docs/runbooks/ci-runner-fallback.md`) has a switch, `RUNNER_FLEET=github`, but no alert: a vendor outage shows up as pull requests that stay yellow until someone looks, or on Monday, when the weekly `runner policy` run's `verify` job fails (ADR 0005, ADR 0067). GitHub's schedule also drops runs (ADR 0118), so Monday's canary may not come.
- **Start-up is the vendor fleet's cost.** A Linux check goes to Incredibuild only when its work is past the break-even, about 90 s of queue (ADR 0104). A queue that grows past that makes the fleet slower than GitHub-hosted runners, without anything failing.
- **What the queue has looked like.** Every job of 2026-12-02 05:07Z to 2026-12-13 00:29Z (738 runs, 13,100 jobs), read from the jobs API (`created_at` → `started_at`, as `plat bench ci` measures it, ADR 0065):

  | Runner label | Jobs that ran | Median | p95 | Longest | Dropped without a runner |
  |---|---|---|---|---|---|
  | `ubuntu-24.04` | 7,408 | 2 s | 10 s | 94 s | 28 |
  | `windows-2022` | 277 | 2 s | 9 s | 25 s | 0 |
  | `macos-26` | 322 | 4 s | 605 s | 1,896 s | 39 |
  | `incredibuild-ubuntu-2404` | 802 | 13 s | 397 s | 2,467 s | 0 |
  | `incredibuild-windows-2022` | 238 | 28 s | 323 s | 1,392 s | 0 |

  The longest Incredibuild Linux wait (41 min, 2026-12-02 17:43Z) was during GitHub's Actions outage of that afternoon, not the vendor's. The probes of labels nobody serves (`incredibuild-macos-*`, #271) only ever had jobs that never got a runner.

## Decision

**A scheduled workflow, `runner queue time` (`.github/workflows/queue-time.yml`), reads every CI job of the last hours each hour, judges each runner label against its limit in `ci/queue-time.yaml`, and keeps one issue up to date. It never switches `RUNNER_FLEET`: the runbook stays a person's decision.**

- **What's measured:** a job's queue time is `created_at` → `started_at`; a job still queued counts with its wait so far. The jobs are those of every run created in the window (6 hours), plus every run still queued or in progress, whatever its age, every attempt (`filter=all`). Each job is taken as it stood at the time of the check, so a verdict depends on that time alone.
- **A bounded read:** a run waiting for a maintainer's approval (a fork's pull request) has no jobs, and anyone can make one, so it isn't read. At most `max_runs` runs (300) are read, one call each: the runs still queued or in progress first, then the newest of the window; the report says how many it left out. The API calls GITHUB_TOKEN may make, 1,000 an hour, are the repository's, shared by every workflow.
- **Per runner label, not per class:** a label is one pool, and the classes the policy sends to it share its queue. The report names the classes on each label. A label outside the policy (a probe, a spike) gets its fleet from its runner group or its name, and its fleet and OS's limit when there is one.
- **Two findings:**
  - **over:** a label's p95 (nearest rank, so a value that was measured; for fewer than 20 jobs, the longest) is past its fleet and OS's limit, judged only over 5 jobs or more;
  - **stuck:** a job has been queued 30 minutes, and no job on its label has started since it was queued. That's `runner-policy.yml`'s verify rule (ADR 0067), for any job: the label isn't served at all.
- **Not counted:** a job that never got a runner (GitHub dropped it, or its run was cancelled while it waited) has no queue time; the report shows each label's count apart. A skipped job never asked for a runner, and a job held for its environment's approval isn't waiting for one.
- **The limits, and why, in `ci/queue-time.yaml`** (the reason sits next to each value), from the 11 days above, read the way the check reads them (an hourly 6-hour window):
  - GitHub-hosted Linux and Windows: **5 minutes.** Their worst 6-hour p95 was 43 s and 25 s; a burst of 10 pull requests waited 88 s at most (`docs/benchmarks/parallel-agents.md`).
  - GitHub-hosted macOS: **15 minutes.** Its p95 passed 10 minutes in 5 stretches of the 11 days, 15 minutes in 1; macOS builds run on `main` only (ADR 0103).
  - Incredibuild Linux and Windows: **10 minutes,** past ADR 0104's break-even and the `verify` job's 10-minute rule. In the 11 days, 4 stretches on Linux (one was GitHub's outage) and 3 on Windows (one was 2026-12-03's 16-minute starts).
  - stuck after **30 minutes:** past the longest start on a working fleet (Incredibuild Windows, 23 minutes), and about when GitHub drops macOS jobs (15 to 45 minutes).
  - A limit is required for every fleet and OS the policy has a runner for; the check refuses to run without one, so a label added to the policy can't go unjudged.
- **One issue, like ADR 0132's:** `ci: runner queue time over its limit`, opened by GitHub Actions when something is found and no such issue is open; otherwise the run comments on the oldest open one, only when its findings differ from the last report's (a marker line, read from the issue and from GitHub Actions' own comments only, one token per finding so no label can pass for two), and once when every label is back under its limit. Closing the issue is a person's. Every finding is also a warning on the run (the first 20).
- **A bounded report:** whatever the API returns, the report stays far under an issue body's 65,536 characters: at most 50 label rows (those with a finding first), 20 stuck jobs and 50 findings in the marker, each with a count of the rest; every name from the API is cut to 120 characters, with no control character, backtick or pipe.
- **Where it runs:** on the `gate` class, which never leaves GitHub-hosted runners, so the check that tells a fleet is down never waits in that fleet's queue, whatever `RUNNER_FLEET` says. Only `main`'s code writes the issue (`contents: read`, `actions: read`, `issues: write`; `ci/test-write-jobs.sh` checks it). A pull request that changes the check, a run on any other branch and a manual run with `dry-run` print the same report with no issues permission.
- **Cost:** about 140 API calls an hour on the busiest 6 hours seen (129 runs), and at most about 310 (300 runs and their listings) of the repository's 1,000; one short GitHub-hosted job an hour.

## Alternatives considered

| Option | Why not |
|---|---|
| Per job class, not per label | Classes on one label share its runners; a class-level p95 splits one pool's queue, and judges `validator` and `e2e` apart when they wait in the same line |
| Run it on `light` | `RUNNER_FLEET=incredibuild` would move it into the queue it watches; a check that can't start when the vendor is down reports nothing |
| Switch `RUNNER_FLEET` automatically | A repository variable needs a token with variables write, which a scheduled job shouldn't hold; and a slow hour shouldn't move every check off a fleet. The runbook keeps it a person's decision |
| The `workflow_job` webhook, timed as it happens | Needs a service to receive it, always up; an hour's delay is enough for a decision a person makes |
| A Prometheus alert on a CI dashboard | Nothing exports CI metrics yet, and prod, where Prometheus runs, is down most of the day. Issues are where CI reports already go (ADR 0132) |
| The mean, or the longest wait | A mean hides a slow tail; the longest fires on one slow start. The p95 over at least 5 jobs is the tail without the single outlier |
| One issue per finding | An outage would open one an hour; one issue with comments only when the findings change keeps the history in one place |

## Consequences

- **Positive:** a fleet that stops taking jobs, or slows past its limit, opens an issue within about an hour of its jobs waiting, while the runbook's switch can still help; the report says which classes are behind it. The limits and their reasons are in one reviewed file.
- **Negative:**
  - GitHub's schedule starts runs late or drops them (ADR 0118); a missed hour is covered by the next run's window, but a long gap in the schedule is a gap in the check;
  - a probe left queued on a label nobody serves (like #271's) is reported as stuck until it's cancelled: that is the check working, and the report names its run;
  - a slow day on GitHub's own pool (macOS above all) is a finding too, though switching fleets wouldn't help; the runbook says so;
  - the limits come from 11 days of one repository's jobs; revisit them when the fleets or the load change;
  - a run that fails (the API down, or the repository's rate limit spent by others) opens no issue: it shows only as a red scheduled run, and GitHub's notice of a failed scheduled run. The next hour reads the same window again;
  - past `max_runs` runs in 6 hours, the oldest runs of the window aren't read, and their jobs don't count; the report says how many;
  - `yq` and `jq` are the runner image's, as for the runner resolver (`_runners.yml`); the check refuses a `yq` that isn't v4, and a changed `jq` shows as a failed run, not a silent pass.
