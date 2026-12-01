# Many agents at once: what it does to CI

**Status:** the baseline and the limits are measured (2026-12-01). The agent runs and the bursts per fleet are not run yet; their tables below are empty until they are.

The question: when N agents open pull requests at about the same time, where does CI slow down, on each runner fleet (`RUNNER_FLEET=github`, `incredibuild`, `policy`; ADR 0005), at N = 1, 5 and 10? How it's measured is ADR 0092. How the agents run is ADRs 0090 and 0091 and [docs/runbooks/agents.md](../runbooks/agents.md).

## Method

1. **Agents, once.** `plat agents run --count N` takes the open `agent-task` issues (#95–#104; ten small tasks in different areas, so their pull requests don't collide and they fan out to different checks). Each agent works in its own sandboxed clone. `plat` opens each pull request as the `rarebit-agents` App when its agent finishes. Its CI is measured as it arrived: `plat bench agents --from <run> --agent-prs`.
2. **Bursts, per fleet.** With `RUNNER_FLEET` set to one fleet, `plat bench agents --from <run> --burst N` re-opens N of those commits as N draft pull requests in one moment, and records every job of their `ci.yml` runs. The same commits on every fleet and burst. Then 1, 5 and 10, on `github`, `incredibuild` and `policy`.

   Once preview environments are in (#107), the agents' own pull requests also build every image and get a preview; the replays' `agent/bench-*` branches don't, so the bursts measure CI alone.

   **Stand-ins (`--stand-in`):** until the agents run, `plat` writes the bursts' commits itself, one comment line in one file of each backlog issue's area, with no model (ADR 0092). CI picks and runs its checks by path, so each stand-in runs the jobs an agent's commit in that area would. A burst of N takes the first N of #95–#104, in order.
3. **Per job:** queue (created → started), run time, the fleet it really ran on (its runner group), its conclusion. **Per burst:**
   - first pull request opened → last `ci-ok` done;
   - each pull request's time to `ci-ok`;
   - queue median, p95 and max;
   - the most jobs running at once, and on Incredibuild;
   - the most jobs waiting at once.

   Rows: [data/parallel-agents.csv](data/parallel-agents.csv). The table: `plat bench agents --report`.

## Baseline: one pull request at a time (today)

The last 31 `ci.yml` runs of pull requests (#71–#105, 2026-11-27 to 2026-12-01), from the Actions API. Rows: [data/ci-pr-baseline.csv](data/ci-pr-baseline.csv), 525 jobs.

| | |
|---|---|
| Jobs per pull request | median 12, max 25 (a change to the CI wiring runs every check) |
| Most jobs of **one** pull request running at once | up to 16 (the 25-job runs) |
| Run created → `ci-ok` | median 2.6 min, p95 14.7 min, max 27.9 min |
| Machine time per pull request | 1.5–22 min (sum of its jobs' run times) |

Queue time, created → started:

| fleet / OS | jobs | median (s) | p95 (s) | max (s) |
|---|---|---|---|---|
| GitHub, Linux | 444 | 2 | 3 | 28 |
| GitHub, Windows | 11 | 2 | 6 | 6 |
| GitHub, macOS | 11 | 7 | 603 | 603 |
| Incredibuild, Linux | 59 | 11 | 71 | 834 |

The longest jobs (median run time): `infra` 113 s, `bots` 103 s, `plan` 85 s, `game` 76 s, each image 43 s, `lint` 41 s, `validator` 34 s (Incredibuild), `native` 25 s. Every pull request also runs four small gate jobs (`runners`, `pick the checks`, `gate scripts on the runner image`, `ci-ok`), 7–10 s each.

**Reading:** one pull request at a time, CI is quick (2.6 min to `ci-ok`) and the waits are on the edges: macOS's queue, and Incredibuild's start-up (median 11 s, cold up to 14 min). Nothing so far tells what happens when pull requests overlap.

## Limits that apply

| Limit | Value | Source |
|---|---|---|
| GitHub-hosted jobs at once, Free organization | **20**, of which **5 macOS** | docs.github.com → Actions → Limits, read 2026-12-01 ("subject to change"). The organization is on the Free plan |
| Jobs a matrix can generate per workflow run | 256 | same page |
| Workflow trigger events per repository | 1,500 per 10 s | same page |
| Incredibuild runners at once | not documented; 20 jobs at once got 16 machines within about 4 minutes (the runner measurements of 2026-11-30, `docs/benchmarks/ci-runner-findings.md`) | measured |
| Claude Code sessions at once on one plan | not documented; to be found in the agent runs | measured below |
| This machine | 8 CPUs, ~15 GiB for WSL: N agents each running `make check` and unit tests | measured below |

## Expected, before running

From `ci/checks.yaml`, each backlog issue's pull request should run:

| Issues | Jobs |
|---|---|
| the word list (#95) | about 15, one of them on macOS (native's matrix) |
| native's tests (#103) | about 11, one on macOS |
| the game README (#104) | about 10 |
| game, validator, bots, web (#96–#101) | 8–9 each |
| the Grafana panel (#102) | about 6 |

That's about 90 jobs for a burst of 10, against 20 GitHub-hosted slots. Under `policy`, the validator and native's Linux job go to Incredibuild; under `incredibuild`, every Linux job except the gate, images and plans does.

The hypothesis: on `github` the bottleneck is GitHub's 20-job cap (and the 5 macOS slots), and the queue grows with the burst. `policy` and `incredibuild` take part of the load off that cap, but pay Incredibuild's start-up on every job they move.

## Results

### Agents (`plat agents run`)

Not run yet: it needs the agent App and the machine's sandbox packages (runbook → Setup).

| agents at once | opened a pull request | median time to commit | tokens (in / out / cache read) | cost at list price | limits hit |
|---|---|---|---|---|---|

### Bursts (`plat bench agents`)

Not run yet.

| fleet | burst | jobs | ci-ok passed | all ci-ok in (min) | PR to ci-ok median / max (min) | queue median / p95 / max (s) | most running at once (Incredibuild) | most waiting at once |
|---|---|---|---|---|---|---|---|---|

## The bottleneck, and its fix

To be written from the bursts.

## Not measured here

- **The bot swarm** (N CI jobs × M bots against a preview environment, per fleet): it needs the preview environments, which come with the promotion and previews work.
- **Cache effects:** every CI job installs its tools without the Actions cache (ADRs 0043, 0044), so warm and cold runs differ only in the runners' own state.
