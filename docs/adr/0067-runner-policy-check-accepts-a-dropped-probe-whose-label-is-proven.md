# 0067. The runner policy check accepts a probe GitHub dropped, when another probe proved its label

- **Status:** accepted; supersedes ADR 0005 in part ("A job still queued after 10 minutes fails it")
- **Date:** 2026-11-30
- **Deciders:** platform owner

## Context

- **What the check is for:** the `runner policy` workflow runs a no-op probe for every class and OS, and its `verify` job checks the runner group of each in the jobs API (ADR 0005). It must catch two things:
  - a fleet that stopped taking jobs, which the fallback runbook fixes with `RUNNER_FLEET=github`;
  - a job that ran in a group other than the policy's, such as a runner registered under a label it shouldn't have.
- **Where it went wrong:** on 2026-11-30, GitHub's macOS pool left two of the three `macos-26` probes queued and then cancelled them at 15 minutes, twice. The third probe on the same label passed in the `GitHub Actions` group. The rule "a job still queued after 10 minutes fails it" read this as a stopped fleet, and the runbook's fix can't help with GitHub's own capacity. The runner measurements that afternoon saw the same pool drop 18 of 42 jobs ([findings](../benchmarks/ci-runner-findings.md)).
- **What decides where a job runs is its label** (the requested `runs-on` labels, which the jobs API reports and a runner can't change). So probes on one label are copies of one test.

## Decision

- **A probe GitHub dropped passes with a warning** when another probe on the same label passed in the same expected runner group. "Dropped" means it completed without ever having a runner, and not as a success.
- **A probe still queued is waited for, never assumed.** A runner that takes it late is still checked against its group. The `verify` job waits up to 50 minutes, since GitHub dropped jobs after 15 to 45 minutes.
- **A probe queued past 10 minutes still fails the check** when no other probe passed on its label and none on it is running. That keeps both cases the check exists for.
- **The verdict is `ci/probe-verdict.sh`,** tested in `ci/test-resolve-runners.sh` without GitHub, including the two runs that failed.
- **`verify` runs on the `gate` class,** which is `github_only` (ADR 0043). Forcing the fleet with `RUNNER_FLEET` or `RUNNER_LABEL` never puts the vendor's machine in charge of judging the vendor's routing.

## Alternatives considered

- **A longer timeout for GitHub-hosted probes only:** rejected. GitHub cancels the probes anyway, so the check would fail later instead of not at all.
- **One probe per distinct label instead of one per class and OS:** fewer jobs, and the same proof. Rejected for now, because it changes the resolver's outputs and every test on them; this change is smaller. Worth doing if the probe count grows.
- **Ignoring macOS in the check:** rejected. A label that nobody serves on macOS would go unnoticed.

## Consequences

- **Good:** the check fails only when its runbook's fix would help, so a red check means something.
- **Bad / risks:**
  - **on a day like 2026-11-30, the run is still red,** because the dropped probes show as cancelled jobs. Only the `verify` job, the one that decides, is green, and its warnings name the dropped probes;
  - **a slow macOS day makes `verify` run for up to 15 to 45 minutes,** waiting for GitHub to drop or start the probes.

## How we'll know it was right

- The weekly canary and the policy's pull requests fail only for a stopped fleet or a wrong group, never for GitHub's macOS queue.
