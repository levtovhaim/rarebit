# 0114. Agents' model spend is capped at $10 a month by default, `LLM_ENABLED=false` stops a run in progress, and a session without a result is charged its whole cap

- **Status:** accepted; supersedes ADR 0092 in part (its "Money" point: the $30 default, and a switch read only at the start)
- **Date:** 2026-12-02
- **Deciders:** platform owner

## Context

- **ADR 0004 caps LLM spend at about $10 a month.** `plat agents run` defaulted to a $30 monthly cap (ADR 0092), three times that.
- **The kill switch was read once, before a run.** Turning `LLM_ENABLED` off during a run stopped nothing: the sessions ran on until their caps. Ctrl-C stopped them, but only in the terminal `plat` runs in.
- **A signal to `plat` didn't reach the sessions.** Each runs in its own process group (ADR 0091), so a terminal's Ctrl-C reaches only `plat`, which kills them. `kill <plat>` or a closed terminal ended `plat` and left them running, unaccounted. A first fix (SIGTERM and SIGHUP raised `KeyboardInterrupt`) failed in review: under `uv run`, plat gets those signals twice, and the second one landed while the first was being handled. The sessions were then left running, or published their work after all, in 9 of 10 tries.
- **The ledger counted what Claude Code reported.** A session that's killed, times out or crashes never reports, so the ledger counted $0 for exactly the sessions whose spend is least known.
- **The dry run was refused while the switch was off,** so a person couldn't see a run's worst case before deciding to turn the switch on for it.
- **`--max-budget-usd` is checked between turns.** A session can pass its cap by up to one turn (Claude Code reports the real figure).
- **What bills depends on the login.** With a Claude subscription, the sessions use the plan's included usage, and extra usage (paid usage credits) is a setting on the account. With a Console login, they use prepaid API credits. Either way, Claude Code's dollar figures are list-price estimates computed locally.

## Decision

- **The monthly cap defaults to $10** (`DEFAULT_MONTHLY_USD`; `RAREBIT_AGENTS_MONTHLY_USD` still overrides it). A run is refused when its worst case (agents × each one's `--budget-usd`) plus this month's ledger passes it.
- **`LLM_ENABLED` is read again every 30 s while a run goes on.** Any value other than `true` stops the run at once. Three failed reads in a row (no network, `gh` logged out or too old, the variable deleted) count as off: an unreadable switch never keeps a run going, and one network blip doesn't end it.
- **Stopping is one idempotent action, whatever asks for it** (the switch; SIGINT, SIGTERM, SIGHUP or SIGQUIT; an unexpected error in plat):
  - it sets the run's stop flag, then kills every session's process group;
  - a session that registers after the kill sees the flag and kills itself;
  - the signal handlers do the stop themselves and raise nothing. They're installed before the first session starts, and stay until the record is written. `uv run` forwards SIGTERM and SIGHUP, so plat can get a signal twice, a millisecond apart, and the second must not cut the first one's work short;
  - plat's main thread wakes every 0.5 s while it waits. Linux hands a process-wide signal to any thread, and Python runs the handler only when the main thread next runs. A signal that lands on a worker thread would otherwise wait out the 30 s poll (1 in 6 tries, measured);
  - nothing more is published: publishing asks again before minting the token and before opening the pull request;
  - the record says when and why (`stopped_at`, `stopped_by`).
- **One agent's failure stays that agent's.** A failed publish (a network error, a 502 when the token is minted) is recorded as "not published", and the other sessions go on.
- **Every session runs under coreutils' `timeout`,** set 2 minutes past `--timeout-min`, so it ends even if plat itself is killed.
- **`gh` calls time out after 20 s.** A hung read of the switch counts as a failed read, so it can't keep the switch from being read again.
- **The ledger can only overstate:**
  - each session's cap is booked (`reserved_usd`) before it starts, and counts until the session's final line replaces it, so a session whose plat died is charged its cap;
  - a session that ends without a readable result is charged its whole cap, or its reported cost if that's higher;
  - the record keeps both figures: `cost_usd` as reported, and `charged_usd`, which the ledger counts.
- **The dry run works with the switch off.** It shows the issues, the worst case and this month's ledger, and says that a real run is refused. The real run still checks the switch first, before anything else.
- **The hard limit is the provider's, not `plat`'s.** `plat`'s caps work on list-price estimates on one machine. The operator also sets the account so that it can't spend past the budget (runbook → Money). On a subscription, extra usage stays off, so nothing is billed past the plan. On a Console account, the credits are prepaid with auto-reload off, and there's a monthly spend limit.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep the switch read-once, stop with Ctrl-C only | Only the person at that terminal can stop a run. The repository variable can be set from anywhere, a phone included |
| Stop at the first failed read of the switch | One network blip would end a run, and the sessions already spent would be wasted |
| Charge a stopped session from the tokens in its log | Needs a price table in `plat` that drifts from the provider's. The whole cap is an upper bound with no table |
| Reserve the worst case in the ledger before a run (so two runs at once can't both pass) | One operator runs one run at a time today; the provider's limit covers the rest |
| A per-turn margin in the worst case | A guess. The ledger records the real figure after each run, and the provider's limit is the hard one |
| Signal handlers that raise `KeyboardInterrupt` (as Ctrl-C does by default) | A second signal during the first one's cleanup ends plat with the sessions still running (the review's finding, reproduced). A handler that stops the run itself and raises nothing has no such window |
| The parent-death signal (`prctl PR_SET_PDEATHSIG`) instead of `timeout` | Needs `preexec_fn` or ctypes in a threaded process. `timeout` is coreutils, and bounds the session on its own |

## Consequences

- **Good:**
  - A person can stop every agent from GitHub, within about 30 s.
  - A stopped or crashed run, even with plat itself killed, can only overstate the ledger, never understate it.
  - The stop paths are tested on real processes: SIGTERM and SIGHUP sent twice a millisecond apart, SIGINT, SIGQUIT, and the switch turned off each leave no session running, a full ledger and nothing published.
  - The worst case is in front of the person before the switch is turned on.
- **Bad / risks:**
  - **Up to 30 s of spend after the switch turns off.** Ctrl-C is immediate.
  - **A `gh` call every 30 s** with the operator's login (a variable read, far below the API's rate limit).
  - **A session can still pass its own cap by a turn,** and the ledger lives on one machine. The provider's limit is the only hard one, and the runbook makes setting it a prerequisite.
  - **If plat is killed outright (SIGKILL), its sessions run on until their own caps or the `timeout`,** and they're charged their reservations. A person can end them sooner (runbook → Fix).
  - **A publish that's already pushing when the run stops** finishes that push (at most 2 minutes), but opens no pull request.

## How we'll know it was right

- In a live run, `gh variable set LLM_ENABLED --body false` stops every session within a minute, and the record shows `stopped_by`.
- With a Console login, the ledger never shows less than the Console's usage page for the same runs.
