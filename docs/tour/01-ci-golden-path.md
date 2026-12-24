# CI golden path

One workflow checks every change, builds the images, and ends in one check, `ci-ok`.

![CI, runners and agents, end to end](../diagrams/ci-end-to-end.svg)

## What it is

[`ci.yml`](../../.github/workflows/ci.yml) runs on pull requests, the merge queue, pushes to `main`, and by hand on `main`. In order:

1. **Resolve runners.** [`_runners.yml`](../../.github/workflows/_runners.yml) picks a runner for each job class ([CI runners](02-ci-runners.md)).
2. **Pick the checks.** [`ci/checks.yaml`](../../ci/checks.yaml) maps each check to the paths it covers. Lint (`make check`) always runs. A change to the CI wiring, the tool pins or the Makefile runs every check.
3. **Run them.** Each check is a `make` target, run through a reusable workflow with the versions in `.mise.toml`.
4. **Build images.** [`_build-service.yml`](../../.github/workflows/_build-service.yml) builds, scans and pushes each changed service. The build job can't write anything. The push job writes to GitHub's container registry with its own token. Trivy fails the build on a HIGH or CRITICAL vulnerability with a fix, or on a secret.
5. **Deliver.** A pull request that changes what a preview runs gets one. A `main` build that pushed images opens a promotion pull request.
6. **Decide.** `ci-ok` waits for every job and is the check to require.

Other reusable workflows: [`_make.yml`](../../.github/workflows/_make.yml), [`_build-native.yml`](../../.github/workflows/_build-native.yml) (C++ per OS) and [`_tf-plan.yml`](../../.github/workflows/_tf-plan.yml) (plan and cost comment on infrastructure changes, only while AWS is switched on; `make infra` checks the code either way). A new service reuses them: `plat new-service` adds its check, and its image and deployment are found by its folders.

## Why

| Decision | ADR |
|---|---|
| Pick checks by path, and sum them up in `ci-ok`. A skipped job counts as passed on GitHub, so one check must know what was needed. | [0043](../adr/0043-pull-request-checks-by-path-with-ci-ok.md) |
| CI installs the same tool pins as a laptop, without mise's `[env]` and without the Actions cache | [0044](../adr/0044-ci-tools-from-mise-without-its-env.md) |
| Every tool download is locked in `mise.lock` (URL and checksum per platform), and CI installs only from it: a replaced release file or a tool missing from the lock fails the job | [0164](../adr/0164-ci-installs-tools-only-from-mise-lock.md) |
| Separate build and push jobs, so nothing a build runs can push an image | [0061](../adr/0061-ci-builds-scans-and-pushes-the-images.md) |
| A Terraform plan and cost estimate on infrastructure pull requests, from a read-only role | [0062](../adr/0062-terraform-plans-and-infracost-on-pull-requests.md), [0186](../adr/0186-aws-on-demand-at-zero-when-off.md) |
| Dependency updates from Renovate, never younger than 7 days | [0063](../adr/0063-dependency-updates-with-renovate.md) |
| Services found by their folders | [0102](../adr/0102-new-services-from-one-template-found-by-their-folders.md) |
| macOS tests in a workflow of their own, twice a week, not on pull requests or `main` | [0191](../adr/0191-macos-tests-in-their-own-workflow-twice-a-week.md), [0103](../adr/0103-macos-builds-on-main-not-on-pull-requests.md) |
| One issue for any red check on `main` | [0132](../adr/0132-one-report-for-any-red-check-on-main.md) |
| Integration suites fail in CI without their service, and deadline tests don't race a clock | [0133](../adr/0133-integration-tests-fail-in-ci-without-their-service.md) |
| Each app's unit tests keep their coverage at or above a floor, kept in `ci/` | [0138](../adr/0138-a-unit-test-coverage-floor-per-app.md) |

## How it fails

`ci-ok` fails closed: a failed or cancelled job, a chosen check that was skipped, or a check it doesn't wait for all fail it.

| Symptom | Runbook |
|---|---|
| `ci-ok` is red, or a check that was needed didn't run | [ci-checks: what it means](../runbooks/ci-checks.md#what-it-means), [fix](../runbooks/ci-checks.md#fix) |
| A tool download fails. A failed install is retried; a failed checksum or signature never is. | [ci-checks: what it means](../runbooks/ci-checks.md#what-it-means) |
| The image scan fails, or a tag already holds other content | [ci-checks: what it means](../runbooks/ci-checks.md#what-it-means) |
| A job can't take its AWS role | [github-oidc: what it means](../runbooks/github-oidc.md#what-it-means) |
| A `heavy-build` job stays queued | [ci-runner-fallback](../runbooks/ci-runner-fallback.md#what-it-means) |
| `main` is red: the issue `ci: a check failed on main` names the failed jobs and the run | [ci-checks: on main](../runbooks/ci-checks.md#on-main) |
| An app's check fails with `unit-test coverage is N%, below its floor` | [ci-checks: fix](../runbooks/ci-checks.md#fix) |

Limits:
- A pull request runs its own version of `ci.yml` and `ci/`. Code owners are requested on those paths, but approval isn't enforced yet ([CLAUDE.md → Review](../../CLAUDE.md#review)). A job that a pull request can run with a GitHub write token may only run scripts from reviewed commits ([test](../../ci/test-write-jobs.sh)).
- The path map is kept by hand. Every push to `main` runs every check, so a missing path shows up there, as an issue. For the files the render tests read, a test catches it first.

## Proof

- **The picker, `ci-ok` and the report on `main` have their own tests,** run by `make check` ([`ci/test-changed-checks.sh`](../../ci/test-changed-checks.sh), [`ci/test-ci-ok.sh`](../../ci/test-ci-ok.sh), [`ci/test-report-on-main.sh`](../../ci/test-report-on-main.sh)).
- **Red runs on `main`, 2026-11-27 to 2026-12-08:** 18 of 100 push runs had a red attempt; 12 of them only because GitHub dropped a macOS job. From 2026-12-14 to 12-23 it was 16 of 40, against 1 real failure, so macOS left `ci` ([ADR 0191](../adr/0191-macos-tests-in-their-own-workflow-twice-a-week.md)).
- **Speed, one pull request at a time:** the 31 pull request runs from 2026-11-27 to 2026-12-01 had a median of 12 jobs (max 25). From run created to `ci-ok`: median 2.6 min, p95 14.7 min ([baseline](../benchmarks/parallel-agents.md#baseline-one-pull-request-at-a-time-today), [rows](../benchmarks/data/ci-pr-baseline.csv)). macOS still ran on pull requests then.
- **Under load:** what 5 and 10 pull requests at once do is on [Many agents](09-many-agents.md).
