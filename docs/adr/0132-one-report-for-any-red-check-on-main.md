# 0132. One report for any red check on main, and a dropped macOS leg isn't a failure

- **Status:** accepted; supersedes part of ADR 0103 and part of ADR 0120 (their report job, which covered `native` and `e2e-fake` only); adds to ADR 0043 (`ci-ok`'s verdict on `main` for a dropped macOS leg)
- **Date:** 2026-12-08
- **Deciders:** platform owner

## Context

- **`main` was often red, and mostly not for a failure.** Of the last 100 push runs of `ci` on `main` (2026-11-27 to 2026-12-08), 18 had a red attempt (#306):
  - **12 only because GitHub dropped a macOS leg:** the job was cancelled about 15 minutes after it was created, never having had a runner (`runner_id` 0, no runner name, no steps), on a `macos-*` label. The job timeouts are 30 minutes, so the cancel is GitHub's. `ci-ok` saw the check as `abandoned` and failed;
  - **6 were real failures:** `e2e-fake` on Windows twice (#275 and #287, fixed by #277, #311 and #317), `deploy` once (#282 changed `apps/game/Dockerfile`, which the render test reads, but the `deploy` check didn't cover that path, so the pull request merged green), `native` on macOS once (a GoogleTest download, fixed by #211), and `lint` twice (`mise install`, fixed by #112);
  - in the last 30 runs: 6 red, 3 of them drops only, 2 `e2e-fake` on Windows, 1 `deploy`.
- **The report job saw only part of that.** ADR 0103's job, widened by ADR 0120 to `report-on-main`, opened an issue for `native` or `e2e-fake` only, and only when the check's result was `failure` or `cancelled`. A dropped leg makes the check `abandoned`, so drops opened nothing; and `deploy` and `lint` had no report at all. Of the 6 real failures, 2 got an issue. The other red runs were just red, and a red `main` that nobody explains is a red `main` that people stop reading.

## Decision

**A red `main` means a check failed, and it always gets one report: a dropped macOS leg doesn't fail `main`'s `ci-ok`, and any other red job is reported in one issue.**

- **A dropped macOS leg isn't a failure on `main`:** before `ci-ok` decides, a step reads the run's jobs and lists the checks whose jobs have all finished and whose only red legs are drops: cancelled, on a `macos-*` label, no runner, no steps. Each drop is also a warning on the run page. `ci-ok` passes such a check when its result is `cancelled` or `abandoned`. That holds on pushes and manual runs only, the runs with a macOS leg; on any other event the list is ignored. Any other red leg of the same check still fails it, a leg that got a runner and was then cancelled isn't a drop, and in a run that was cancelled the list isn't made (its cancelled legs aren't GitHub's drops).
  - The next push to `main` builds macOS again. A macOS label that stops working altogether shows in the weekly `runner policy` run, which fails when no probe on a label gets a runner (when GitHub starts the run: its schedule drops runs, ADR 0118).
- **The report:** a job `report-on-main` runs after `ci-ok`, on a push to `main`, when `ci-ok` failed and the run wasn't cancelled. `ci/report-on-main.sh` reads the run's jobs (`ci/run-jobs.sh`) and writes one comment: every red job with its conclusion and failed steps, the commit, and the run attempt's link, and the dropped macOS legs apart, as not counted. `ci-ok` itself is listed only when it is the only red job.
  - **One issue at a time,** titled `ci: a check failed on main`: the report comments on the oldest open issue with exactly that title that GitHub Actions opened, or opens it. An issue anyone else opens with that title is ignored. Closing the issue once `main` is green is the person's part; the next red run opens a new one.
  - **Permissions:** `contents: read` (a sparse checkout of `ci/`), `actions: read` (the run's jobs) and `issues: write`, on the `gate` class, which never leaves GitHub-hosted runners. The job runs on `main` only, so it runs only scripts that were reviewed and merged (`ci/test-write-jobs.sh`).

## Alternatives considered

| Option | Why not |
|---|---|
| A report job per check, like ADR 0103's | Every new check would need one, and a run with three red checks would open three issues |
| An issue per red run | A day with a broken `main` would open one per push; one open issue with a comment per run keeps the history in one place |
| Keep failing `ci-ok` on a drop, and report it | `main` would stay red for something nobody can fix, and the reports would be mostly noise, as 12 of 18 red runs were |
| Re-run a dropped leg automatically | A re-run needs `actions: write`, and a pool that's out of macOS runners usually drops the re-run too |
| Drop macOS from `main` too | `main` is the only place `clang` and WebKit on macOS run (ADRs 0103, 0120) |

## Consequences

- **Positive:** a red `main` always has an issue that names the jobs and the run; a dropped macOS leg leaves `main` green; a check without a report of its own (`deploy`, `lint`, any new one) is reported like the rest.
- **Negative:**
  - a macOS leg that's dropped on every push leaves `main` green while macOS isn't tested; the drops show as warnings on the run page, and the weekly `runner policy` run is the backstop, when GitHub starts it;
  - when the runner resolver (`runners`) fails, the report has no runner label and doesn't run either; `ci-ok` is red and the run's page says why;
  - the issue stays open until a person closes it, so a second, unrelated failure comments on the same issue.
- **The one cause of ours still open is fixed with it:** `deploy` now covers `apps/game/Dockerfile`, and `ci/test-changed-checks.sh` fails for any file `deploy/test/` reads that `deploy`'s paths don't cover.
