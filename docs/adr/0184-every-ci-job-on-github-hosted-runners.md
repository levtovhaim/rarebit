# 0184. Every CI job runs on GitHub-hosted runners

- **Status:** accepted; supersedes the Incredibuild half of ADR 0005 (`heavy-build` on Linux), ADR 0104 (`validator` on Incredibuild), ADR 0119 (`e2e` on Linux) and ADR 0120 (`e2e` on Windows), the weekly run of ADR 0065 and the Incredibuild limits of ADR 0167
- **Date:** 2026-12-22
- **Deciders:** platform owner

## Context

- **Incredibuild's hosted runners ran three of our checks on a free trial:** `validator`, `e2e` and `e2e-fake` (Linux and Windows). The trial started on 2026-11-23 and ends on 2026-12-23.
- **A job on a label nobody serves doesn't fail.** It waits for up to a day with no error, and `ci-ok` waits with it. If the policy still named Incredibuild after the trial, every pull request that touches those checks would hang.
- **The switch is for an outage.** `RUNNER_FLEET=github` moves every class at once. The fallback runbook says to change the policy itself when the trial ends, so that the file says what really happens.
- **The move costs time.** Incredibuild's runners finished these checks sooner on an ordinary day. On a busy one, the wait for a machine cost them part of that lead, and all of it on `validator` ([moved checks](../benchmarks/moved-checks.md)). Medians of wait plus run:

  | Check | Incredibuild, ordinary days | Incredibuild, a busy day | GitHub-hosted |
  |---|---|---|---|
  | `validator` | 54 s | 228 s | 125 s |
  | `e2e` | 249 s | 361 s | 426 s |
  | `e2e-fake`, Linux | 214 s | 287 s | 389 s |
  | `e2e-fake`, Windows | 325 s | 391 s | 397 s |

## Decision

**Every class in `ci/runner-policy.yaml` goes to GitHub-hosted runners on every OS, and they are the only fleet in the file.**

- **The classes stay.** `heavy-build` and `e2e` still say what a job is, so moving one kind of job to another fleet is still one line. ADR 0104's line of about 90 seconds still decides what is `heavy-build`.
- **`github_only` stays.** The classes that hold credentials or decide merges never leave GitHub-hosted runners, whatever fleet is added.
- **The resolver takes its fleet names from the policy,** not from a list of its own. So `RUNNER_FLEET=incredibuild` and `RUNNER_LABEL=incredibuild-ubuntu-2404` now stop it with an error that names the valid values, and a new fleet needs no change to the script.
- **No workflow names an Incredibuild label.** `.github/actionlint.yaml` lists no vendor label, so lint fails on one, and `ci/test-resolve-runners.sh` fails if a workflow names one or if that list and the policy differ.
- **The queue-time check (ADR 0167) keeps limits for GitHub's fleet only.** It calls a label in no fleet `unknown`, and still reports a job stuck on one.
- **The measurements stay, on demand.** `runner-edge.yml` loses its weekly run, which compared two fleets. `spike-runner.yml` names only GitHub-hosted labels. `plat bench` still reads the old jobs as Incredibuild's.
- **The browser tests get two settings for GitHub's Windows runner:** 8-second rounds in the fake game, not 5, and the browsers' profiles on the job's disk, not the system's. Without them, 2 of the first 6 runs failed while Firefox was starting ([measurements](../benchmarks/moved-checks.md#why-the-browser-tests-stalled-on-githubs-windows-runner)). No test checks a round's length.
- **The rules a vendor's machine made necessary stay too:** no Actions cache (ADR 0044), and an image pushed only when its sha256 is the one its build job gave (ADR 0120).
- **The old setup is written down** in [docs/legacy/incredibuild-runners.md](../legacy/incredibuild-runners.md), with its diagrams, its numbers and the steps to add a vendor's fleet again.

## Alternatives considered

| Option | Why not |
|---|---|
| Leave the policy and set `RUNNER_FLEET=github` | The file would name a fleet that doesn't exist, and unsetting one variable would hang CI. It's a switch for an outage |
| Pay for Incredibuild's runners | CI on GitHub-hosted runners is free for a public repository, and three checks don't justify a bill. Worth another look if a build grows past what 4 vCPUs can do in a few minutes |
| GitHub's larger runners | Billed for public repositories too ([GitHub's billing page](https://docs.github.com/en/billing/concepts/product-billing/github-actions)) |
| Keep the `incredibuild` fleet in the policy, with no class using it | `RUNNER_FLEET=incredibuild` would still be accepted, and would hang every job it moved |
| Remove the classes and the resolver, and write `ubuntu-24.04` in each workflow | The next fleet, or the next retired runner image, would mean editing every workflow. The mechanism is small and tested |

## Consequences

- **Good:**
  - CI has one fleet, one place to look when a job waits, and no date on which it stops;
  - jobs start in seconds;
  - no vendor's machine runs pull request code or holds a run's artifact token.
- **Bad / risks:**
  - **the moved checks take longer:** GitHub's Linux runner has 4 vCPUs, against 8. A pull request waits for `e2e`, about 3 minutes more than on an ordinary day before;
  - **three more jobs on Linux and one on Windows share GitHub's limit** of 20 jobs at once. With ten pull requests at once, that limit was the bottleneck already ([bursts](../benchmarks/parallel-agents.md));
  - **no fallback:** when GitHub-hosted runners are down, CI waits for them;
  - **a re-run of a run from before this change asks for the old labels,** because it uses that commit's policy. Update the branch instead ([runbook](../runbooks/ci-runner-fallback.md)).
- **Follow-ups:**
  - remove the Incredibuild GitHub App and its runner group from the organization: the App's permissions are broad (ADR 0005), and nothing uses them now.

## How we'll know it was right

- No job waits on a label outside the policy: the hourly queue-time check reports none.
- `ci-ok`'s time on a pull request stays under about 10 minutes. If the browser tests push it past that, split them or give them more workers before looking for a bigger machine.
- A build that grows past a few minutes on 4 vCPUs reopens the question, with `runner-edge.yml` to measure another fleet first.
