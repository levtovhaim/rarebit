# Infrastructure as code

The AWS account is Terraform modules, applied by a thin Terragrunt layer. A person applies; CI only plans.

**AWS is on demand.** The game runs on [one server](04-runtime.md), which no Terraform touches: [`platform/server.sh`](../../platform/server.sh) sets it up. The code here is checked on every change and can be applied whenever a person wants a session on EKS ([how](../runbooks/aws-on-demand.md#go-back-to-aws)).

![Prod on AWS, as this code builds it: EKS, Argo CD, Karpenter and the add-ons](../legacy/diagrams/aws-eks/runtime.svg)

## What it is

[`infra/`](../../infra/README.md) has two layers:
- **`infra/modules`:** plain Terraform, each with a README, an example and tests against a mocked AWS provider.
- **`infra/live`:** one directory per unit, one state file per unit. `root.hcl` writes the provider, the backend and the default tags.

| Units | What they hold | Lifetime |
|---|---|---|
| `_global`, what costs nothing | state bucket, CI roles, cost alerts, alert destinations, the teardown trigger's App | always |
| `_global`, what can bill | ECR repositories, backup bucket, audit trail, the domain's zone, the standby page | until a person empties the account ([`aws-empty.sh`](../../platform/aws-empty.sh)) |
| `prod/network` → `eks` → `gitops` | VPC, EKS cluster, Argo CD and the root Application | one work session |

- **State** is in one S3 bucket with native locking and versioning. The account's CloudTrail trail records every read and write of it, with the caller, kept a year.
- **The account ID** comes from the environment, never from git. Every unit refuses any other account.
- **CI** reaches AWS with GitHub OIDC, one role per kind of job, and only while the repository variable `AWS_ENABLED` is `true`. There are no stored keys.
- **Terraform stops at Argo CD.** Everything else in the cluster comes from git ([`platform/env.sh`](../../platform/env.sh) runs the order).

## Why

| Decision | ADR |
|---|---|
| State in S3 with native locking, no lock table | [0032](../adr/0032-terraform-state-in-s3-with-native-locking.md) |
| Plain modules under a thin Terragrunt layer | [0033](../adr/0033-terragrunt-live-layer-over-plain-modules.md) |
| Terraform creates its own state bucket, then migrates into it | [0034](../adr/0034-terraform-creates-its-own-state-bucket.md) |
| Account ID out of git | [0035](../adr/0035-account-id-out-of-git.md) |
| Terragrunt's destroy never runs in `_global` | [0037](../adr/0037-no-terragrunt-destroy-in-global.md) |
| CI roles trusted by exact token claims | [0038](../adr/0038-github-oidc-roles.md) |
| Units with personal data are private from pull request plans | [0042](../adr/0042-private-state-units.md) |
| One audit trail, with data events for the state bucket only | [0158](../adr/0158-one-audit-trail-with-data-events-for-the-state-bucket-only.md) |
| A NAT instance instead of a NAT Gateway | [0046](../adr/0046-vpc-with-a-nat-instance.md) |
| The cluster's shape, with its API open only to the operator | [0047](../adr/0047-eks-cluster-shape.md) |
| Plans and cost estimates as pull request comments | [0062](../adr/0062-terraform-plans-and-infracost-on-pull-requests.md) |
| A unit moved without its state fails the plan | [0173](../adr/0173-the-plan-fails-when-a-unit-moves-without-its-state.md) |
| The plan artifact hides what Terraform marks sensitive | [0179](../adr/0179-plan-artifacts-hide-what-terraform-marks-sensitive.md) |
| The plan artifact hides the code's literals of marked values too | [0181](../adr/0181-plan-artifacts-hide-the-codes-literals-of-marked-values.md) |
| Terraform bootstraps Argo CD, then stops | [0070](../adr/0070-terraform-bootstraps-argo-cd-then-stops.md) |
| AWS on demand, at $0 when it's off | [0186](../adr/0186-aws-on-demand-at-zero-when-off.md) |
| Changes to infrastructure need a person's approval of the exact command | [0007](../adr/0007-infra-changes-by-human-approval.md) |

## How it fails

| Symptom | Runbook |
|---|---|
| A lock is stuck after a crashed run | [a stuck lock](../runbooks/terraform-state.md#a-stuck-lock) |
| Wrong account, or the account variable is missing | [wrong account](../runbooks/terraform-state.md#wrong-account-or-the-variable-is-missing-or-invalid) |
| Bad state after a write | [restore an earlier version](../runbooks/terraform-state.md#restore-an-earlier-state-version) |
| An apply changed AWS but couldn't save state | [save it from `errored.tfstate`](../runbooks/terraform-state.md#an-apply-that-couldnt-save-its-state) |
| A plan wants to create everything that exists, or fails with `a unit moved without its state` | [move or rename a unit](../runbooks/terraform-state.md#move-or-rename-a-unit) |
| CI can't take its role | [github-oidc](../runbooks/github-oidc.md#what-it-means) |
| The plan job says `AWS is off` and passes | expected: [aws-on-demand](../runbooks/aws-on-demand.md#what-it-means) |
| A teardown stops half way | [eks: roll back or escalate](../runbooks/eks.md#roll-back-or-escalate) |

Known limits:
- `prevent_destroy` and the `_global` guard don't replace review: `apply -destroy` gets past the guard.
- A pull request's author controls the plan job, and with it a role that can read the account's configuration. The role is denied secret values and billing data (ADR 0038).
- A unit whose resources are down plans to create everything. That's expected between sessions, and the moved-unit check lets it through: only a removed unit whose state still holds resources fails it (ADR 0173).

## Proof

- **`make infra` needs no AWS credentials.** It validates and tests every module with AWS mocked, validates every unit with a placeholder account ID, and checks that each refuses an empty one.
- **The bootstrap ran for real** on 2026-11-26: first apply on local state, migration into the new bucket, then a plan with no changes ([runbook](../runbooks/terraform-state.md#bootstrap-from-nothing-a-new-account-or-the-bucket-is-gone)).
- **The teardown role was checked against a real run:** its write calls, replayed in IAM's policy simulator, are allowed; the same calls on another environment's or an untagged resource are denied ([ADR 0109](../adr/0109-teardown-role-scoped-by-name-in-iam-and-by-tag-for-the-network.md)).
- **Role trust tests:** each wrong variant of the trust conditions tried by hand failed the module's tests ([runbook](../runbooks/github-oidc.md)).
