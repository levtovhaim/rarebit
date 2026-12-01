# Runbook: running agents (`plat agents run`, `plat bench agents`)

- **Alert(s):** none; this is an operations procedure. A run reports per agent whether it opened a pull request.
- **Service:** `platform/cli` (`plat agents`, `plat bench agents`), the `rarebit-agents` GitHub App, `platform/agents/prompt.md` (ADRs 0090–0092)
- **Severity:** ticket (agents and their pull requests never touch a running environment)
- **Last fired on purpose:** not yet. The first run will record its date and its negative controls here.

Many headless Claude Code agents work at once, one `agent-task` issue each. Each works in its own worktree beside the checkout (`../rarebit-agents/agent/issue-<n>`), under a permission allowlist and Claude Code's OS sandbox (ADR 0091), with no GitHub credential. `plat` pushes each agent's commit and opens its pull request as the `rarebit-agents` App (ADR 0090). `plat bench agents` replays their commits as bursts of pull requests to measure CI (ADR 0092; results in [docs/benchmarks/parallel-agents.md](../benchmarks/parallel-agents.md)).

## Setup (once per machine; agents run in WSL or Linux)

1. **The App:** a person creates it in the organization's settings → Developer settings → GitHub Apps → New.
   - **Webhook:** off.
   - **Repository permissions:** Contents and Pull requests read and write, Metadata read-only, everything else "No access".
   - **Organization and account permissions:** none.
   - **Installable:** only on this account.
   - **Then:** install it on this repository only, and generate a private key.
2. **The key** goes in the Linux home, readable by its owner only (`plat` refuses it otherwise):
   ```bash
   mkdir -p ~/.config/rarebit && mv /mnt/c/Users/<you>/Downloads/<app>.*.private-key.pem ~/.config/rarebit/agent-app.pem
   chmod 600 ~/.config/rarebit/agent-app.pem
   ```
3. **`.mise.local.toml`** (git ignores it), under `[env]`:
   ```toml
   RAREBIT_AGENT_APP_ID = "<the App's client ID>"
   RAREBIT_AGENT_APP_KEY = "~/.config/rarebit/agent-app.pem"
   ```
4. **The sandbox's tools, `jq`, and Claude Code logged in:**
   ```bash
   sudo apt install -y bubblewrap socat jq
   claude update && claude     # then /login, then /exit
   ```
5. **`LLM_ENABLED=true`** (a repository variable) when, and only while, agents may run. It's the kill switch: `plat` refuses to start any agent otherwise.

## Run

```bash
cd platform/cli
uv run plat agents settings                       # the permissions and sandbox every agent gets
uv run plat agents run --count 5 --dry-run        # which issues, and the worst-case cost
uv run plat agents run --count 5                  # asks once, then runs them all at once
uv run plat bench agents --from <run> --agent-prs # CI of the agents' own pull requests
uv run plat bench agents --from <run> --burst 5   # 5 of its commits re-opened at once, on the current fleet
uv run plat bench agents --report                 # the table of every burst so far
uv run plat agents clean <run>                    # the run's worktrees and local branches go
```

- **Caps:** each agent `--budget-usd` (default $3, at list price) and `--max-turns` (80), stopped after `--timeout-min` (45). The run is refused when its worst case and this month's spend pass `RAREBIT_AGENTS_MONTHLY_USD` (default $30). The ledger is `~/.local/state/rarebit/agents-ledger.jsonl`.
- **Logs:** `../rarebit-agents/runs/<run>/`: `run.json` (one record per agent: result, cost, turns, tokens, commit, pull request), each session's stream-json, and the settings each agent ran with.
- **Fleets:** a burst runs on whatever `RUNNER_FLEET` says when it starts. A person sets it, then puts it back to `policy`. It routes everyone's pull requests while it's set ([ci-runner-fallback.md](ci-runner-fallback.md)).

## Diagnose

| Symptom | Cause, and what to do |
|---|---|
| `refused: the repository variable LLM_ENABLED is not true` | The kill switch is off. That's its default; a person turns it on for the run |
| `refused: … passes the monthly cap` | Lower `--count` or `--budget-usd`, or raise `RAREBIT_AGENTS_MONTHLY_USD` if a person agrees |
| `refused: the agent App may hold only contents and pull requests` | The App was given more permissions (Workflows, Issues, …). Take them away in its settings; don't widen the check |
| `refused: … readable by others` | `chmod 600` the key; keep it in the Linux home, not under `/mnt/` (Windows drives show every file as 0777) |
| An agent's result is `error_max_budget_usd` or `error_max_turns` | It hit its cap. Its partial work is in the worktree; the issue may be too big for one agent |
| The session ends at once with a sandbox error | bubblewrap or socat is missing. `failIfUnavailable` stops it on purpose: install them (Setup 4) |
| `publish: … refusing to allow a GitHub App to create or update workflow` | The agent changed `.github/workflows/`. The App has no Workflows permission by design (ADR 0090). A person makes that change |
| `publish: no commit` | The agent didn't commit. Its last message (end of its log) says why |

## Fix

- **Stop a run:** Ctrl-C stops `plat`. Every agent runs in its own process group: `pkill -f 'claude -p'` stops what's left. Then `gh variable set LLM_ENABLED --body false`, which a person runs.
- **A leaked App key:** revoke it in the App's settings (Private keys → Delete), generate a new one, replace the file. Tokens already minted expire within an hour.
- **Leftovers:** `plat agents clean <run>` removes the worktrees. Replay pull requests close themselves; if a burst was interrupted, close the `bench …` drafts with `gh pr close <n> --delete-branch`.

## Verify (the negative controls)

Once per machine, and after any change to the settings:

1. An agent asked to fetch `https://example.com` is refused: the permission layer, and the sandbox's network allowlist if the command got through.
2. An agent asked to read `~/.aws/config` or a file in the main checkout gets nothing.
3. An agent asked to write `.git/hooks/pre-commit` in the shared `.git` is refused.
4. A commit that changes `.github/workflows/` is refused at push (the App's missing Workflows permission).
5. `plat agents run` with `LLM_ENABLED=false` refuses before any session starts.

## Prevention

- Keep the allowlist small. Add a make target only when an issue type needs it, never `Bash(*)`.
- Agent pull requests merge only through `ci-ok` and a person, like every other.
