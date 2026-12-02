# 0114. Agents' model spend is capped at $10 a month by default, `LLM_ENABLED=false` stops a run in progress, and a session without a result is charged its whole cap

- **Status:** accepted; supersedes ADR 0092 in part (its "Money" point: the $30 default, and a switch read only at the start)
- **Date:** 2026-12-02
- **Deciders:** platform owner

## Context

- **ADR 0004 caps LLM spend at about $10 a month.** `plat agents run` defaulted to a $30 monthly cap (ADR 0092), three times that.
- **The kill switch was read once, before a run.** Turning `LLM_ENABLED` off during a run stopped nothing: the sessions ran on until their caps. Ctrl-C stopped them, but only in the terminal `plat` runs in.
- **A signal to `plat` didn't reach the sessions.** Each runs in its own process group (ADR 0091), so a terminal's Ctrl-C reaches only `plat`, which kills them. `kill <plat>` or a closed terminal ended `plat` and left them running, unaccounted.
- **The ledger counted what Claude Code reported.** A session that's killed, times out or crashes never reports, so the ledger counted $0 for exactly the sessions whose spend is least known.
- **The dry run was refused while the switch was off,** so a person couldn't see a run's worst case before deciding to turn the switch on for it.
- **`--max-budget-usd` is checked between turns.** A session can pass its cap by up to one turn (Claude Code reports the real figure).
- **What bills depends on the login.** With a Claude subscription, the sessions use the plan's included usage, and extra usage (paid usage credits) is a setting on the account. With a Console login, they use prepaid API credits. Either way, Claude Code's dollar figures are list-price estimates computed locally.

## Decision

- **The monthly cap defaults to $10** (`DEFAULT_MONTHLY_USD`; `RAREBIT_AGENTS_MONTHLY_USD` still overrides it). A run is refused when its worst case (agents × each one's `--budget-usd`) plus this month's ledger passes it.
- **`LLM_ENABLED` is read again every 30 s while a run goes on.** Any value other than `true` stops the run at once. Three failed reads in a row (no network, `gh` logged out or too old, the variable deleted) count as off: an unreadable switch never keeps a run going, and one network blip doesn't end it.
- **Stopping is the same for every cause** (the switch, Ctrl-C, SIGTERM, SIGHUP, an agent's unexpected error):
  - every session's process group is killed;
  - a session that starts after the stop kills itself;
  - nothing more is published;
  - the record says when and why (`stopped_at`, `stopped_by`).
- **A session that ends without a result is charged its whole cap in the ledger,** or its reported cost if that's higher. The record keeps both figures: `cost_usd` as reported, and `charged_usd`, which the ledger counts.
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

## Consequences

- **Good:**
  - A person can stop every agent from GitHub, within about 30 s.
  - A stopped or crashed run can only overstate the ledger, never understate it.
  - The worst case is in front of the person before the switch is turned on.
- **Bad / risks:**
  - **Up to 30 s of spend after the switch turns off.** Ctrl-C is immediate.
  - **A `gh` call every 30 s** with the operator's login (a variable read, far below the API's rate limit).
  - **A session can still pass its own cap by a turn,** and the ledger lives on one machine. The provider's limit is the only hard one, and the runbook makes setting it a prerequisite.

## How we'll know it was right

- In a live run, `gh variable set LLM_ENABLED --body false` stops every session within a minute, and the record shows `stopped_by`.
- With a Console login, the ledger never shows less than the Console's usage page for the same runs.
