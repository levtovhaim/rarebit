# Runbook: ci-ok fails, or a check didn't run

- **Alert(s):** none; a failed `ci-ok` on a pull request (`.github/workflows/ci.yml`). Once the `main` ruleset requires it, the merge is blocked too. On `main`, the issue `ci: a check failed on main` (ADR 0132).
- **Service:** CI: the pull request checks (ADR 0043), run with the `.mise.toml` pins (ADR 0044), installed from `mise.lock` (ADR 0164)
- **Severity:** ticket (merges wait; running environments aren't touched)
- **Last fired on purpose:** not yet; the first deliberate failure is recorded here with its run.

`ci-ok` waits for every other job in the `ci` workflow and passes only when:
- the resolver (`runners`), `pick the checks`, `gate scripts on the runner image` and `lint` succeeded;
- each check that `pick the checks` chose succeeded (outside a pull request, every check);
- each check it didn't choose was skipped, or passed.

The `ci-ok` job's summary has a table with every job's result and verdict, and the summary of `pick the checks` shows which checks ran and why.

## What it means

| Symptom | What's wrong |
|---|---|
| `ci-ok` fails, and a row in its table says `no` | That job failed or was cancelled, or a check was chosen but skipped because a job it needs failed. Open that job |
| `ci-ok` fails with an error evaluating `runs-on`, and its steps never ran | The resolver failed, so there's no runner label: `docs/runbooks/ci-runner-fallback.md` |
| A row says "ci-ok doesn't wait for this check" | A check in `ci/checks.yaml` (or one the picker chose) has no job in `ci-ok`'s `needs`. Fix `ci.yml` |
| `pick the checks` fails with `HEAD isn't GitHub's merge commit` | The pull request's checkout isn't GitHub's merge commit, so its changes are unknown. Usually a pull request with merge conflicts has no merge commit at all and no run; anything else is unexpected |
| `pick the checks` fails with `run ci by hand on main only` | Someone ran the workflow by hand on another branch. A pull request's own run checks its branch |
| `pick the checks` fails with `changed-checks: …` | `ci/checks.yaml` is malformed (the message says how), or the base commit is missing |
| A check didn't run, but the change needed it | The change touched a path no check covers in `ci/checks.yaml` |
| `make` fails with `command not found`, or a tool runs at a version `.mise.toml` doesn't pin | A tool the target needs isn't in that job's `tools` list in `ci.yml`. When the runner image has its own copy (CMake, Ninja, Node.js, Python, jq, yq), that copy runs instead; the `Install the tools` step lists what mise installed |
| `Install mise` fails with `FAILED` from `sha256sum` | The downloaded mise isn't the release the hash in `.github/actions/mise-tools/action.yml` names. Don't change the hash to make it pass: compare it with the release's `SHASUMS256.txt` first. A mismatch with the release itself is a supply-chain incident |
| `Install mise` or `Install the tools` fails on a download | GitHub's API limit (the install uses the run's token), or a download host is down. The message names the tool |
| The run shows `mise install (try 1 of 3)` warnings, and the job passed | A download failed once and a later try installed it (`.github/actions/mise-tools/install-tools.sh`). Nothing to do; a tool that warns on most runs needs an issue |
| `Install the tools` fails with `a download failed its checksum or signature check` | The download isn't what `mise.lock`'s checksum, the release's checksum or its signature says, so it isn't tried again. Don't change the lock to make it pass: treat it like a wrong mise hash (above). A release whose files changed after the lock was made is exactly what the lock is there to catch (ADR 0164) |
| `Install the tools` fails with `no mise.lock` | A sparse checkout without `mise.lock`: add it to the job's `sparse-checkout` list next to `.mise.toml` |
| `Install the tools` fails with `mise reads config here other than .mise.toml` | The checkout has another mise config file, which the message names: a committed `mise.local.toml`, a `mise.<env>.toml` (through `MISE_ENV` or `.miserc.toml`), `.tool-versions` or `.config/mise.toml`. Each pins tools around `mise.lock`, with a lock of its own if it likes. Remove it from the pull request; a tool change belongs in `.mise.toml` and `mise.lock` (ADR 0164) |
| `Install the tools` fails with `mise.lock (or its sidecar under .mise/locks) has no entry for a tool on this platform` | A pull request changed a version in `.mise.toml` (or added a tool) without regenerating the lock, or left out a pipx tool's sidecar folder under `.mise/locks/`: `mise lock <tool>` and commit `mise.lock` and `.mise/` (`.claude/skills/dependency-versioning`). Every install in CI takes its URL and checksum from the lock (`MISE_LOCKED=1`), and never resolves one fresh |
| `Install the tools` fails with `mise install changed mise.lock` | The install wrote to the lock, so the lock didn't pin what was installed as it stood: usually a lock made by a different mise version, or a hand edit. Run `mise lock` with the mise version in `.github/actions/mise-tools/action.yml`, check `git diff mise.lock` changes no checksum you didn't mean to, and commit it |
| `Install the tools` fails with `a pipx tool's locked Python package has no wheel for this platform` | CI installs pipx tools with `UV_NO_BUILD=1`, so a package (in the tool's sidecar under `.mise/locks/`) with only a source distribution for this platform fails instead of being built. The warning names the package. Pick a version of the tool whose packages all have wheels for the five platforms `mise.lock` holds, and `mise lock` it; don't drop the setting |
| `check-added-large-files` fails | A file over 500 KB. It checks every tracked file (`--enforce-all`), not only new ones. A word list that grew past it: split it or ask in the pull request. Anything else large (a build output, an archive) doesn't belong in git |
| `no file is marked for Git LFS` fails | A `.gitattributes` sets `filter=lfs`. The repository uses no LFS, and the size check skips such files: remove the line |
| `Install the tools` fails with `mise install failed 3 times in a row` | The same tool failed every try, so it isn't a one-off: read its warnings. Re-run the failed jobs once, then open an issue with the warnings |
| `gate scripts on the runner image` fails, but `make check` passes locally | The runner image's `yq` or `jq` changed behavior. The job's log prints both versions |
| The tflint hook fails with `tflint-ruleset-aws is not on PATH`, or tflint with `Plugin "aws" not found` | The ruleset is installed with the job's other tools: `github:terraform-linters/tflint-ruleset-aws` must be in the lint job's `tools` (`ci.yml`), next to `tflint`. Locally: `mise install` (ADR 0180) |
| The pull request shows no `ci-ok` at all, or the run shows a startup failure | GitHub refused the workflow before any job ran: a YAML error, an action the repository's Actions policy doesn't allow, or a reusable workflow that doesn't exist. The run's page names it. Until #69 requires `ci-ok`, nothing blocks the merge, so don't merge without it |
| `image <service>` fails at `Scan` | Trivy found a secret in the image (remove it, and rotate it), or a HIGH or CRITICAL vulnerability with a fix: update the base image or the package (`.claude/skills/dependency-versioning`). If no base you can pin has the fix yet and the finding can't be reached in the image, a person may accept that one CVE for at most two weeks: a line in `.trivyignore` with an `exp:` date, its reason next to it and a tracking issue (ADR 0146); remove the line in the pull request that pins the fixed base. Never lower the severity or skip the scan |
| `push <service>` fails with `exists with other content` | The tag already holds other bytes: an earlier build of the same commit (a re-run of `image`, not of `push`), or an image someone else pushed. A tag is never trusted for existing (ADRs 0061, 0185): push a new commit, and if you didn't push the other image, find out who did ([images.md](images.md#a-tag-that-moved)) |
| `push <service>` fails with `the image artifact is not the file the build job saved` (or `the build job gave no hash`) | Another job of the run replaced the `image-<service>` artifact, or the build job was cut off before its output. Every job in a run holds the run's artifact token, so push loads only the file whose sha256 `image <service>` gave. Don't re-run the push alone: read which jobs ran in that run, and on which runners (`gh api repos/<repo>/actions/runs/<id>/jobs`); if one ran outside the `GitHub Actions` runner group, treat it as a compromise of that runner (runbook ci-runner-fallback.md → Fix) before anything else. Otherwise re-run all jobs |
| `Take the … role` fails with `Not authorized to perform sts:AssumeRoleWithWebIdentity` | The token's claims, printed just before, don't match the role's trust (`infra/modules/github-oidc`): compare `sub` with the trusted one (`docs/runbooks/github-oidc.md`) |
| `image` or `plan` fails with `the secret RAREBIT_AWS_ACCOUNT_ID isn't set` | The repository secret is missing: a person sets it (ADR 0035) |
| `terraform plan` fails, or its comment says `the plan failed` for a unit | That unit's plan, folded in the comment and in the job's log. A unit whose resources are down plans to create everything: that's expected (ADR 0062) |
| The plan comment has no cost section, and the job notes `no INFRACOST_API_KEY` | The Infracost key isn't set yet (#61) |
| A job stays queued | No runner is taking its label, or many jobs share GitHub's limit of 20: `docs/runbooks/ci-runner-fallback.md`. The hourly `runner queue time` workflow opens the issue `ci: runner queue time over its limit` for it (ADR 0167) |
| `game`, `bots`, `web` or `validator` fails with `<app>: unit-test coverage is N%, below its floor of F%` | The change left code untested and the app's unit-test coverage fell under its floor in `ci/coverage-floors.json` (ADR 0138): line coverage of `src/` for the TypeScript apps, statement coverage for the validator. The test step's output has vitest's coverage summary, or `go test`'s per-package numbers |
| The same check fails with `coverage-floor.sh: <app>: the measured coverage isn't a percent` | The coverage report is missing or unreadable: `apps/<app>/coverage/coverage-summary.json` wasn't written (vitest), or `apps/validator/build/cover.out` (go test). The step before it in the log says why |
| A test job fails with `TEST_REDIS_URL isn't set, and this run needs the …` (game, bots) or `VALIDATOR_TEST_DATABASE_URL isn't set, and this run needs …` (validator) | The job ran an integration suite without its service: in CI (`CI` is set) or from a `make *-integration` target (`RAREBIT_REQUIRE_INTEGRATION`), it fails instead of skipping (ADR 0133). The target's container didn't start, or a change dropped the URL from it. Run the same `make` target locally. On a laptop, without either variable, the suite still skips with a `*** SKIPPED` banner |

## On main

Every push to `main` runs every check. When `ci-ok` fails there, the job `report a failure on main` (`ci/report-on-main.sh`, ADR 0132) comments on the open issue `ci: a check failed on main`, or opens it. Each comment names the commit, the run attempt's link, and every failed job with its failed steps.

| Symptom | What's wrong | What to do |
|---|---|---|
| A new issue or comment, `ci: a check failed on main` | A check failed on `main` after its pull request passed: a flaky test or download, a runner fault, or a path its check doesn't cover (so the pull request skipped it) | Open the run from the comment and read the failed job's log. A flake: re-run the failed jobs (rule 2). A real failure: fix it in a pull request, and close the issue once `main` is green |
| `main` is red and no comment came | The report didn't run: the run was cancelled, or the resolver (`runners`) failed and the report had no runner label; or the report failed (its own log) | Read the run's page; a resolver failure is `docs/runbooks/ci-runner-fallback.md` |
| `deploy` fails on `main` but passed on the pull request | The change touched a file the render tests read that the `deploy` check doesn't cover, so the pull request skipped `deploy`. `ci/test-changed-checks.sh` now fails for a path `deploy/test/` names that `deploy` doesn't cover | Add the path to `deploy` in `ci/checks.yaml` |

The issue stays open until someone closes it: a later, unrelated failure comments on the same issue. Close it once `main` is green; the next red run opens a new one.

## macOS

The `macos` workflow (`macos.yml`, ADR 0191) runs `native` and `e2e-fake` on macOS on Mondays and Thursdays, and by hand: Actions → macos → Run workflow, or `gh workflow run macos.yml --ref <branch>`. No pull request and no push to `main` waits for it. On `main`, a failure goes to the same issue as above, as the `macos` workflow's.

| Symptom | What's wrong | What to do |
|---|---|---|
| The run is red, the red job was cancelled after about 15 minutes and has no steps, and no comment came | GitHub had no Mac free and dropped the job (ADR 0103); the report's log says `nothing failed on main … but dropped macOS jobs` | Nothing: the next run tries again. After a change to `native/`, run it by hand later |
| The comment lists `Not counted: GitHub dropped these macOS jobs` | One of the two failed, and GitHub dropped the other | Fix the failure; nothing for the drop |
| Every run drops both jobs for weeks | macOS isn't tested, or its label stopped working | Look at the weekly `runner policy` run, which fails when no probe on a label gets a runner, and `docs/runbooks/ci-runner-fallback.md` |

## Impact on players

None: merges wait; running environments aren't touched.

## Diagnose (first 5 minutes)

All read-only.

1. **The run's summaries:** `gh run view <run-id> --repo levtovhaim/rarebit`, then the `ci-ok` and `pick the checks` summaries in the web UI.
2. **The failed job's log:** `gh run view <run-id> --repo levtovhaim/rarebit --log-failed`.
3. **What a branch would pick,** locally, where `mise install` provides `yq` and `jq`: `bash ci/changed-checks.sh "$(git merge-base origin/main HEAD)"`.
4. **The check itself, locally:** each check is the `make` targets in its job's `targets` (CLAUDE.md → Commands).

## Fix

- **A check failed:** fix the code, push, and the pull request runs again.
- **A check didn't run when it should have:** add the path to that check in `ci/checks.yaml`, in the same pull request or a new one. A change to `ci/` runs every check, so that pull request proves the new line.
- **Coverage under its floor:** add tests for the code the change added or left untested; `make <app>` prints the totals; for the numbers per file, run `npx vitest run --coverage.enabled --coverage.include='src/**'` in the app (or `go test -cover ./...` in `apps/validator`). Coverage settings belong in the `Makefile`, not in an app's vite or vitest config, and a coverage-ignore hint in `src/` fails the check. The floor goes down only when code is deliberately left untested: change `ci/coverage-floors.json` in the pull request, and say why in its description. When a pull request's coverage ends 2 points or more above the floor, the check says so: raise the floor in the same pull request.
- **A missing tool:** add it to the job's `tools` in `ci.yml`, by its name in `.mise.toml`.
- **A flaky download or a cancelled job:** re-run the failed jobs. GitHub re-runs `ci-ok` with them. After a change to `RUNNER_FLEET` or `RUNNER_LABEL`, re-run all jobs instead (`docs/runbooks/ci-runner-fallback.md`).
- **`ci-ok` itself is wrong:** fix `ci/ci-ok.sh` and its specification `ci/test-ci-ok.sh` in a pull request. That pull request runs its own `ci-ok`, so the fix is checked as it lands.

Re-running a workflow is a change in GitHub (rule 2): a human runs it, or approves the exact command.

## Verify

`ci-ok` passes on the pull request, and its table shows `yes` on every row.

## Roll back or escalate

If `ci-ok` blocks merges that should pass, and the fix can't wait for a pull request, a repository admin can turn off the ruleset's required check for the time being (Settings → Rules → Rulesets → `main`). Turn it back on once the fix has merged, and record it in `docs/postmortems/`.

## Prevention

- `make check` runs `ci/test-changed-checks.sh`, `ci/test-ci-ok.sh` and `ci/test-report-on-main.sh`. They check the picker's rules, that every check is a job `ci-ok` waits for, that every path in `ci/checks.yaml` exists and every file the render tests read is covered by `deploy`, `ci-ok`'s decisions, that nothing in `ci` runs on macOS, and what the report on `main` says and where.
- `make check` runs `ci/test-coverage-floor.sh`: the floor check's verdicts (a missing or broken report fails, never passes), a floor for every app, and every app's `make` target calling it.
- Every push to `main` runs every check, so a path missing from `ci/checks.yaml` shows up there, after the merge. Once the merge queue is on (ruleset v2), it runs every check too, before the merge.
