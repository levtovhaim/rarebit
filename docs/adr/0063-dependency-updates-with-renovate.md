# 0063. Dependency updates come from Renovate, with a 7-day minimum release age

- **Status:** accepted
- **Date:** 2026-11-30
- **Deciders:** platform owner

## Context

- **Every dependency is pinned by hand** under the 7-day rule (`.claude/skills/dependency-versioning`): npm in three apps, Go modules, GitHub Actions by SHA, base images by digest, Terraform providers, Helm charts, and the tools in `.mise.toml` (#70).
- **Both bots can hold an update back 7 days:** Renovate's `minimumReleaseAge`, Dependabot's `cooldown`.

## Decision

**Renovate, configured in `renovate.json`:**
- a 7-day `minimumReleaseAge` with `internalChecksFilter: strict`, so an update younger than that never gets a pull request;
- Actions pinned to SHAs with the version comment, images pinned by digest, Conventional Commit messages;
- grouped: the Actions in one pull request, npm minor and patch updates per app;
- the add-on charts in `deploy/envs/<env>/platform/` and Argo CD's chart in `deploy/kind/kind.sh` through regex managers;
- helm-unittest left to people: its per-platform checksums in `.mise.toml` are checked against its signing key first (ADR 0057);
- at most 5 open pull requests, on Monday mornings, with a dependency dashboard issue.

Every Renovate pull request runs CI like any other, and the skill's cascade check for npm lockfiles.

## Alternatives considered

| Option | Why not |
|---|---|
| Dependabot | No support for `.mise.toml`, or for a chart version in our own file format |
| Renovate self-hosted in GitHub Actions | Pull requests opened with the workflow's own token don't start CI; it would need a stored token |
| Keep updating by hand | The pins age silently between sessions |

## Consequences

- **Good:** updates arrive as reviewed pull requests, never younger than 7 days but for a known vulnerability's fix.
- **Bad / risks:**
  - **the Renovate app gets write access** to contents, pull requests and workflows: a person installs it, for this repository only;
  - **accepted risk: a Renovate pull request runs CI like any pull request from this repository,** with its roles (`gha-tf-plan`, which reads the account; `gha-ci-pr`, which pushes PR images) and secrets. A compromised Renovate could change a workflow, the Makefile or a unit in its pull request and run it under those roles; a provider bump runs the new provider in the plan before anyone reviews it. Keeping the roles from it would take a customized OIDC subject with the actor (IAM), not a workflow condition, which the pull request itself could edit;
  - **security updates:** Renovate may open a pull request for a known vulnerability before 7 days, as the skill's security exception allows;
  - **the 7-day floor applies to what Renovate bumps, not to the transitive packages a lockfile update pulls in:** the cascade check in the skill still applies;
  - **mise's own binary and hash** (`.github/actions/mise-tools`) stay manual: a version and its hash move together.

## How we'll know it was right

- The dependency dashboard issue lists pending updates, and the first pull requests pass CI.
