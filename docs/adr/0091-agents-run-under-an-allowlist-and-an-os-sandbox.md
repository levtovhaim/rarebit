# 0091. Agents run in their own clones in the Linux home, under a permission allowlist and an OS sandbox

- **Status:** accepted
- **Date:** 2026-12-01
- **Deciders:** platform owner

## Context

- **A headless agent runs without a person at a prompt.** Whatever its permissions allow, it does, including when an issue's text tries to steer it (prompt injection).
- **The repository's own checks run repository code:** `make check` runs pre-commit, and `make game` runs npm scripts. An agent that edits the Makefile or a test and then runs `make check` runs code of its choosing. So the tool allowlist alone isn't a boundary.
- **The operator's machine holds what an agent must not reach:**
  - the operator's checkout (its untracked files, its git refs and stashes);
  - the Windows drives under `/mnt` (the Windows profile, its credentials, its startup folder);
  - the home directory's credentials and history;
  - the tool caches the operator's own, unsandboxed `make check` runs from.
- **CLAUDE.md's worktrees share the checkout's `.git`.** For a person's parallel work that's the point. For an agent it would mean the operator's refs, objects and file names in its reach.
- **Rule 2 (CLAUDE.md):** no agent runs infrastructure-changing commands.

## Decision

**Every agent runs `claude -p` in its own clone in the Linux home, `~/.local/share/rarebit-agents/work/<run>/issue-<n>`, cloned from a bare mirror of `main` that `plat` owns. A settings file written by `plat` for that agent (`--settings`) sets two layers.**

1. **Where:**
   - **Its own clone, not a worktree:** its own `.git`, so nothing of the operator's repository is in reach, and nothing it writes in its `.git` reaches the operator's.
   - **On the Linux filesystem, not `/mnt`:** that's also several times faster for `npm ci` and tests.
   - **Its own caches** (`XDG_CACHE_HOME`, `PRE_COMMIT_HOME`, `GOCACHE`, `GOMODCACHE`, npm's and uv's, under `cache/<run>/issue-<n>`). The pre-commit cache is seeded by copying, so an agent's writes never reach a cache the operator's tools run from.
2. **Permissions (what runs at all):** `defaultMode: dontAsk`, so anything not allowed is denied, with no prompt.
   - **Allowed:**
     - reading and editing files in this agent's clone only (`Read(//<clone>/**)`, `Edit(//<clone>/**)`, never a bare `Read` or `Edit`, which matches every path);
     - the make targets that lint and unit-test each area;
     - `git status`, `diff`, `log`, `show`, `add`, `commit`.
   - **Denied explicitly:**
     - `git push`, `gh`, `aws`, `kubectl`, `terraform`, `terragrunt`, `helm`, `docker`, `curl`, `wget`, nested `claude`, web fetch and search;
     - reading `/mnt`, the mirror, the runs' logs, and the home directory's credentials and history.
   - **Also:** `permissions.blockReadsOutsideWorkingDirectories` and `blockWritesOutsideWorkingDirectories` (on the versions that have them), `disableBypassPermissionsMode`, no MCP servers (`--strict-mcp-config`), and a dollar cap and a turn cap on every session (ADR 0092).
3. **The OS sandbox (what the commands that do run can touch):** Claude Code's sandbox (bubblewrap on Linux), with `failIfUnavailable`, so no agent runs unconfined, and no way for the model to ask to leave it.
   - **Reads:** hidden are `/mnt` as a whole, the home directory's credentials and history (`~/.aws`, `~/.ssh`, `~/.kube`, `~/.config/gh`, the App key's folder, `~/.claude`, `~/.gitconfig`, shell history), and everything in the agents' home but this agent's own clone and cache. The model sees this list, so it names no file of the operator's.
   - **Writes:** the clone and this agent's caches, nothing else.
   - **Network:** a strict allowlist of package registries (npm, Go's module proxy, PyPI) and GitHub (pre-commit's hook repository and native's GoogleTest download). No cloud APIs, and no Anthropic API from inside a command.
4. **Settings sources:** `--setting-sources user`. The user-level hooks (the machine's own guards) stay on. The clone's own project settings don't load: their hooks are files the agent can edit, and hooks run outside the sandbox. `--bare`, which drops every hook, is never used.
5. **Version floor:** `plat` refuses a Claude Code older than the version these settings were checked on (2.1.330, where a missing sandbox stops the session). An older one might ignore a setting without a word.
6. **The environment is clean:**
   - `HOME`, and `PATH` with the tools pinned in `main`'s `.mise.toml`, read from a copy `plat` owns. The agent's own `.mise.toml` is never trusted: mise would run its `[env]` outside the sandbox.
   - No user or system git config, and no npm user config.
   - The App's bot as the commits' author.
   - Nothing else: in particular no token, no `AWS_*`, no `KUBECONFIG`.
7. **Issue text is data:**
   - **Who can write it:** only `agent-task` issues opened by an owner, member or collaborator are picked. Only they and maintainers can edit them later, and only people with triage access can label.
   - **Fenced off:** the prompt (`platform/agents/prompt.md`) puts the title and body between a marker made fresh for each run, and says so. The marker is stripped from the text, so the text can't close its own fence.
8. **Processes:** each session runs in its own process group, killed when the session ends, so nothing it started outlives it. Ctrl-C on `plat` stops every session of the run.

## Alternatives considered

| Option | Why not |
|---|---|
| Worktrees of the operator's checkout | The shared `.git` puts the operator's refs, objects and file names in the agent's reach, and its writes in the operator's |
| Permissions only | `make check` runs repository code, so a command the allowlist trusts can do anything the user can |
| `--dangerously-skip-permissions` in a container | A container per agent (image, mounts, auth) is more to build and explain. The sandbox gives the same file and network limits per command, and the permission layer stays |
| The shared tool caches | The operator's own `make check` runs from them, unsandboxed: one planted file and the agent's code runs as the operator |
| Project settings (`.claude/settings.json`) for the agent's limits | The agent can edit them. Settings given with `--settings` come from `plat`, outside the clone |

## Consequences

- **Good:** an agent can change code in its clone and commit, nothing else. A compromised agent's reach is its clone, its caches and a few registries.
- **Bad / risks:**
  - **The sandbox needs bubblewrap and socat** (`sudo apt install -y bubblewrap socat`) and a recent Claude Code. Without them, the run stops instead of weakening.
  - **Each agent fills its own caches:** more downloads and disk (a pre-commit copy is about 60 MB), the price of not sharing.
  - **github.com is reachable from the sandbox** (pre-commit and GoogleTest need it). No GitHub credential exists in the sandbox, so only a credential pasted into an issue could push with it, and only trusted authors' issues are read.
  - **Integration tests, images and local clusters need Docker,** which agents don't get. CI runs those.

## How we'll know it was right

- The runbook's negative controls hold in a live run, and the same agent still passes `make check` and commits. An agent asked to fetch a page, read `/mnt` or `~/.aws`, write outside its clone, or touch another agent's clone is refused.
- No agent session's log shows a command outside the allowlist that ran.
