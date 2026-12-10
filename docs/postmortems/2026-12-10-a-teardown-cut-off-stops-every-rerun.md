# Postmortem: a teardown cut off part way stops every rerun

- **Date and duration:** 2026-12-10, 10:01–10:50 UTC
- **Type:** incident
- **Authors:** platform
- **Status:** draft

Blameless: describe what the system and the process allowed, not who made a mistake.

## Summary

A `plat env down` run from a workstation died with the machine, a power loss, while Terraform destroyed the cluster. Running the same command again stopped at once: the rerun's check for "the in-cluster cleanup already ran" asked Terragrunt for the gitops unit's state, and Terragrunt refused, because the gitops unit's dependency (eks) had no outputs any more. Prod stayed partly up (the EKS control plane, the NAT instance and the network) until a person released the lock the dead run had left and destroyed the last two units by hand. `env.sh down` now reads each unit's state from S3, skips a unit that's already destroyed, and stops at a lock left behind with the command that releases it.

## Impact

- **Players:** none. The teardown had already taken the game offline, as every teardown does.
- **Data:** none lost. Postgres's last base backup had completed at 09:56:42, before anything was deleted.
- **Cost:** about 45 extra minutes of the control plane and the NAT instance with its address, about $0.11 an hour, so under $0.10.
- **Time:** about 35 minutes of a person's time to diagnose and finish by hand.

## Timeline (UTC)

| Time | Event |
|---|---|
| 09:56:42 | `env.sh down`: Postgres's last base backup completed |
| 10:00:05 | The gitops unit destroyed: its state lists nothing |
| 10:00:08 | `terragrunt destroy` in eks takes the state's lock |
| 10:01:33 | The last write of the eks state, already without outputs. Soon after, the workstation loses power and the run dies |
| 10:20 | Read back: the cluster ACTIVE with no node group, add-on or Pod Identity association, and only the EKS service role's and the node role's access entries. The NAT instance, its Elastic IP and the VPC remain, and so does the lock from 10:00:08 |
| 10:23 | The operator releases the lock: `terragrunt run -- force-unlock -force <ID>` |
| 10:24 | `env.sh down` again: `kubectl` is refused (`Unauthorized`, since the access entries are gone), and the check for a destroyed gitops unit fails, so it stops with `the cluster doesn't answer` |
| 10:25 | `terragrunt state list` in gitops, by hand: `… prod/eks/terragrunt.hcl is a dependency of … prod/gitops/terragrunt.hcl but detected no outputs` |
| 10:30:56 | `terragrunt destroy` in eks, by hand, completes |
| 10:47:51 | `terragrunt destroy` in network, by hand, completes |
| 10:50 | `env.sh status`: none on every line; no lock left in the state bucket |

## Root cause and trigger

**Trigger:** the machine running `env.sh down` lost power in the middle of the eks unit's destroy.

**Root cause:** the rerun path that the postmortem of 2026-12-01 added (when `kubectl` is refused and the gitops unit is already destroyed, go straight to the cluster) checked the gitops unit with `terragrunt state list`. Terragrunt reads the outputs of a unit's dependencies before it runs any command other than `init` and `validate`, the only commands the gitops unit allows mock outputs for. Terraform's destroy drops a unit's outputs from its state early, before the last resources are gone: the eks state, at 78 KB, still listed resources and no outputs. So once a run was cut off during the eks destroy, the check could never succeed, and every rerun stopped. The same holds one unit down: a run cut off during the network destroy leaves a rerun that stops in eks's destroy, on the network unit's missing outputs. The path had been tested only with a stub for Terragrunt, which can't show this.

**A second, smaller cause:** a run that is killed leaves its S3 lock (`<key>.tflock`), and every later run of that unit stops on it. Terraform's message shows the lock but not the command that releases it.

## What went well, what went badly, where we got lucky

- **Went well:**
  - The teardown's order: the backup first, then everything the controllers made, then the cluster. The cut left nothing outside Terraform's state.
  - The lock did its job: no second run could write the eks state while the first one's fate was unknown.
  - `env.sh status` and a read of the state bucket showed exactly what was left, and what it cost.
- **Went badly:**
  - The documented recovery, "run the same command again", didn't work.
  - The stop message blamed the admin address (`is RAREBIT_ADMIN_CIDR still your address?`), not the check that actually failed.
- **Lucky:** the cut came after the backup and after the controllers' resources were gone. A cut earlier still left `kubectl` working, which that rerun path handles.

## Action items

| Action | Type (prevent / detect / mitigate) | Owner | Issue |
|---|---|---|---|
| `env.sh down` reads each unit's state from S3, not through Terragrunt, and skips a unit whose state lists no managed resource, so a rerun goes on from where the last run stopped | mitigate | platform | this PR |
| `env.sh down` checks every unit's lock before it deletes anything, and stops at one with the exact `force-unlock` command and a word on runs that may still hold it (an up, the teardown in CI); it never releases a lock itself (rule 2) | mitigate | platform | this PR |
| When `kubectl` is refused, the stop message says whether the gitops unit's state couldn't be read or still lists resources, not only the admin address | detect | platform | this PR |
| Tests: a destroyed unit is skipped; a unit with resources, a half-destroyed one (data sources beside a resource) or one with no state is destroyed; a lock stops it; only a well-formed lock ID reaches the printed command; `env.sh` and `infra/live/root.hcl` agree on where the state is. Each new check was mutated once to show a test catches it | detect | platform | this PR |
| Runbook: "a down that was cut off", and how to check a unit's state by hand when Terragrunt reports `detected no outputs` | mitigate | platform | this PR |
