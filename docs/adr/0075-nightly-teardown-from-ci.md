# 0075. A nightly CI job takes prod down unless KEEP_ALIVE_UNTIL says otherwise, with a role that may remove only what's tagged prod

- **Status:** accepted
- **Date:** 2026-11-30
- **Deciders:** platform owner

## Context

- **Prod costs about $0.37 an hour while it's up** and runs on credits that end with the Free plan (2027-02-26). A day it was left up cost $8.60 and fired the anomaly alert a day later (2026-11-28): the alert is no guard against a forgotten cluster.
- **Taking prod down needs the cluster's API** (ADR 0058, 0070): the services' objects, Postgres's last backup and Karpenter's nodes go through Kubernetes before Terraform destroys anything. The API answers only the operator's address.
- **CI's logs are public,** and a destroy prints what it removes: the operator's IAM user in the access entries, the operator's address in the API's allowed list (ADR 0047).
- **No CI role could change anything outside the registries** (ADR 0038).

## Decision

- **`.github/workflows/teardown.yml`, every night at 21:17 UTC and by hand,** runs `platform/env.sh down --yes`, the same script a person runs.
  - The repository variable `KEEP_ALIVE_UNTIL` (a date and time) skips the nightly run until then; a run started by hand with `force` ignores it.
  - Nothing up (no cluster, no VPC): it stops there.
- **A fourth CI role, `gha-teardown`** (`infra/modules/github-oidc`):
  - trusted only by jobs in the GitHub environment `teardown` (`sub = repo:<owner>@<id>/<repo>@<id>:environment:teardown`), whose deployment rule admits main only, a repository setting the runbook names;
  - reads through ReadOnlyAccess, with the plan role's denies (secret values, account and billing data, data reads, objects outside the state bucket) except the cluster's description and access entries;
  - reads no object but `prod/`'s state (not the cost alerts' state, not a backup), and writes only that;
  - allows only removal verbs (Delete, Detach, Disassociate, Remove, Revoke, Release, plus the API's allowed addresses and the empty policy that deletes a queue's) on resources whose `Env` tag is `prod`, or that have none (a rule inside a tagged security group), and outside IAM only in the environment's region;
  - may change an Auto Scaling group only to empty it (`autoscaling:MaxSize` 0), as Terraform's destroy does: never to start instances;
  - an access entry in the cluster gives it cluster admin (`infra/modules/eks`).
- **Before anything prints them, the job masks** the API's allowed addresses and the access entries' principals; then it adds its runner's own address to the API's allowed list for the run, and a last step that always runs takes it off again while the cluster exists. `env.sh` writes Terraform's output to a file in CI, printing only the summary or the error's first lines.
- **Its destroys don't refresh first** (`-refresh=false` in CI): the role can't read the SSM parameters' values, which a refresh reads.
- **A fresh OIDC token every 2 minutes:** each new Terraform, kubectl or aws process assumes the role from the token file again, and GitHub's token outlives only minutes; the job refreshes the file while the teardown runs, up to its 120-minute limit.
- **`plat doctor` checks the environment's branch rule** (main only), since GitHub makes an environment a job names, unprotected, when it doesn't exist.
- **It runs on the `tf-plan` runner class:** GitHub-hosted, never the vendor's runners, since it holds AWS credentials (`ci/runner-policy.yaml`).

## Alternatives considered

| Option | Why not |
|---|---|
| A reminder (the budget or anomaly alerts) | Arrives a day late, and someone still has to act |
| A Lambda or EventBridge schedule in the account | Can't run Terraform and Kubernetes steps without rebuilding them there; a second teardown to keep in step with `env.sh` |
| Delete the ALB and instances through the AWS API, without the cluster's API | The controllers, still running, make them again; Postgres's last backup needs the cluster |
| An API open to GitHub's address ranges | Thousands of ranges; EKS takes 40 |
| `PowerUserAccess` for the role | Could create anything, anywhere: the job only ever removes prod |

## Consequences

- **Good:** prod never bills past the night unless someone asked; the teardown is tested every night it runs, by the code a person runs.
- **Bad / risks:**
  - **a role in CI can delete prod.** Only main's code, in the protected environment, can take it, and only for what's tagged prod; `_global` (state, registries, backups, CI roles) is tagged `global` and out of reach;
  - **`IfExists` lets it remove untagged resources too:** only removal verbs, and nothing in the account is untagged on purpose;
  - **a permission Terraform's destroy needs but the role lacks stops the run half way,** with prod partly down and still billing: the job fails, and the runbook's leak check finds what's left;
  - **the environment's branch rule is a repository setting, not code:** without it, a workflow run from another branch could take the role. The runbook sets it before the role is applied, and `plat doctor` checks it. Pinning the token's subject to `teardown.yml@refs/heads/main` (`job_workflow_ref`) would close this in IAM itself, but takes a custom subject template for the whole repository, and every CI role's trust policy with it: a follow-up;
  - **cluster admin through its access entry:** it could read every Secret, or start a pod under a controller's service account and act with its AWS role. Only main's reviewed code in the protected environment takes the role, and the cluster is deleted at the end of the run. A Kubernetes role with only the deletes `env.sh down` makes is a follow-up.

## How we'll know it was right

- A run by hand while prod is up ends with the leak check clean (recorded in the pull request); a run while it's down stops at "Nothing of prod is up".
- The run's log shows no IAM user name, home address or account ID.
