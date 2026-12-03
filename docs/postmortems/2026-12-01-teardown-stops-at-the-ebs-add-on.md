# Postmortem: the teardown workflow stops at the EBS CSI add-on

- **Date and duration:** 2026-12-01, 15:59–16:45 UTC
- **Type:** incident
- **Authors:** platform
- **Status:** draft

Blameless: describe what the system and the process allowed, not who made a mistake.

## Summary

The first run of `teardown.yml` from `main` (ADR 0075) stopped while Terraform destroyed the cluster: EKS refused to delete the EBS CSI driver add-on with the teardown role's rights. The second run stopped at once: the first had already deleted the cluster's access entries, so `kubectl` no longer got in. Prod stayed half up (the control plane, one node, the NAT instance and the network) until a person destroyed the last two units. The add-on is now deleted without `preserve`, a rerun after a cluster destroy that stopped part way goes straight to Terraform, and the workflow's log shows Terraform's error lines.

## Impact

- No players: prod had no traffic at the time.
- Cost: about 40 more minutes (16:05–16:45) of the control plane, one node and the NAT instance, about $0.15 by `docs/cost.md`'s rates.
- The teardown isn't proven yet: the role took down the services, the ALB, Postgres (after its last backup), Karpenter's nodes, Argo CD and four of the five add-ons, and a person did the rest. The next up and teardown, with these fixes, is the proof.

## Timeline (UTC)

| Time | Event |
|---|---|
| 15:59:43 | `teardown.yml` started by hand on `main`. |
| 16:01:56 | Postgres's last backup completed; the services, the ALB, Postgres's volume and Karpenter's nodes went. |
| 16:03:36 | Argo CD and the bootstrap gone; Terraform starts destroying the cluster unit. |
| 16:04:00 | `eks:DeleteAddon` on `aws-ebs-csi-driver` (with `preserve`) refused; inside it, EKS's own `eks:UpdatePodIdentityAssociation` with the role's rights refused. |
| 16:05:17 | `terragrunt destroy failed in eks`; the log printed no error line. |
| 16:05:30 | The run failed. CloudTrail (events by the run's session name) showed the two refused calls. |
| about 16:23 | The add-on deleted by hand, without `preserve`: its Pod Identity association went with it. |
| 16:24:15 | `teardown.yml` again. |
| 16:25:27 | It stopped at its first step: `kubectl` was refused credentials (the access entries were gone). |
| 16:39:09 | The eks unit destroyed by hand (`terragrunt destroy`, administrator's rights): the cluster is deleted. |
| 16:44:54 | The network unit destroyed by hand: the VPC is deleted. |
| 16:45 | `platform/env.sh status`: nothing that bills by the hour is left; read back by hand too. |

## Root cause and trigger

- **The add-on was deleted with `preserve`.** The EKS module's add-ons default to `preserve = true`: EKS keeps the add-on's software and its Pod Identity association, and to keep the association it updates it, with the caller's rights. That needs `eks:UpdatePodIdentityAssociation` and, by AWS's reference, `iam:PassRole` for `pods.eks.amazonaws.com`. The teardown role only removes and never passes a role (ADR 0075), so the call failed. The EBS CSI driver is the only add-on with a Pod Identity association, which is why the four other add-ons went.
- **Why the rerun couldn't go on:** Terraform deletes the cluster's access entries before the cluster, and the first run had got that far. `platform/env.sh down` began every run with `kubectl`, which the cluster now refused, for the role and for a person alike, although everything `kubectl` was there for had already gone.
- **Why nothing caught it before:** every earlier teardown ran with an administrator's rights (`plat env down` on a person's machine). This was the role's first destroy of the cluster unit.
- **Why the log showed nothing:** in CI, `platform/env.sh` sends Terraform's output to a file and prints the lines that start with `Error`. Terragrunt 1.x prefixes each Terraform line (`18:20:10.211 STDERR terraform: Error: ...`), so the match found nothing.

## What went well, what went badly, where we got lucky

- **Well:** the destroy stopped cleanly, and the run said which unit and step. CloudTrail named the refused calls within minutes.
- **Badly:** the log said "the error's first lines are above" and showed none.
- **Lucky:** it happened in a run someone was watching, not at 21:17 UTC with nobody watching. The nightly run would have left prod half up until morning.

## Action items

| Action | Type (prevent / detect / mitigate) | Owner | Issue |
|---|---|---|---|
| `preserve = false` on the EBS CSI add-on (`infra/modules/eks`), so EKS deletes its association with it | prevent | platform | this PR |
| `env.sh down`: when `kubectl` is refused and the gitops unit's state is empty, the in-cluster cleanup already ran, so go straight to the cluster | mitigate | platform | this PR |
| `env.sh` matches Terraform's lines after Terragrunt's prefix, for both the error and the "complete" line | detect | platform | this PR |
| Runbook: find a refused call in CloudTrail by the run's session name | mitigate | platform | this PR |
| Prove the whole teardown with the role on the next up | detect | platform | done 2026-12-02: [teardown run](https://github.com/levtovhaim/rarebit/actions/runs/46823809141), and again with the narrowed role (ADR 0109) in [this run](https://github.com/levtovhaim/rarebit/actions/runs/46909733272) |
