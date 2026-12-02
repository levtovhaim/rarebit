# 0090. Agents hold no GitHub credential: `plat` checks their commits and publishes them as a GitHub App limited to contents and pull requests

- **Status:** accepted
- **Date:** 2026-12-01
- **Deciders:** platform owner

## Context

- **Many headless Claude Code agents work at once**, one issue each (`plat agents run`). Each needs its commits pushed and a pull request opened.
- **An agent is a process that runs model-written commands.** Whatever credential it holds, a confused or prompt-injected agent can use.
- **This repository's guardrails act on identity and paths:** the `main` ruleset requires a pull request and a green `ci-ok`, CODEOWNERS asks a person to review infra, CI and policy paths, and only a person merges (CLAUDE.md → Review). They hold only if agents can't hold an identity that bypasses them.
- **The admin's own `gh` login can do anything** (settings, rulesets, secrets, merges), so it can't be the agents' identity.
- **Some CI jobs hold credentials and run the pull request's own files:** the plan job takes an AWS role and runs the PR's composite actions and `infra/` code; the comment job installs tools from the PR's `.mise.toml`. Without Workflows permission, a push can't change `.github/workflows/`, but it can change those.
- **The promotion pull requests come from their own App,** which writes `image-tags.yaml` and merges on green. The agents need a different identity, with less power.

## Decision

**A separate GitHub App, `rarebit-agents`, is the agents' identity, and the agents never see its token: `plat` fetches each agent's work, checks it, and publishes it.**

- **The App's permissions:** Contents (read and write) and Pull requests (read and write), plus the Metadata read every App gets. No Workflows, Administration, Secrets, Variables, Actions, Environments or Issues permission; no organization permissions; no webhook. It's installed on this repository alone, and it's no bypass actor in any ruleset.
- **Tokens are minted per publish, narrowed, and revoked:**
  - `plat` signs a JWT with the App's key (RS256, 9 minutes) and asks for an installation token limited to this repository and to `contents: write` + `pull_requests: write`.
  - Before minting, it reads the installation and refuses if it holds anything more or covers any other repository.
  - After minting, it checks the token GitHub returned against the request, and that the installation lists this repository alone.
  - It revokes the token as soon as the pull request is open (`DELETE /installation/token`); unrevoked, it would live an hour.
- **The agent works with no credential at all:** no token, no AWS, kube or cloud settings in its environment, and its sandbox hides the credential folders (ADR 0091). It commits in its own clone.
- **Then `plat`, never the agent's repository, does the publishing:**
  1. **fetches** the agent's branch into its own bare mirror of `main`, after checking that the clone's `.git` is still a real directory and borrows no objects (`objects/info/alternates`);
  2. **checks every new commit:** based on `main`, no merge commits, made by the App's bot (author and committer) after the run started, no symlink or submodule, and **no protected path**;
  3. **scans** them with gitleaks (the version `.mise.toml` pins, with `main`'s rules, never the agent's);
  4. **pushes** from the mirror, with no user or system git config, through a credential helper that reads the token from git's environment (never argv, a URL or a file) and answers for `github.com` only;
  5. **opens the pull request** with the agent's commit message as its text, sanitized (no hidden HTML comments, no control or bidirectional characters, no `@`-mentions that notify, no closing keyword for another issue), marked as the agent's account, and refused if it names a local path.
- **Protected paths:** a commit that touches any of these isn't published; a person makes those changes.
  - **What credentialed CI runs:** `.github/`, `ci/`, `infra/`, `.mise.toml`, `.mise/`, the Makefile, the pre-commit config.
  - **The rules:** `.claude/`, `CLAUDE.md`, the scanner and Renovate configs.
  - **`plat` itself:** `platform/`.
  - **What GitOps deploys from:** `deploy/argocd/`, `deploy/envs/`, and the preview environments' guardrails (`deploy/preview/`: namespace, quota, network policies, Ingress).
- **The App's key** lives in the operator's Linux home (`~/.config/rarebit/`, mode 600; `plat` refuses a key others can read), named by `RAREBIT_AGENT_APP_ID` and `RAREBIT_AGENT_APP_KEY` in `.mise.local.toml`. It's never in git or in an agent's reach.

## Alternatives considered

| Option | Why not |
|---|---|
| The admin's `gh` login for the agents | Full admin: rulesets, secrets, merges. One injected instruction away from all of it |
| A fine-grained personal access token | Tied to a person, lives for months, and its pull requests look like the person's |
| The App's token in the agent's environment (`GH_TOKEN`), the agent pushes | The agent could push any branch, comment anywhere, or push before any check. Holding nothing is simpler to defend |
| Push from the agent's own repository | Its `.git` (config, hooks) is the agent's to change. A planted `insteadOf` or hook would see the token |
| The same App as the promotion pull requests | One identity for two jobs with different trust: promotion PRs merge without a person (they're the one path without a code owner), agent PRs never should |
| Issues write for the App, so agents comment on their issues | Not needed: the pull request links the issue (`Closes #n`). Less power is less to explain |

## Consequences

- **Good:**
  - An agent can't reach GitHub, can't change what credentialed CI runs, and doesn't hold the token that could merge.
  - The token exists for seconds, in `plat`'s process, for one repository.
  - Every agent pull request shows `rarebit-agents[bot]`, so it's obvious which work came from agents.
- **Bad / risks:**
  - **The App's token could merge** a green pull request (`contents: write`; the ruleset requires no approval yet). It's short-lived and revoked after use, and never in an agent's reach. Requiring one approval, with the admin as the bypass actor, closes it (the next step in CLAUDE.md → Review).
  - **The App can still push to any branch except `main`,** the promotion branches (`promote/**`) included. `plat` pushes only `agent/issue-<n>` and `agent/bench-*`, and the promotion job (#107) accepts only the promoter App's pull requests. A ruleset that limits the App to `agent/**` makes that server-side (#106).
  - **The key is long-lived until rotated.** If it leaks: suspend the installation, delete the key, generate a new one (runbook).
  - **Agent pull requests run CI with the pull-request roles** (ADR 0061), like any contributor's, on code a person hasn't read yet. The protected paths keep the credentialed jobs' own files out of the agents' reach.
  - **The protected list is a denylist:** a new credentialed path has to be added to it.

## How we'll know it was right

- An agent commit that touches `.github/`, `ci/`, `infra/` or `.mise.toml` is refused before any push.
- `plat agents run` refuses an App that was given Workflows (or anything else) by mistake.
- The agents' pull requests show `rarebit-agents[bot]` as the author, never the admin.

## Note (2026-12-02)

The protected paths grew, as the same decision applied further: an audit found that an agent could change a value and the check that guards it in one commit. Also protected now: the add-ons' values (`deploy/platform/`, except `deploy/platform/dashboards/`, which only changes what Grafana shows), the shared chart (`deploy/charts/`), the tests that guard them (`deploy/test/`), the local cluster's setup (`deploy/kind/`), and the services' owners and tiers (`catalog/`).
