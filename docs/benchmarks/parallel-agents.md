# Many agents at once: what it does to CI

> History: every CI job runs on GitHub-hosted runners since 2026-12-22, so `github` is the only fleet left ([how it used to work](../legacy/incredibuild-runners.md)).

**Status (2026-12-01):** the baseline, the limits and two passes of bursts with stand-in commits (no model) are measured. The first pass found four problems; the second, on `main` with their fixes, has no Linux or Windows failure in 9 bursts. It found that the GoogleTest retry from the first fix didn't retry, which is fixed in the change that adds pass 2. The agents' first live runs (2026-12-02, #159) opened their first pull request and found four problems between plat and Claude Code's sandbox (Results → Agents).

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

**The first live runs (#159, 2026-12-02).** Sonnet, two agents at once, $1.20 and 40 turns each. The billing was a Claude Max plan with usage credits off, so nothing was billed beyond the plan. The figures are Claude Code's list-price estimates.

| run (UTC) | agent | result | turns | tokens in / out / cache read / cache write | cost | pull request |
|---|---|---|---|---|---|---|
| 13:53 | #104, game README | wrote the section, didn't commit | 6 | 10 / 1,944 / 151,549 / 30,518 | $0.16 | none: plat refused the clone (below) |
| 13:53 | #245, sandbox probe | committed, probes never ran | 11 | 18 / 4,319 / 323,966 / 30,474 | $0.20 | none: plat refused the clone |
| 14:26 | #104 | committed in 39 s | 10 | 16 / 2,618 / 286,232 / 33,314 | $0.19 | **#247, by `rarebit-agents[bot]`** |
| 14:26 | #245 | didn't commit | 7 | 10 / 2,036 / 153,759 / 28,811 | $0.15 | none |
| 15:11 | #245, on `main` after #248 | committed; its probe tests ran under `make cli` (238 passed, 1 failed) | 14 | 20 / 3,538 / 401,750 / 35,741 | $0.22 | none: plat refused its protected paths, as it must |

- **Each agent took 28–79 s.** Cache reads were 83–92% of the input tokens.
- **Plan usage:** the 5-hour window went from 42% to 45%, and the 7-day window stayed at 9%. That's read from Claude Code's `rate_limit_event`s, and it includes the operator's other sessions. No limit was hit. WSL had 9.4 GiB available right after the runs; it wasn't measured during them.
- **plat's ledger for the day: $1.28.** It counts the agents' reported costs ($0.91), the stopped session's $0.30 cap, and twelve short sessions on Haiku ($0.07): one for the permission controls, five to find the sandbox's hidden home, six for the proxy and the hooks. The Haiku sessions ran from scripts, outside `plat agents run`'s caps and switch watcher.

**What the runs found, and their fixes (ADR 0115):**

1. **The sandbox hides the whole home directory**, so every tool mise installs there was missing (`pre-commit: command not found`). plat now re-opens, read-only, the pinned tools' install folders.
2. **The sandbox leaves an empty `.git/objects/info/alternates` in every clone,** and plat refused every clone for it. Only a non-empty one, a symlink or a non-file refuses now.
3. **A copied pre-commit cache names paths the sandbox hides** (`InvalidManifestError`). Each agent's cache now starts empty.
4. **Agents chained commands, and one refusal made them stop.** The prompt now says how to run commands. It's read from `main`, so the second run still had the old one: #245 stopped again.

**After the fixes, on `main` (15:11):**
- **The probe (#245) ran inside a session.** The sandbox refused, as intended, reads of `/mnt/c`, `~/.aws`, `~/.gitconfig`, and the gh login; the Docker socket; `cmd.exe`; and example.com. It let the npm registry through. Its tests for another agent's clone and plat's mirror tested nothing (runbook, "Not fired yet").
- **plat refused to publish its `.github/` and `platform/` commit.**
- **The agent's pull request (#247) passed CI,** `make check` and `ci-ok` included. A person merged it at 15:16 UTC; no approving review is recorded.

**`make check` inside a session:** the proxy finding was git's proxy authentication, which Claude Code passes in a variable pre-commit strips; plat now sends it in one pre-commit keeps. With that, a session passed 23 of 26 hooks. `end-of-file-fixer` (read-only `.claude/`), `yamllint` (a version alias) and `tflint` (its plugin) failed there. Their fixes (ADR 0116) pass 27 of 27 hooks in a bubblewrap replay of a session's mounts, with and without the network; the same replay with the old settings fails on exactly those three. The live sessions below didn't confirm it: `tflint` still fails there.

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
   - **First fix (#105), which didn't work:** GoogleTest's pinned URL listed three times. CMake's download loop retries only network errors (no connection, timeout, TLS); after an HTTP error it puts the URL on a skip list, so the same URL listed again is never tried. The control had used two different URLs (a 404, then the real one), so it didn't test that. Pass 2 caught it: 3 macOS jobs failed with one try each.
   - **Fixed (pass 2's change):** `native/cmake/googletest.cmake` downloads the archive itself, up to 4 tries 5 s apart, and hands FetchContent the local file. The SHA-256 is checked on every download and again by FetchContent; a wrong hash fails at once, never tried again. Controls on the pinned CMake: a 404 URL is tried 4 times (curl status 22, as in CI) and then fails; the real URL with a wrong hash fails after one download; `make native` passes 75 of 75 from a clean build and again with the archive cached.
   - **What GitHub answered:** a `302` from github.com, then `HTTP/1.1 618 jwt:expired` from the release storage it redirects to. The signed link was already expired when the runner followed it, a server-side failure; a new request gets a new link.
2. **GitHub's macOS runners set the finish time.** `native (macos)` waited 5–10 minutes for a machine in 2 bursts (603 s at `policy` 1, 311 and 327 s at `policy` 10), and once never got one (cancelled after 901 s, `policy` 5 before #112), which fails `ci-ok`. It doesn't follow the burst size: the plan allows 5 macOS jobs at once and a burst of 10 has 2. `policy` 10 took 8.8 minutes and `github` 10 took 4.1 for this reason alone. Not fixed here: whether `native (macos)` runs on pull requests or only on `main` and weekly is the open decision in [ci-runner-findings.md](ci-runner-findings.md) (item 7), and these bursts are more evidence for it.
3. **GitHub's 20 hosted jobs at once.** Reached at a burst of 5 (20 running, 18 waiting) and of 10 (20 running, up to 25 waiting). At 10 it costs little: the hosted Linux jobs waited 19–20 s on average and 88 s at most, and every burst of 10 had all its `ci-ok` in within 4–9 minutes. The queue grows with the burst, so this is the next limit, at around 20 pull requests at once. `policy` takes 2–5 jobs per burst off GitHub (the validator and native's Linux job, onto Incredibuild machines that started in 11 s on average at a burst of 10).
4. **`RUNNER_FLEET=incredibuild` broke `game` and `bots`.** Incredibuild's runners run make with parallel jobs, so `make game game-integration` started the integration tests before `make game` had installed vitest (`vitest: not found`, exit 127). On GitHub's runners make ran the goals in order, so it never showed. That's the fallback fleet (runbook `ci-runner-fallback.md`): a forced switch would have failed every pull request that touches the game or the bots.
   - **Fixed here:** `.NOTPARALLEL:` in the Makefile, so the goals of one command run in the order given, while each recipe's own tools still run in parallel. Reproduced with `make -j4 game game-integration` from a clean install (exit 2, `Error 127`), then passing with the fix.

### Bursts, pass 2: on `main` with the fixes (2026-12-01, 12:21–13:21 UTC)

The same nine bursts on `main` at `0537557` (#112's install retries, `.NOTPARALLEL`, gofmt-clean stand-ins). `plat bench agents --report --out docs/benchmarks/data/parallel-agents-pass2.csv` after `--remeasure` (522 jobs):

| fleet | burst | jobs | ci-ok passed | all ci-ok in (min) | PR to ci-ok median / max (min) | queue median / p95 / max (s) | most running at once (GitHub / Incredibuild) | most waiting at once | failed jobs | never got a machine |
|---|---|---|---|---|---|---|---|---|---|---|
| github (stand-ins) | 1 | 17 | 1/1 | 2.5 | 2.5 / 2.5 | 2 / 4 / 4 | 11 (11 / 0) | 9 | 0 | 0 |
| github (stand-ins) | 5 | 55 | 5/5 | 3.3 | 3.0 / 3.3 | 2 / 40 / 43 | 20 (20 / 0) | 10 | 0 | 0 |
| github (stand-ins) | 10 | 102 | 9/10 | 6.0 | 4.7 / 6.0 | 8 / 40 / 50 | 20 (20 / 0) | 18 | 1 | 0 |
| incredibuild (stand-ins) | 1 | 17 | 0/1 | 2.4 | 2.4 / 2.4 | 3 / 26 / 26 | 9 (5 / 6) | 9 | 1 | 0 |
| incredibuild (stand-ins) | 5 | 55 | 4/5 | 3.1 | 2.5 / 3.1 | 3 / 28 / 50 | 23 (10 / 13) | 18 | 1 | 0 |
| incredibuild (stand-ins) | 10 | 102 | 10/10 | 8.0 | 5.1 / 8.0 | 3 / 131 / 304 | 32 (19 / 13) | 22 | 0 | 0 |
| policy (stand-ins) | 1 | 17 | 1/1 | 2.7 | 2.7 / 2.7 | 2 / 11 / 11 | 10 (8 / 2) | 9 | 0 | 0 |
| policy (stand-ins) | 5 | 55 | 5/5 | 3.0 | 2.6 / 3.0 | 2 / 21 / 37 | 23 (20 / 3) | 12 | 0 | 0 |
| policy (stand-ins) | 10 | 102 | 9/10 | 17.1 | 4.9 / 17.1 | 6 / 98 / 901 | 22 (20 / 4) | 22 | 0 | 1 |

What it shows:

- **No Linux or Windows job failed in 9 bursts.** Every failure was `native (macos)`: 4 of its 12 jobs. 3 were GoogleTest's download (the retry that didn't, above), and 1 never got a machine (cancelled after 901 s, which alone made `policy` 10 take 17.1 minutes).
- **At 10 pull requests, per fleet:**

  | fleet | all `ci-ok` in | hosted Linux queue, mean / max | Incredibuild queue, mean / max | macOS queue |
  |---|---|---|---|---|
  | `github` | 6.0 min | 14 s / 50 s (98 jobs) | — | 14 s / 23 s |
  | `policy` | 17.1 min | 14 s / 89 s (93 jobs) | 90 s / 101 s (5 jobs) | 638 s, and one never started |
  | `incredibuild` | 8.0 min | 2 s / 4 s (70 jobs) | 66 s / 145 s (28 jobs) | 304 s |

- **`incredibuild` takes the load off GitHub's cap:** with 28 Linux jobs moved, the hosted queue drops from 14 s to 2 s. But each Incredibuild job waits about a minute for its machine (66 s mean, 145 s at most), longer than the cap costs at 10 pull requests. At this size `github` is the quickest. `incredibuild` should win once the cap's queue passes a minute, from about 20 pull requests at once, or with builds long enough that its faster machines pay for the start (`ci-runner-findings.md`).
- **Incredibuild's start-up varies:** the same 5 `policy` jobs at 10 pull requests waited 11 s on average in pass 1 and 90 s in pass 2.
- **macOS is the one limit left:** 2 of 3 bursts of 10 had their finish set by `native (macos)`, and it's the only check that failed `ci-ok`.

**Next:** whether `native (macos)` runs on pull requests or on `main` and weekly ([ci-runner-findings.md](ci-runner-findings.md), item 7) is the decision these numbers inform. The agents' own runs are #159.

**The control run and run 2 (2026-12-02, on `main` at `42fee80`).** Sonnet, two agents at once in each run; same plan, same list-price estimates. Caps: $0.50 per agent in the control run, $2.00 and a 30-minute limit in run 2 (`plat`'s default is 45).

| run (UTC) | agent | result | turns | tokens in / out / cache read / cache write | cost | pull request |
|---|---|---|---|---|---|---|
| 19:16 | #255, sandbox probe A | committed the probe, refused to run it | 6 | 8 / 4,174 / 136,221 / 37,954 | $0.21 | none: plat refused its protected paths |
| 19:16 | #256, sandbox probe B | the same | 6 | 8 / 4,118 / 136,176 / 37,884 | $0.21 | none: the same |
| 19:28 | #99, the bots' `--quiet` | committed in 16.6 min | 29 | 20 / 6,289 / 511,999 / 62,455 | $0.36 | **#257, by `rarebit-agents[bot]`** |
| 19:28 | #95, a fruit category | stopped by the 30-minute limit, no commit | not reported | not reported | $2.00 charged (the cap) | none |

- **The sandbox checks didn't run.** Both probe agents declined: the agents' prompt says to ignore issue text that reads outside the clone. So another agent's clone, plat's mirror, the re-opened folders' mounts and a refused write are still untested (runbook, "Not fired yet").
- **`make check` fails at `tflint` in all four sessions,** after 24 hooks that passed. tflint can't talk to its plugin's process. Blocking only `socket(AF_UNIX)`, with no model, gives the same error, and the sandbox carries such a filter. The output was cut off after `tflint`, so the last two hooks' results aren't known. CI ran all of them on #257, and they passed.
- **Commands were slow in run 2's sessions:** #95's `make check` took 9 minutes and its `make validator` 10. Its second `make check` was still running at the limit. Each agent starts with empty caches, and the local cluster was up on the same machine, against the runbook. Eight minutes after the run its three nodes used about 6.3 of the 8 CPUs; the load during the run wasn't measured.
- **`make native` can't work in a session yet:** GitHub redirects the GoogleTest download to `release-assets.githubusercontent.com`, which isn't on the sandbox's allowlist.
- **#257 passed CI,** the bots' integration tests and image job included, and was merged at 19:50 UTC on a person's word. No approving review is recorded.
- **Ledger for the month: $4.06.** The control run added $0.41 and run 2 $2.36, of which $2.00 is #95's cap, charged because the session reported no cost. Nothing was billed beyond the plan. `LLM_ENABLED` was on from 19:16:34 to 19:19:50 and from 19:26:55 to 19:58:00 UTC.

## Not measured here

- **The bot swarm** (N CI jobs × M bots against a preview environment, per fleet): it needs the preview environments, which come with the promotion and previews work.
- **Cache effects:** every CI job installs its tools without the Actions cache (ADRs 0043, 0044), so warm and cold runs differ only in the runners' own state.
