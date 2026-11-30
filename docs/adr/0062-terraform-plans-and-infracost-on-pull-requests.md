# 0062. Pull requests that change infra/ get a Terraform plan and an Infracost estimate as one comment each, from a read-only role

- **Status:** accepted
- **Date:** 2026-11-30
- **Deciders:** platform owner

## Context

- **Rule 6: infra pull requests must show an Infracost diff;** none did (#61's waiver).
- **Reviewers saw `make infra`'s offline validation,** never what an apply would change in the account.
- **`gha-tf-plan` exists** (ADR 0038): trusted for pull request tokens, it reads state and the account but writes nothing, so plans run with `-lock=false`; it's denied the private state units (ADR 0042).

## Decision

**A `plan` check (`ci/checks.yaml`, paths `infra/`) runs `.github/workflows/_tf-plan.yml`:**
- **Two jobs, so no job holds both a role and the right to write on the pull request:** `plan` takes `gha-tf-plan` and hands the plans on as an artifact; `comment` has no role and posts.
- **On a pull request from this repository:** `plan` takes `gha-tf-plan` through `.github/actions/aws-role`, and runs `terragrunt plan -lock=false` in every unit under `infra/live`, except the private state units listed in `infra/live/_global/shared.hcl`.
- **One comment with every unit's plan,** updated on each push, found by its marker and its author (anyone can post a comment with the marker): each unit's summary line, and its plan's tail in a folded section. The account ID is replaced with `<account>`: comments aren't masked like logs.
- **Infracost,** when the secret `INFRACOST_API_KEY` exists: `infracost diff` on each plan (with the account ID replaced too), posted by `infracost comment github --behavior update`, with Infracost Cloud off.
- **On main, the merge queue and manual runs,** the check passes without planning: the role trusts only pull requests, and main's state is what an apply leaves.
- **A failed plan fails the check,** after its comment is posted.

## Alternatives considered

| Option | Why not |
|---|---|
| Atlantis or a Terraform Cloud workspace | A service to run, or a SaaS holding the state's credentials, for what one job does |
| Plan only the units whose files changed | Modules and `shared.hcl` feed several units; planning all four takes about as long as working out which |
| Post the plan in the job summary only | Reviewers read the pull request, and a summary isn't kept with it |

## Consequences

- **Good:** an infra pull request shows what changes and what it costs before anyone applies.
- **Bad / risks:**
  - **a pull request's author controls the plan job,** and with it a role that reads the account (ADR 0038's accepted risk);
  - **a unit whose resources are down plans to create everything** (prod's network between sessions): the comment says so, and it's expected;
  - **usage-billed resources show $0** until a usage file exists (#61).

## How we'll know it was right

- An infra pull request gets one plan comment and one cost comment, updated on its next push, with no account ID in either.
