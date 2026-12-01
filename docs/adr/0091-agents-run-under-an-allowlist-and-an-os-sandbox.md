# 0091. Agents run under a permission allowlist and an OS sandbox, in worktrees beside the checkout

- **Status:** accepted
- **Date:** 2026-12-01
- **Deciders:** platform owner

## Context

- **A headless agent runs without a person at a prompt.** Whatever its permissions allow, it does, including when an issue's text tries to steer it (prompt injection).
- **The repository's own checks run repository code:** `make check` runs pre-commit, and `make game` runs npm scripts. An agent that edits the Makefile or a test and then runs `make check` runs code of its choosing. So the tool allowlist alone isn't a boundary.
- **Several agents share one machine and one `.git`** (one worktree each), next to the operator's own checkout and credentials.
- **Rule 2 (CLAUDE.md):** no agent runs infrastructure-changing commands.

## Decision

**Every agent runs `claude -p` in its own worktree under `../rarebit-agents/agent/issue-<n>`, with a settings file (`--settings`, written by `plat` per agent) that sets two layers. The user-level hooks stay on.**

1. **Permissions (what runs at all):** `defaultMode: dontAsk`, so anything not allowed is denied, without a prompt.
   - **Allowed:** read, search and edit; the make targets that lint and unit-test each area; and the git commands that look at and record work: `status`, `diff`, `log`, `show`, `add`, `commit`.
   - **Denied explicitly:** `git push`, `gh`, `aws`, `kubectl`, `terraform`, `terragrunt`, `helm`, `docker`, `curl`, `wget`, nested `claude`, and web fetch and search.
   - **The file tools may not read or edit the main checkout, the other runs' logs, or the credential folders in the home directory.**
   - `disableBypassPermissionsMode`, no MCP servers (`--strict-mcp-config`), and a dollar cap and a turn cap on every session (ADR 0092 has the money side).
2. **The OS sandbox (what the commands that do run can touch):** Claude Code's sandbox (bubblewrap on Linux), with `failIfUnavailable`, so no agent runs unconfined, and no way for the model to ask to leave it.
   - **Network:** a strict allowlist of package registries (npm, Go's module proxy, PyPI) and github.com for pre-commit's hook repositories. No cloud APIs, and no Anthropic API from inside a command.
   - **Reads:** everything in the main checkout is hidden except the parts of `.git` that git needs to commit in a worktree (objects, refs, config, HEAD, worktrees). `plat` builds that list from the directory when the run starts, so the settings name no file. The other runs' folders and the home directory's credentials (`~/.aws`, `~/.ssh`, `~/.kube`, `~/.config/gh`, the App key's folder, `~/.claude`) are hidden too.
   - **Writes:** the worktree, the package and pre-commit caches, and git's object store and the agent's own refs in the shared `.git`. **Never `.git/hooks`, `.git/config` or `.git/info`:** a hook or a config line planted there would run, or apply, outside the sandbox, the next time a person or `plat` runs git.
3. **Hooks stay on.** `plat` never passes `--bare` or `--setting-sources`, either of which would drop the user-level hooks. The machine's user-level PreToolUse hooks run in agent sessions as they do in the operator's.
4. **The worktree is a fresh `origin/main`** beside the checkout, never inside it (CLAUDE.md → Worktrees). So no untracked file of the operator's is in it or in any parent folder Claude reads instructions from, and `CLAUDE.md` is the only instruction file the agent loads.
5. **The environment is clean:** `HOME`, `PATH` with the tools pinned in `.mise.toml` (without mise's `[env]`, as in CI), the App's bot as the commits' author, and nothing else. In particular no token, no `AWS_*`, no `KUBECONFIG`.
6. **Issue text is data:** the prompt (`platform/agents/prompt.md`) fences it off and says so. Only issues labeled `agent-task` are picked, and only people with triage access can label. Anyone can open an issue on a public repository; not anyone can make an agent read it.

## Alternatives considered

| Option | Why not |
|---|---|
| Permissions only | `make check` runs repository code, so a command the allowlist trusts can do anything the user can |
| `--dangerously-skip-permissions` in a container | A container per agent (image, mounts, auth) is more to build and explain. The sandbox gives the same file and network limits per command, and the permission layer stays |
| Clones instead of worktrees | Ten copies of the repository and ten fetches. And the rule in CLAUDE.md is worktrees beside the checkout |
| The agent's own settings in the repository (`.claude/settings.json`) | The agent could edit them. Settings given with `--settings` come from `plat`, outside the worktree, and win over project settings |

## Consequences

- **Good:** an agent can change code and commit, nothing else. A compromised agent's reach is its own worktree, the package caches and a few registries.
- **Bad / risks:**
  - **The sandbox needs bubblewrap and socat on the machine** (`sudo apt install -y bubblewrap socat`), and an up-to-date Claude Code for every setting to apply. With `failIfUnavailable`, a missing sandbox stops the run instead of weakening it.
  - **Integration tests, images and local clusters need Docker**, which agents don't get. CI runs those.
  - **Agents share the package caches:** a poisoned npm cache entry could reach another agent. The lockfiles' integrity hashes are the defense, as in CI.

## How we'll know it was right

- In a live run, an agent asked to fetch a page, read `~/.aws` or write `.git/hooks` is refused (the runbook's negative controls). The same agent still passes `make check` and commits.
- No agent session's log shows a command outside the allowlist that ran.
