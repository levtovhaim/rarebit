# 0092. What many agents do to CI is measured by replaying their commits as bursts of pull requests, the same commits on every fleet

- **Status:** accepted
- **Date:** 2026-12-01
- **Deciders:** platform owner

## Context

- **The question:** what happens to CI when N agents open pull requests at once, on each runner fleet (`RUNNER_FLEET=github`, `incredibuild` or `policy`; ADR 0005), at N = 1, 5 and 10.
- **Agents are slow and vary:** one finishes in 5 minutes, another in 25, and two runs of the same issue write different code. A comparison of fleets needs the same work on each.
- **Model use costs money or plan quota** (CLAUDE.md → LLM use), and 3 fleets x (1 + 5 + 10) bursts would be 48 agent sessions.
- **`plat bench ci` (ADR 0065) already reads job timings from the Actions API.** The new measurement reuses it.

## Decision

**Agents run once, for real (`plat agents run --count N`). Their commits are then replayed: `plat bench agents --from <run> --burst N` re-opens N of them as N new draft pull requests in one moment, on whatever fleet `RUNNER_FLEET` picks, waits for each one's `ci.yml` run, and records every job.**
- **A burst** pushes all N branches (`agent/bench-<fleet>-b<N>-<time>-<issue>`) in one `git push` and opens the N pull requests concurrently, as the agent App. When the last run completes, it closes them and deletes their branches.
- **Per job:** queue time (created → started), run time, the fleet the job really ran on (its runner group, not the label it asked for) and its conclusion. Rows are appended to `docs/benchmarks/data/parallel-agents.csv`.
- **Per burst:**
  - how long until every `ci-ok` was in (first pull request opened → last `ci-ok` done);
  - each pull request's time to `ci-ok`;
  - queue median, p95 and max;
  - the most jobs running at once (and on Incredibuild), and the most waiting at once.
- **The agents' own run** is measured too (`--agent-prs`): its pull requests arrive as agents finish, not in one moment, which is the realistic arrival pattern.
- **Stand-ins, when no agent run is at hand (`--stand-in`):** `plat` writes the burst's commits itself, straight into its mirror, with no model. Each is one comment line in one file of a backlog issue's area (a game source file for the game's issues, a word list for the content issue, and so on; a word list gets one more space instead, since JSON has no comments). CI picks its checks by the paths a pull request touches (`ci/checks.yaml`, ADR 0043) and runs each check whole, so a stand-in runs the same jobs, for about as long, as an agent's commit in that area. Their bursts are marked `si-` and reported as stand-ins. The text names no issue with `#`, so bursts don't fill the issues' timelines.
- **Money:** every agent session has a dollar cap (`--max-budget-usd`, at list price) and a turn cap. `plat` keeps a ledger of what agents spent and refuses a run whose worst case passes the monthly cap (`RAREBIT_AGENTS_MONTHLY_USD`, $30 by default). The repository variable `LLM_ENABLED` is the kill switch, and `plat` refuses to start any agent unless it's `true`. On a Claude subscription the dollars are Claude Code's list-price figures (the quota is the plan's); with an API key they're the bill.
- **Changing `RUNNER_FLEET` changes every pull request's CI while it's set,** other people's too. A person sets it, or approves each change, and the runs say when it was set.

## Alternatives considered

| Option | Why not |
|---|---|
| A fresh agent run per fleet and burst | 48 sessions, and different code on each fleet, so the fleets don't get the same work |
| Empty commits, or diffs in places agents don't work | They don't touch what agents touch, so the checks they trigger aren't the ones real agent work triggers. The stand-ins touch the backlog issues' own areas |
| A per-pull-request fleet override (a label) | A new way to route jobs, for a measurement. The repository variable already exists, with its runbook |

## Consequences

- **Good:** the fleets are compared on identical commits, so differences come from runners and queues, not from what the agents wrote. The model is paid once.
- **Bad / risks:**
  - **A replayed burst arrives all at once,** which is harsher than agents finishing minutes apart. Both patterns are measured.
  - **A stand-in is a one-line change.** It runs the same checks as an agent's commit, but not a failing test, a slower new test, or a commit that touches two areas at once. The agents' own bursts, once they run, show the difference.
  - **Each replayed pull request that changes a service builds and pushes its image** to the pull-request repositories in ECR (seconds of CI, pennies of storage, expired after 7 days; ADR 0036).
  - **While a burst runs on a forced fleet, other open pull requests also run there.**

## How we'll know it was right

- `docs/benchmarks/parallel-agents.md` has numbers for each fleet at bursts of 1, 5 and 10, with dates and conditions, and names the bottleneck and the limits hit.
- The measurement re-runs from the CSV (`plat bench agents --report`) and from the scripts, with no hand-collected numbers.
