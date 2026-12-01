# 0090. Agents hold no GitHub credential: `plat` publishes their work as a GitHub App limited to contents and pull requests

- **Status:** accepted
- **Date:** 2026-12-01
- **Deciders:** platform owner

## Context

- **Many headless Claude Code agents work at once**, one issue each (`plat agents run`). Each needs its commits pushed and a pull request opened.
- **An agent is a process that runs model-written commands.** Whatever credential it holds, a confused or prompt-injected agent can use.
- **This repository's guardrails act on identity and paths:** the `main` ruleset requires a pull request and a green `ci-ok`, CODEOWNERS asks a person to review infra, CI and policy paths, and only a person merges (CLAUDE.md → Review). They work only if agents can't hold the identity that bypasses them.
- **The admin's own `gh` login can do anything** (settings, rulesets, secrets, merges), so it can't be the agents' identity.
- **The promotion pull requests come from their own App,** which writes `image-tags.yaml` and merges on green. The agents need a different identity, with less power.

## Decision

**A separate GitHub App, `rarebit-agents`, is the agents' identity, and the agents never see its token: `plat` uses it on their behalf, after the agent has exited.**
- **The App's permissions:** Contents (read and write) and Pull requests (read and write), plus the Metadata read every App gets. No Workflows, Administration, Secrets, Variables, Actions, Environments or Issues permission; no organization permissions; no webhook. It's installed on this repository only.
- **No Workflows permission means GitHub refuses a push that changes `.github/workflows/`**, whatever the agent wrote. CI stays the person's.
- **Tokens are minted per publish and scoped down:** `plat` signs a JWT with the App's key (RS256, 9 minutes) and asks for an installation token limited to this one repository and to `contents: write` + `pull_requests: write`. It lives for at most an hour. Before minting, `plat` reads the installation and refuses if it holds anything more, or covers more repositories than this one. It then checks the token GitHub returned against the request.
- **The agent works with no credential at all:** no `GH_TOKEN`, no AWS, kube or cloud settings in its environment, and the sandbox hides `~/.config/gh`, `~/.aws` and the rest (ADR 0091). It commits locally. Then `plat`:
  1. checks the worktree still points at this repository and sits on `agent/issue-<n>`;
  2. pushes that commit with a credential helper that reads the token from the git process's environment, so the token is never in argv, a URL or a file;
  3. opens the pull request, its title and body taken from the agent's commit message.
- **The App's key** lives in the operator's Linux home (`~/.config/rarebit/`, mode 600; `plat` refuses a key others can read), named by `RAREBIT_AGENT_APP_ID` and `RAREBIT_AGENT_APP_KEY` in `.mise.local.toml`. It's never in git or in an agent's reach.
- **The App is no bypass actor** in any ruleset: its pull requests need `ci-ok` and a person's merge like anyone's.

## Alternatives considered

| Option | Why not |
|---|---|
| The admin's `gh` login for the agents | Full admin: rulesets, secrets, merges. One injected instruction away from all of it |
| A fine-grained personal access token | Tied to a person, lives for months, and its pull requests look like the person's |
| The App's token in the agent's environment (`GH_TOKEN`), the agent pushes | The agent could open pull requests from any branch name, comment anywhere, or push to another agent's branch. Holding nothing is simpler to defend |
| The same App as the promotion pull requests | One identity for two jobs with different trust: promotion PRs merge without a person (they're the one path without a code owner), agent PRs never should |
| Issues write for the App, so agents comment on their issues | Not needed: the pull request links the issue (`Closes #n`). Less power is less to explain |

## Consequences

- **Good:** an agent can't reach GitHub, can't change CI, and can't merge. The token that can push exists for seconds, in `plat`'s process, for one repository. Every agent pull request shows as `rarebit-agents[bot]`, so it's obvious which work came from agents.
- **Bad / risks:**
  - **The App can still push to any branch except `main`,** including a person's branch. `plat` only pushes `agent/issue-<n>` and `agent/bench-*`. A ruleset that limits the App to `agent/**` would make that server-side (a follow-up).
  - **The key is long-lived** until someone rotates it. If it leaks, revoke it in the App's settings and generate a new one (runbook).
  - **The App's pull requests run CI with the pull-request roles** (ADR 0061), like any contributor's.

## How we'll know it was right

- A push from an agent worktree that touches `.github/workflows/` is refused by GitHub.
- `plat agents run` refuses an App that was given Workflows (or anything else) by mistake.
- The agents' pull requests show `rarebit-agents[bot]` as the author, never the admin.
