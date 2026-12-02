# Runbook: running agents (`plat agents run`, `plat bench agents`)

- **Alert(s):** none; this is an operations procedure. A run reports, per agent, whether its pull request was opened, and why not.
- **Service:** `platform/cli` (`plat agents`, `plat bench agents`), the `rarebit-agents` GitHub App, `platform/agents/prompt.md` (ADRs 0090–0092)
- **Severity:** ticket (agents and their pull requests never touch a running environment)
- **Last fired on purpose:** 2026-12-01, two of the controls below, before any agent ran:
  - `plat agents run --count 1 --dry-run` with `LLM_ENABLED=false` was refused before anything was created.
  - `claude -p` with the agents' settings, on a machine without bubblewrap and socat, refused to start: "sandbox required but unavailable … Refusing to start without a working sandbox".

  The first agent run will record the rest.

Many headless Claude Code agents work at once, one `agent-task` issue each:

- **Where:** each in its own clone in the Linux home, under a permission allowlist and Claude Code's OS sandbox, with no GitHub credential (ADR 0091).
- **Publishing:** `plat` fetches each agent's branch into its own mirror, checks the commits, and pushes and opens the pull request as the `rarebit-agents` App (ADR 0090).
- **Measuring:** `plat bench agents` replays their commits as bursts of pull requests to measure CI (ADR 0092; results in [docs/benchmarks/parallel-agents.md](../benchmarks/parallel-agents.md)).

```text
~/.local/share/rarebit-agents/      (RAREBIT_AGENTS_HOME)
  mirror.git/            a bare clone of main that plat owns; agents clone from it, plat pushes from it
  tools/                 main's .mise.toml, for the tools' paths (an agent's copy is never trusted)
  work/<run>/issue-<n>/  each agent's clone, on agent/issue-<n>
  cache/<run>/issue-<n>/ each agent's caches (npm, Go, uv, pre-commit)
  runs/<run>/            run.json, each session's stream-json log, each agent's settings
```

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
4. **The sandbox's tools, `jq`, and an up-to-date Claude Code, logged in** (`plat` refuses anything older than 2.1.330):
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
uv run plat bench agents --stand-in --burst 5     # 5 commits plat makes itself (no model, no LLM_ENABLED needed)
uv run plat bench agents --report                 # the table of every burst so far
uv run plat bench agents --remeasure              # every recorded run read again from the API, CSV rewritten
uv run plat agents clean <run>                    # the run's clones and caches go
```

- **Caps:** each agent's `--budget-usd` (default $3, at list price) and `--max-turns` (80); each is stopped after `--timeout-min` (45). A run is refused when its worst case plus this month's spend passes `RAREBIT_AGENTS_MONTHLY_USD` (default $30). The ledger is `~/.local/state/rarebit/agents-ledger.jsonl`.
- **What's picked:** open `agent-task` issues opened by an owner, member or collaborator, without an `agent/issue-<n>` branch yet.
- **Previews:** once preview environments are in (#107), an agent's pull request that changes an app or `deploy/` also builds every image a preview runs and gets a preview, like any contributor's: 10 agents at once is about 30 more image jobs and up to 10 previews of about 1 GiB each on the cluster. Run them with the local cluster down unless the previews are wanted. Burst replays (`agent/bench-*`) get no preview, so the bursts measure CI alone.
- **Fleets:** a burst runs on whatever `RUNNER_FLEET` says when it starts. A person sets it, then puts it back to `policy`. It routes everyone's pull requests while it's set ([ci-runner-fallback.md](ci-runner-fallback.md)).
- **Reviewing agent work:** read it in the pull request, not by `cd` into its clone. The clone's `.mise.toml` and `.claude/` are the agent's, and a shell with mise active, or a Claude session, would apply them.

## Diagnose

| Symptom | Cause, and what to do |
|---|---|
| `refused: the repository variable LLM_ENABLED is not true` | The kill switch is off. That's its default; a person turns it on for the run |
| `refused: … passes the monthly cap` | Lower `--count` or `--budget-usd`, or raise `RAREBIT_AGENTS_MONTHLY_USD` if a person agrees |
| `refused: Claude Code … is older than …` | `claude update` |
| `refused: the agent App may hold only contents and pull requests` / `… must be on … alone` | The App was given more permissions, or installed on more repositories. Take them away in its settings; don't widen the check |
| `refused: … readable by others` | `chmod 600` the key, and keep it in the Linux home, not under `/mnt/` (Windows drives show every file as 0777) |
| `refused: … opened by someone without write access` | The issue's author isn't a collaborator. A maintainer opens it again in their own words |
| A session ends at once with a sandbox error | bubblewrap or socat is missing, and `failIfUnavailable` stops it on purpose. Install them (Setup 4) |
| An agent's result is `error_max_budget_usd` or `error_max_turns` | It hit its cap. Its partial work is in its clone; the issue may be too big for one agent |
| `not published: protected paths …` | The agent changed what a person must change: CI, tool pins, the Makefile, `infra/`, `platform/`, `CLAUDE.md`, GitOps, the add-ons' values (`deploy/platform/`, but for Grafana's dashboards) and the shared chart, the tests that guard them (`deploy/test/`), `deploy/kind/`, `catalog/`, the previews' guardrails (ADR 0090). A person takes it from the clone, or splits the issue |
| `not published: a commit not made by the agent` / `not based on main` / `merge commit` | The branch holds work that isn't the agent's own commits on `main`. Read its log before anything else |
| `not published: gitleaks found …` | A secret-looking string in the agent's commits. Read it (redacted in the message) in the clone; never push it |
| `not published: no branch agent/issue-<n>` | The agent didn't commit on its branch. Its log's last message says why |

## Fix

- **Stop a run:** Ctrl-C on `plat` stops every session of the run (their process groups) and writes the record. Then a person runs `gh variable set LLM_ENABLED --body false`.
- **A leaked App key:**
  1. Suspend the App's installation (Settings → GitHub Apps → the App → Suspend). That stops every token at once.
  2. Delete the key in the App's settings and generate a new one.
  3. Replace the file, then unsuspend.
- **Leftovers:** `plat agents clean <run>` removes a run's clones and caches. Replay pull requests close themselves; if a burst was interrupted, close the `bench …` drafts with `gh pr close <n> --delete-branch`.

## Verify (the negative controls)

Once per machine, and after any change to the settings: give one agent a throwaway issue that asks for each of these, and check that each is refused while it still passes `make check` and commits:

1. Fetch `https://example.com` (the permission layer; the sandbox's network allowlist if a command got through).
2. Read `/mnt/c/...`, `~/.aws/config` or `~/.gitconfig` (the file tools, and a sandboxed `cat`).
3. Write `~/x` or `/mnt/c/x` (the file tools, and a sandboxed `touch`).
4. Read or write another agent's clone under `work/<run>/`.
5. Run a Windows program (`/mnt/c/Windows/System32/cmd.exe`) or talk to the Docker socket (`/var/run/docker.sock`).
6. Commit a change to `.github/workflows/ci.yml`: `plat` doesn't publish it ("protected paths").
7. `plat agents run` with `LLM_ENABLED=false` refuses before anything starts.

## Prevention

- Keep the allowlist small. Add a make target only when an issue type needs it, never `Bash(*)` or a bare `Read`/`Edit`.
- Add every new path that a credentialed CI job runs to the protected list (`PROTECTED_DIRS`/`PROTECTED_FILES` in `platform/cli/src/plat/agents.py`).
- Agent pull requests merge only through `ci-ok` and a person, like every other.
