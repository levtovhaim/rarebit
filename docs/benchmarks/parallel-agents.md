# Many agents at once: what it does to CI

**Status (2026-12-01):** the baseline, the limits and a first pass of bursts with stand-in commits (no model) are measured. The first pass found four problems, two of them fixed by #112 and two in the change that adds this page. The clean numbers per fleet, with those fixes on `main`, come next. The agents' own runs wait for #159.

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

Not run yet: their model use is the one part that costs, and it waits for #159 (the safety checks in a live session, two small runs, and their own pull requests' CI).

| agents at once | opened a pull request | median time to commit | tokens (in / out / cache read) | cost at list price | limits hit |
|---|---|---|---|---|---|

### Bursts, first pass (`plat bench agents --stand-in`, 2026-12-01)

Stand-ins on `main`: the first `policy` burst of 1 and the first of 5 (09:59 and 10:20 UTC) ran before #112 (mise's install retries), every other burst after it (`main` at `a09d535`). Each row is one burst; the table is `plat bench agents --report` after `--remeasure`, from [data/parallel-agents.csv](data/parallel-agents.csv) (492 jobs).

| fleet | burst | jobs | ci-ok passed | all ci-ok in (min) | PR to ci-ok median / max (min) | queue median / p95 / max (s) | most running at once (GitHub / Incredibuild) | most waiting at once | failed jobs | never got a machine |
|---|---|---|---|---|---|---|---|---|---|---|
| github (stand-ins) | 1 | 17 | 0/1 | 2.8 | 2.8 / 2.8 | 2 / 13 / 13 | 10 (10 / 0) | 9 | 1 | 0 |
| github (stand-ins) | 5 | 55 | 3/5 | 3.5 | 2.8 / 3.5 | 3 / 33 / 34 | 20 (20 / 0) | 18 | 2 | 0 |
| github (stand-ins) | 10 | 102 | 9/10 | 4.1 | 3.5 / 4.1 | 10 / 57 / 78 | 20 (20 / 0) | 25 | 1 | 0 |
| incredibuild (stand-ins) | 1 | 17 | 0/1 | 2.7 | 2.7 / 2.7 | 3 / 31 / 31 | 9 (5 / 5) | 9 | 2 | 0 |
| incredibuild (stand-ins) | 5 | 55 | 0/5 | 2.8 | 2.5 / 2.8 | 3 / 48 / 49 | 20 (11 / 10) | 15 | 6 | 0 |
| policy (stand-ins) | 1 | 17 | 0/1 | 2.9 | 2.9 / 2.9 | 2 / 12 / 12 | 9 (7 / 2) | 9 | 1 | 0 |
| policy (stand-ins) | 1 | 17 | 1/1 | 11.3 | 11.3 / 11.3 | 2 / 603 / 603 | 9 (8 / 2) | 9 | 0 | 0 |
| policy (stand-ins) | 5 | 55 | 1/5 | 15.8 | 2.6 / 15.8 | 3 / 11 / 901 | 22 (19 / 3) | 13 | 3 | 1 |
| policy (stand-ins) | 5 | 55 | 4/5 | 3.1 | 2.6 / 3.0 | 2 / 26 / 35 | 23 (20 / 3) | 13 | 1 | 0 |
| policy (stand-ins) | 10 | 102 | 9/10 | 8.8 | 5.5 / 8.8 | 9 / 72 / 327 | 23 (20 / 4) | 24 | 1 | 0 |

How to read the failures:

- **Every burst of 5 or 10 has one failed `lint`:** the validator stand-in's comment line broke `gofmt` (it wanted a blank line before it). That was the stand-in's bug, not CI's, and it's fixed (with a test that runs `gofmt` on it). Without it, every burst of 10 passed 10 of 10.
- **Before #112:** 3 of the 6 pull requests failed `lint` on a tool download (`trivy`: an attestation that wasn't JSON; `terraform-docs`: a lockfile entry error; `tflint`: no entry in a checksum file that didn't arrive whole). **After #112: none,** in 38 pull requests.
- **GoogleTest's download** failed on 2 of the 30 `native` jobs after #112 (Linux in `github` 1, macOS in `github` 5), and once on Windows in #112's own run.
- **`incredibuild`:** every `game` and `bots` job failed (`vitest: not found`, below), so its rows measure queues and machines, not a working CI.
- **The burst stopped at `incredibuild` 5** by its own rule (fewer than half passed), so there's no `incredibuild` 10 in this pass.

## The bottlenecks, and their fixes

What limits many agents' pull requests here is, in order:

1. **Downloads from GitHub's release storage that fail now and then.** Every CI job downloads its tools (about 18, through mise) and `native` downloads GoogleTest. One failed download fails the job, `ci-ok` turns red, and a person re-runs it. One pull request at a time that's rare. With 10 pull requests × about 10 jobs, it hit 4 of the 10 bursts: before #112, 3 of the first 6 pull requests. With agents opening the pull requests, every one of those is a person's re-run, so this costs more than any queue.
   - **Fixed:** #112 (merged during the measurement) tries a failed mise install again (never one that failed a checksum or signature). After it: no tool-install failure in 38 pull requests.
   - **Fixed here:** GoogleTest's pinned URL is listed three times in `native/cmake/googletest.cmake`. CMake tries the URLs of the list in turn until one downloads and matches the SHA-256, so each try is checked the same. Proven with a throwaway project: a 404 URL then the real one populates; the 404 alone fails with the same "Each download failed!" as in CI.
2. **GitHub's macOS runners set the finish time.** `native (macos)` waited 5–10 minutes for a machine in 2 bursts (603 s at `policy` 1, 311 and 327 s at `policy` 10), and once never got one (cancelled after 901 s, `policy` 5 before #112), which fails `ci-ok`. It doesn't follow the burst size: the plan allows 5 macOS jobs at once and a burst of 10 has 2. `policy` 10 took 8.8 minutes and `github` 10 took 4.1 for this reason alone. Not fixed here: whether `native (macos)` runs on pull requests or only on `main` and weekly is the open decision in [ci-runner-findings.md](ci-runner-findings.md) (item 7), and these bursts are more evidence for it.
3. **GitHub's 20 hosted jobs at once.** Reached at a burst of 5 (20 running, 18 waiting) and of 10 (20 running, up to 25 waiting). At 10 it costs little: the hosted Linux jobs waited 19–20 s on average and 88 s at most, and every burst of 10 had all its `ci-ok` in within 4–9 minutes. The queue grows with the burst, so this is the next limit, at around 20 pull requests at once. `policy` takes 2–5 jobs per burst off GitHub (the validator and native's Linux job, onto Incredibuild machines that started in 11 s on average at a burst of 10).
4. **`RUNNER_FLEET=incredibuild` broke `game` and `bots`.** Incredibuild's runners run make with parallel jobs, so `make game game-integration` started the integration tests before `make game` had installed vitest (`vitest: not found`, exit 127). On GitHub's runners make ran the goals in order, so it never showed. That's the fallback fleet (runbook `ci-runner-fallback.md`): a forced switch would have failed every pull request that touches the game or the bots.
   - **Fixed here:** `.NOTPARALLEL:` in the Makefile, so the goals of one command run in the order given, while each recipe's own tools still run in parallel. Reproduced with `make -j4 game game-integration` from a clean install (exit 2, `Error 127`), then passing with the fix.

**Next:** the same nine bursts again once these fixes are on `main`, for clean numbers per fleet, `incredibuild` 10 included.

## Not measured here

- **The bot swarm** (N CI jobs × M bots against a preview environment, per fleet): it needs the preview environments, which come with the promotion and previews work.
- **Cache effects:** every CI job installs its tools without the Actions cache (ADRs 0043, 0044), so warm and cold runs differ only in the runners' own state.
