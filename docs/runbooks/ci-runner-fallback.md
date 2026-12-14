# Runbook: CI jobs aren't picked up by their runner fleet

- **Alert(s):** the issue `ci: runner queue time over its limit`, opened and commented on by the hourly `runner queue time` workflow (`ci/queue-time.sh`, limits in `ci/queue-time.yaml`, ADR 0167), with a warning on each of its runs that finds something. Also a failed `verify where the probes ran` job in the `runner policy` workflow, which runs every Monday as a canary.
- **Service:** CI's runner fleets, routed by `ci/runner-policy.yaml` (ADR 0005)
- **Severity:** ticket (CI is blocked for the affected classes; running environments aren't touched)
- **Last fired on purpose:** 2026-11-27, on the `runner policy` workflow's first run (45956498946). With `RUNNER_FLEET=policy`, `heavy-build` on Linux ran in the `incredibuild` runner group (`Incredibuild-run-140364128517`) after a 41-second queue, and the other ten probes in `GitHub Actions`. After `gh variable set RUNNER_FLEET … --body github` and a full re-run of the same run, the resolver logged `RUNNER_FLEET=github` and all eleven ran in `GitHub Actions`; then the variable went back to `policy`. A full re-run reads the variables again, so the fix below needs no new commit. The queue-time issue hasn't fired on live jobs yet; replayed on the jobs of 2026-12-02 to 2026-12-13 it finds `over` on `incredibuild-ubuntu-2404` at 2026-12-02 19:00Z (p95 41 min, GitHub's outage), `over` on `incredibuild-windows-2022` at 2026-12-03 17:00Z (p95 15.8 min), and `stuck` on `incredibuild-macos-latest` at the same hour (#271's probe, queued 5 hours).

Each job takes its `runs-on` label from the resolver (`.github/workflows/_runners.yml`, `ci/resolve-runners.sh`), which reads the policy and two repository variables:

| Variable | Values | Effect |
|---|---|---|
| `RUNNER_FLEET` | `policy` (default, also when unset), `github`, `incredibuild` | `github` or `incredibuild` forces that fleet for every class, on every OS where it has a runner (macOS has only `github`) |
| `RUNNER_LABEL` | one of the Linux labels in `fleets`, or unset | replaces the label of every Linux job; with `RUNNER_FLEET=github`, only a GitHub-hosted label applies |

Classes in the policy's `github_only` list (`docker`, `tf-plan`: they hold AWS credentials; `gate`: it decides which checks run and whether a pull request may merge, ADR 0043) stay on GitHub-hosted runners whatever the variables say. The runner measurements name their labels on purpose. `runner-edge.yml` drops the vendor's runners when `RUNNER_FLEET=github` and measures only the GitHub-hosted ones. `spike-runner.yml` doesn't read the switch, so don't dispatch it during a vendor outage. To stop the weekly measurement for the outage too, a human runs `gh workflow disable runner-edge.yml` (and `gh workflow enable runner-edge.yml` after).

## What it means

| Symptom | What's wrong |
|---|---|
| Jobs with an `incredibuild-*` label stay "Queued" / "Waiting for a runner to pick up this job" well past the usual start-up (about 2.5–3.5 minutes in the spike, under a minute in the policy's first runs; on 2026-12-03, 13 of 19 jobs started within 44 s, 5 waited about 5 minutes and one 11 minutes, [browser tests](../benchmarks/e2e-runners.md)) | The Incredibuild fleet isn't taking jobs: a vendor outage, the trial ended, the GitHub App was uninstalled or lost access to this repository, its runner group no longer allows this repository, or a label was renamed on their side |
| The `resolve runner labels` job fails with `resolve-runners: …` (exit 2) | A bad input, named in the message: `RUNNER_FLEET` isn't `policy`, `github` or `incredibuild`; `RUNNER_LABEL` isn't one of the Linux labels in `fleets`; or the policy is broken (a fleet or OS without a runner, a `github_only` class sent elsewhere) |
| `verify where the probes ran` fails with `still queued after 10 minutes, and no other probe passed on their label` | The probes' fleet isn't taking jobs (the case above), or it's only slow. On 2026-12-03 the `e2e` probe on Windows waited 10.7 minutes, then ran in the `incredibuild` group (run 47109397282). Look at the probe first: if it ran, or runs a few minutes later, in the expected group, re-run the failed `verify` job, which then passes. Switch fleets only when the probe never starts |
| `verify where the probes ran` passes with `GitHub dropped it without a runner on <label>` warnings, and the dropped probes show as cancelled | GitHub's own pool was short on that label (macOS on 2026-11-30: queued, then cancelled at 15 minutes), and another probe on the same label passed in the expected group, so the routing is proven (ADR 0067). No action; switching fleets wouldn't help. If it repeats, it's a queue-time finding for `docs/benchmarks/` |
| `verify where the probes ran` runs for 15 minutes or more | It waits for every probe that's still queued, so that a runner taking one late is still checked. GitHub drops a job it can't serve after 15 to 45 minutes; `verify` stops at 50 |
| `verify where the probes ran` fails with `in runner group '…', expected '…'` | A job ran in a fleet other than the one the policy names: a label collision, or a runner registered under a label it shouldn't have. Find out who registered it before anything else |
| Jobs on a label nobody serves stay queued for up to a day, with no error | A label in `fleets` that no runner serves. The resolver checks a label's form and, for `RUNNER_LABEL`, that it's listed, not that a runner serves it. Check `RUNNER_LABEL` first, then the policy's latest change |
| The queue-time issue reports `over` on an `incredibuild-*` label | Its jobs' p95 wait in the last 6 hours is past the limit in `ci/queue-time.yaml` (10 minutes): the vendor fleet is slow or not taking jobs. The report names the classes on the label. If its jobs still start, only later, it's a slow day: watch the next comments. If the p95 keeps growing, or the label is also `stuck`, switch fleets (Fix) |
| The queue-time issue reports `stuck` on a label | A job has waited 30 minutes and no job on its label started since: the label isn't served at all. On an `incredibuild-*` label in the policy, switch fleets (Fix). On a label outside the policy (a probe or a spike, like #271's), it's expected: cancel the run the report names when it's no longer needed |
| The queue-time issue reports `over` on a GitHub-hosted label (`macos-26` above all) | GitHub's own pool is short (macOS waited past 10 minutes 5 times in 11 days, ADR 0167). Switching fleets wouldn't help: macOS has only `github`. No action unless it lasts; macOS builds run on `main` only (ADR 0103) |
| The `runner queue time` run fails with `queue-time: …` (exit 2) | A bad input, named in the message: most likely a fleet or OS in `ci/runner-policy.yaml` with no limit in `ci/queue-time.yaml`. Add the limit, with its reason, in the same PR as the runner |
| The `runner queue time` run fails with `couldn't list the …` or `couldn't read the runs' jobs` (exit 1) | The API didn't answer: GitHub's own outage, or the repository's rate limit (GITHUB_TOKEN's 1,000 calls an hour, shared by every workflow) was spent. The next hourly run reads the same window again; nothing to do unless it repeats. If it does, find what spends the calls before raising anything |
| The report says `Left out: the jobs of N runs` | More runs were created in 6 hours than `max_runs` in `ci/queue-time.yaml` (300; the busiest 6 hours seen had 129): a burst of pull requests, or someone creating runs. The newest runs and every waiting one were still judged (ADR 0176). If it repeats, look at who started the runs (Actions → all workflows) before raising `max_runs` |

## Impact on players

None: CI is blocked, running environments aren't touched.

## Diagnose (first 5 minutes)

All read-only.

1. **The queue-time report:** the latest comment on the open `ci: runner queue time over its limit` issue, or the summary of the latest `runner queue time` run, has a row per label (its classes, jobs, median, p95, longest, limit, dropped jobs) and the stuck jobs with their runs. To read it now, locally in WSL (read-only, with `gh`'s login): `GH_REPO=levtovhaim/rarebit REPORT=print bash ci/queue-time.sh`.
2. **Which jobs are waiting, and on which labels.** A run whose resolver finished shows as `in_progress` even while its jobs wait for a runner, so look at the jobs:

   ```bash
   for run in $(gh run list --repo levtovhaim/rarebit --status in_progress --limit 50 --json databaseId --jq '.[].databaseId'); do
     gh api "repos/levtovhaim/rarebit/actions/runs/$run/jobs?per_page=100" \
       --jq ".jobs[] | select(.status == \"queued\") | [\"$run\", .name, (.labels | join(\",\")), .created_at] | @tsv"
   done
   ```

3. **The variables in effect:** `gh variable list --repo levtovhaim/rarebit`
4. **The vendor:** the Incredibuild Console (runner status, the trial's end date), whether the GitHub App is still installed for this repository, and whether the `incredibuild` runner group still allows it (the organization's settings → Actions → Runner groups).
5. **What the resolver would pick,** locally in WSL, where `mise install` provides `yq` and `jq`: `RUNNER_FLEET=<value> bash ci/resolve-runners.sh` prints the labels and a table of why.

## Fix

**The vendor fleet isn't taking jobs: switch every class to GitHub-hosted runners.** These change GitHub settings or start runs: a human runs them, or approves the exact command (CLAUDE.md → Rules, rule 2; they're ask rules in `.claude/settings.json` too).

1. Switch the fleet (or in the UI: Settings → Secrets and variables → Actions → Variables). With `RUNNER_FLEET=github`, a `RUNNER_LABEL` that names an Incredibuild label is ignored, so this one variable is enough:

   ```bash
   gh variable set RUNNER_FLEET --repo levtovhaim/rarebit --body github
   ```

2. Cancel every run with a waiting job (the run IDs from Diagnose step 2), wait until each is `completed`, and **re-run all its jobs**. Never "Re-run failed jobs" (or `gh run rerun --failed`): that keeps the resolver's old output, and the jobs go back to the same Incredibuild label.

   ```bash
   for run in <run-id> <run-id>; do
     gh run cancel "$run" --repo levtovhaim/rarebit
     until [ "$(gh run view "$run" --repo levtovhaim/rarebit --json status --jq .status)" = completed ]; do sleep 5; done
     gh run rerun "$run" --repo levtovhaim/rarebit
   done
   ```

A resolver error (exit 2) is fixed in its input: the variable, or the policy file in a PR.

**The vendor itself might be compromised** (unexpected runners, settings or statuses): set `RUNNER_FLEET=github` as above, then suspend the Incredibuild app's installation (the organization's settings → GitHub Apps → Suspend). Check what its permissions could have changed: the rulesets, webhooks, registered runners, repository variables and recent commit statuses. Treat it as an incident (`docs/postmortems/`).

## Verify

Run the `runner policy` workflow: Actions → runner policy → Run workflow, or `gh workflow run "runner policy" --repo levtovhaim/rarebit --ref main` (it starts runs: rule 2). Every job passes, and the `verify where the probes ran` summary shows every probe in the `GitHub Actions` runner group. Within the next hours, the `runner queue time` workflow comments on its issue that every label is back under its limit (the jobs that waited still count until they leave the 6-hour window); then close the issue.

## Roll back or escalate

- When the vendor is back, set `RUNNER_FLEET` to `policy` again (rule 2), and run the `runner policy` workflow: the `heavy-build` and `e2e` probes on Linux, and the `e2e` probe on Windows, land in the `incredibuild` group again.
- If the vendor stays down, or the trial ends, change the policy itself in a PR (every class to `github`) rather than leaving the switch on for good, and record it in a new ADR that supersedes ADR 0005.

## Prevention

- The `runner queue time` workflow reads every job's wait each hour and opens one issue when a label's p95 passes its limit, or a job waits 30 minutes with nothing started on its label (ADR 0167). GitHub's schedule can start it late or skip an hour (ADR 0118); the weekly `runner policy` run stays as a second canary. A new runner in `ci/runner-policy.yaml` needs its limit, with a reason, in `ci/queue-time.yaml`: the check refuses to run without one.
- The Incredibuild trial started on 2026-11-23. The vendor's trial status, read on 2026-12-03, gives its end as 2026-12-23. Decide before then whether to keep the fleet. If it ends without a decision, its jobs queue with no runner: move the policy first (Roll back above).
- Only `heavy-build` on Linux (the `validator` check) and `e2e` on Linux and Windows (the `e2e` and `e2e-fake` checks) use the vendor; every other class and OS runs on GitHub-hosted runners. A vendor outage blocks those checks until `RUNNER_FLEET=github` is set, and the rest of CI keeps running.
