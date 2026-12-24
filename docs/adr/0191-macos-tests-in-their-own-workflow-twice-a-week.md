# 0191. The macOS tests run in a workflow of their own, twice a week, and not on every push to main

- **Status:** accepted; supersedes part of ADR 0103 (the macOS build on every push to `main`), part of ADR 0120 (its macOS browser tests there) and part of ADR 0132 (`ci-ok` passing over a dropped macOS leg)
- **Date:** 2026-12-24
- **Deciders:** platform owner

## Context

- **GitHub's macOS pool drops jobs:** it queues one for 15 minutes, then cancels it without ever giving it a runner (ADR 0103). ADR 0132 made `ci-ok` pass over such a drop.
- **That didn't make `main` green.** GitHub decides a run's result from all its jobs, not from `ci-ok`: one cancelled job and the run, the commit's mark and the branch's badge are red.
- **It got worse.** Of the last 40 push runs of `ci` on `main` (2026-12-14 to 12-23), 16 were red only because of a dropped macOS job, and 1 for a real failure. From 12-22 on it was 12 of 15: 17 of their 30 macOS jobs never got a runner. A `main` that's red most of the time hides the day it's red for a reason.
- What macOS adds is narrow: `clang` for the C++ code and WebKit on macOS for the web UI. The servers run Linux.

## Decision

**`ci` runs nothing on macOS. A workflow of its own, `macos.yml`, runs the C++ tests (`native`) and the browser tests against the fake game (`e2e-fake`) there, on Mondays and Thursdays and by hand.**

- It calls the same reusable workflows as `ci` (`_build-native.yml`, `_e2e-fake.yml`), on the runner the policy names.
- **A failure is still reported:** on `main`, whenever one of the two didn't pass, `ci/report-on-main.sh` reads the run's jobs and comments on ADR 0132's issue, or opens it. A run where GitHub only dropped jobs reports nothing, and the next run tries again.
- **`ci-ok` loses its exception:** a check that was cancelled or abandoned fails on every event. It no longer reads the run's jobs, so it needs no `actions: read`.
- **After a change to `native/` or to what a browser sees,** run it by hand, on the branch or on `main`.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep macOS on `main`, and only ignore its colour | People and tools read the run's own result (the commit's mark, the badge, mail), and GitHub has no way to leave a job out of it |
| Retry a dropped job | It waits in the same short pool, and needs `actions: write` |
| Every night | A drop makes the scheduled run red and mails its author; the C++ code changes rarely, and twice a week finds a break within days |
| Drop macOS | The command-line tool ships for macOS, and Safari's engine differs per OS |
| Rent a Mac | It costs money every month, for two short jobs a week |

## Consequences

- **Good:** a red `main` means something failed, for a person and for the page. A push to `main` no longer waits up to 15 minutes for a Mac.
- **Bad / risks:**
  - a change that breaks only macOS shows up to four days later, or longer when GitHub drops the job or skips the schedule (ADR 0118), and the fix is a second pull request;
  - the `macos` workflow's own runs are red when GitHub drops a job. Its page says which: a job without a single step.
- **Follow-ups:** none.

## How we'll know it was right

`main`'s runs are green unless the issue `ci: a check failed on main` says why. If the macOS workflow gets a runner in fewer than half its runs for a month, macOS isn't tested in practice, and this is worth another look.
