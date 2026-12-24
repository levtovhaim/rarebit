# Runbook: CI jobs aren't picked up by a runner

- **Alert(s):** the issue `ci: runner queue time over its limit`, opened and commented on by the hourly `runner queue time` workflow (`ci/queue-time.sh`, limits in `ci/queue-time.yaml`, ADR 0167), with a warning on each of its runs that finds something. Also a failed `verify where the probes ran` job in the `runner policy` workflow, which runs every Monday as a canary.
- **Service:** CI's runners, routed by `ci/runner-policy.yaml` (ADR 0005). GitHub-hosted runners are the only fleet (ADR 0184)
- **Severity:** ticket (CI is blocked for the affected classes; running environments aren't touched)
- **Last fired on purpose:** the switch below, 2026-11-27, when the policy had two fleets (run 45956498946). With `RUNNER_FLEET=policy`, `heavy-build` on Linux ran in the vendor's runner group. After `gh variable set RUNNER_FLEET … --body github` and a full re-run of the same run, all eleven probes ran in `GitHub Actions`. A full re-run reads the variables again, so the switch needs no new commit.

Each job takes its `runs-on` label from the resolver (`.github/workflows/_runners.yml`, `ci/resolve-runners.sh`), which reads the policy and two repository variables:

| Variable | Values | Effect |
|---|---|---|
| `RUNNER_FLEET` | `policy` (default, also when unset), or a fleet in the policy: `github` | a fleet's name forces that fleet for every class, on every OS where it has a runner. With one fleet, `policy` and `github` give the same labels. Any other value stops the resolver |
| `RUNNER_LABEL` | one of the Linux labels in `fleets` (`ubuntu-24.04`), or unset | replaces the label of every Linux job; with `RUNNER_FLEET=github`, only a GitHub-hosted label applies |

Classes in the policy's `github_only` list (`docker`, `tf-plan`: they hold AWS credentials; `gate`: it decides which checks run and whether a pull request may merge, ADR 0043) stay on GitHub-hosted runners whatever the variables say, and whatever fleet is added. The runner measurements (`runner-edge.yml`, `spike-runner.yml`) name their labels on purpose, and run only when someone starts them.

Until 2026-12-22 some classes ran on a vendor's runners, and this runbook was mostly about switching away from them. How that worked, and how to add a fleet: [docs/legacy/incredibuild-runners.md](../legacy/incredibuild-runners.md).

## What it means

| Symptom | What's wrong |
|---|---|
| Jobs on a GitHub-hosted label stay "Queued" / "Waiting for a runner to pick up this job" for minutes | Many jobs at once: GitHub runs at most 20 of ours at a time, and 5 on macOS, and the rest wait their turn. Or GitHub's pool is short or down: check [githubstatus.com](https://www.githubstatus.com). There's no other fleet to switch to |
| Jobs of a **re-run** stay queued on an `incredibuild-*` label | The run is from before 2026-12-22, and a re-run uses its own commit's policy, which still sends jobs there. Nothing serves those labels since the trial ended (2026-12-23). Start a new run (Fix) |
| The `resolve runner labels` job fails with `resolve-runners: …` (exit 2) | A bad input, named in the message: `RUNNER_FLEET` is neither `policy` nor a fleet in the policy; `RUNNER_LABEL` isn't one of the Linux labels in `fleets`; or the policy is broken (a fleet or OS without a runner, a `github_only` class sent elsewhere) |
| `verify where the probes ran` fails with `still queued after 10 minutes, and no other probe passed on their label` | The label isn't being served, or it's only slow. Look at the probe first: if it ran, or runs a few minutes later, in the expected group, re-run the failed `verify` job, which then passes |
| `verify where the probes ran` passes with `GitHub dropped it without a runner on <label>` warnings, and the dropped probes show as cancelled | GitHub's own pool was short on that label (macOS on 2026-11-30: queued, then cancelled at 15 minutes), and another probe on the same label passed in the expected group, so the routing is proven (ADR 0067). No action. If it repeats, it's a queue-time finding for `docs/benchmarks/` |
| `verify where the probes ran` runs for 15 minutes or more | It waits for every probe that's still queued, so that a runner taking one late is still checked. GitHub drops a job it can't serve after 15 to 45 minutes; `verify` stops at 50 |
| `verify where the probes ran` fails with `in runner group '…', expected '…'` | A job ran on a runner the policy doesn't name: a label collision, or a runner registered under a label it shouldn't have. Find out who registered it before anything else (Fix) |
| Jobs on a label nobody serves stay queued for up to a day, with no error | A label in `fleets` that no runner serves, for example a runner image GitHub has retired. The resolver checks a label's form and, for `RUNNER_LABEL`, that it's listed, not that a runner serves it. Check `RUNNER_LABEL` first, then the policy's latest change |
| The queue-time issue reports `stuck` on a label | A job has waited 30 minutes and no job on its label started since: the label isn't served at all. Its fleet is `unknown` when the label is in no fleet: a re-run of an old run (above), or a probe or a spike, where it's expected. Cancel the run the report names |
| The queue-time issue reports `over` on a label (`macos-26` above all) | GitHub's own pool is short (macOS waited past 10 minutes 5 times in 11 days, ADR 0167), or many runs share the 20 jobs. No action unless it lasts; no pull request and no push to `main` waits for macOS (ADR 0191) |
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

3. **GitHub itself:** [githubstatus.com](https://www.githubstatus.com), the Actions line.
4. **The variables in effect:** `gh variable list --repo levtovhaim/rarebit`
5. **What the resolver would pick,** locally in WSL, where `mise install` provides `yq` and `jq`: `RUNNER_FLEET=<value> bash ci/resolve-runners.sh` prints the labels and a table of why.

## Fix

Cancelling and starting runs is for a human, or needs a human's approval of the exact command (CLAUDE.md → Rules, rule 2).

- **GitHub is down or slow:** wait. Queued jobs start by themselves when it's back. If a run failed or was cancelled meanwhile, re-run it.
- **A re-run waits on an `incredibuild-*` label:** cancel it, then start a new run on today's policy.
  - On a pull request, update its branch from `main`: `gh pr update-branch <number> --repo levtovhaim/rarebit`, or push a commit.
  - On `main`, run the workflow again at its tip: `gh workflow run ci.yml --repo levtovhaim/rarebit --ref main`.
- **GitHub retired a runner image:** change the label under `fleets` in `ci/runner-policy.yaml` in a PR. The PR's own checks already run on the new label. The resolver's own job names `ubuntu-24.04` itself (`_runners.yml`): change it there too when that's the one.
- **A resolver error (exit 2):** fix its input: the variable, or the policy file in a PR.
- **A job ran in an unexpected runner group:** someone registered a runner they shouldn't have, or a vendor's App did. Remove the runner (the organization's settings → Actions → Runners), suspend the App that registered it (→ GitHub Apps → Suspend), and check what its permissions could have changed: the rulesets, webhooks, registered runners, repository variables and recent commit statuses. Treat it as an incident (`docs/postmortems/`).

**With a second fleet in the policy, and that fleet down:** `gh variable set RUNNER_FLEET --repo levtovhaim/rarebit --body github` moves every class to GitHub-hosted runners at once. Then cancel every waiting run and re-run **all** its jobs. "Re-run failed jobs" keeps the resolver's old output, and the jobs go back to the same label.

## Verify

Run the `runner policy` workflow: Actions → runner policy → Run workflow, or `gh workflow run "runner policy" --repo levtovhaim/rarebit --ref main` (it starts runs: rule 2). Every job passes, and the `verify where the probes ran` summary shows every probe in the `GitHub Actions` runner group. Within the next hours, the `runner queue time` workflow comments on its issue that every label is back under its limit (the jobs that waited still count until they leave the 6-hour window); then close the issue.

## Roll back or escalate

- A label change that made things worse: revert its PR.
- GitHub-hosted runners down for hours: nothing merges, since `ci-ok` can't pass. Running environments don't depend on CI. Don't bypass the check to merge; wait, or escalate to GitHub Support.

## Prevention

- The `runner queue time` workflow reads every job's wait each hour and opens one issue when a label's p95 passes its limit, or a job waits 30 minutes with nothing started on its label (ADR 0167). GitHub's schedule can start it late or skip an hour (ADR 0118); the weekly `runner policy` run stays as a second canary. A new runner in `ci/runner-policy.yaml` needs its limit, with a reason, in `ci/queue-time.yaml`: the check refuses to run without one.
- No workflow names a runner label but the resolver and the measurements, and `actionlint` fails on a label that isn't GitHub's. So a label nobody serves can only come from the policy, where a review sees it.
- GitHub announces retired images months ahead (the `actions/runner-images` repository). Move the policy's label before the date.
