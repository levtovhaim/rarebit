# 0176. The queue-time check bounds its API reads and its report

- **Status:** accepted
- **Date:** 2026-12-14
- **Deciders:** platform owner
- **Supersedes in part:** [0167](0167-ci-queue-time-check-per-runner-label.md) (what the check reads, the marker line, and its cost)

## Context

A security review of the queue-time check (ADR 0167, #441) found three ways to blind it or make it fail. None gives a pull request a write token, and none injects into the shell or a workflow command.

- **Anyone can spend its API budget.** The check read every run created in its 6-hour window, one jobs call per run. A fork's pull request creates runs that wait for a maintainer's approval, without anyone acting; each one cost a call every hour for 6 hours. GITHUB_TOKEN's 1,000 calls an hour are the repository's, shared by every workflow, so ADR 0167's "under the token's 1,000" was wrong: about 170 such runs an hour would spend the budget, fail the check (no issue) and the other workflows' API calls with it.
- **A label could pass for two findings.** The marker line the next run compares with joined the findings with spaces and kept spaces in them, and a tab in a label became a space. A label such as `a<TAB>stuck:<real label>` made the same marker as two real findings, so a planted marker could silence the comment for a later real one. It needs someone who can run a job with a chosen `runs-on`.
- **The report had no size bound.** Stuck jobs were capped at 10 per label, but labels weren't. A few hundred made-up labels (a matrix in an approved fork pull request) would push the issue body past GitHub's 65,536 characters, fail the post, and fail the run.

## Decision

**The check reads a bounded number of runs, says what it left out, and writes a report of bounded size; each finding is one token in its marker.**

- **Runs waiting for approval aren't read:** a run whose conclusion is `action_required` has no jobs yet.
- **At most `max_runs` runs are read** (300, in `ci/queue-time.yaml` with its reason; the busiest 6 hours seen had 129): first the runs still queued or in progress (a stuck job is in one), then the newest of the window. The report says how many runs it left out. At most about 310 calls an hour, of the repository's 1,000.
- **The marker has one token per finding**, with nothing but letters, digits and `:._,-` in it, so no label can pass for two findings; the first 50 findings, then a count of the rest.
- **A bounded report:** at most 50 label rows (those with a finding first, so the cap never hides one behind quiet labels), 20 stuck jobs and 20 warnings on the run, each with a count of the rest. With every name already cut to 120 characters, the report stays under 30,000 characters whatever the API returns (a test checks 400 labels).

## Alternatives considered

| Option | Why not |
|---|---|
| Read every run, as before | Anyone can create runs, and the budget is every workflow's |
| A cap that reads the oldest runs first | A stuck job is in a run still waiting, and the newest runs are the current state of the queue |
| Fail the run when the cap is reached | An attacker would then silence the check for good; a partial verdict over the newest runs, which says what it left out, still reports a fleet that's down |
| A hash of the findings as the marker | One token per finding is as safe and stays readable in the issue's source |

## Consequences

- **Positive:** the check's cost is bounded, whoever creates runs; a crafted label can't silence a comment; the issue can always be written.
- **Negative:**
  - past 300 runs in 6 hours, the oldest runs of the window aren't read, and their jobs don't count; the report says how many;
  - a run that fails (the API down, or the rate limit spent by others) still opens no issue: it shows as a red scheduled run, and in GitHub's notice of a failed scheduled run. The next hour reads the same window again;
  - `yq` and `jq` are the runner image's, as for the runner resolver (`_runners.yml`); the check refuses a `yq` that isn't v4, and a changed `jq` shows as a failed run, not a silent pass.
