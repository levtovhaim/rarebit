# 0072. Karpenter starts the nodes, spot first, on the instance types the account's plan allows; one managed node holds the system pods

- **Status:** accepted; supersedes ADR 0047 in part (two on-demand managed nodes for everything)
- **Date:** 2026-11-30
- **Deciders:** platform owner

## Context

- **Prod ran on two on-demand `c7i-flex.large` nodes in a managed node group** (ADR 0047): the capacity was fixed, whether the cluster needed one node or three.
- **The account is on AWS's Free plan,** which launches only certain instance types. In eu-central-1, `describe-instance-types --filters free-tier-eligible=true` lists `c7i-flex.large` (2 vCPU, 4 GiB) and `m7i-flex.large` (2 vCPU, 8 GiB) as the x86 types big enough for these pods, both offered on-demand and spot (2026-11-30). Whether the plan lets the account launch spot is not documented.
- **The spot vCPU quota was raised to 32** (Phase 0), the on-demand one to 16.
- **Karpenter can't run on a node it started:** it would have nothing to start its replacement.

## Decision

- **The managed node group keeps one on-demand node** (`node_count = 1`): Karpenter, CoreDNS and the EBS CSI controller run there.
- **Karpenter 1.15.3** (chart from `oci://public.ecr.aws/karpenter`, in its own namespace and Argo CD project) starts every other node. Its AWS side is Terraform's (`infra/modules/eks`, the `karpenter` submodule of terraform-aws-modules/eks): its role through Pod Identity, the nodes' role and access entry, and the SQS queue EventBridge sends spot interruptions, rebalance hints and state changes to.
- **One EC2NodeClass** (`deploy/platform/karpenter-nodes`): Amazon Linux 2023's EKS image pinned by release (`al2023@v20261119`), the private subnets and the nodes' security group by the `karpenter.sh/discovery` tag, IMDSv2 with one hop, an encrypted 20 GiB gp3 disk, and the project's tags.
- **One NodePool** (the platform owner's choice, in its file): which capacity types and instance types, how long a node may live, the CPU and memory ceiling, and when Karpenter consolidates.
- **The teardown deletes the NodePools and EC2NodeClasses before the cluster** (`platform/env.sh down`): Karpenter drains and terminates its instances, then removes the instance profile it made, which would otherwise stop the node role's deletion.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep the fixed managed node group | Pays for its largest size all the time; no spot |
| Cluster Autoscaler on managed node groups | Scales a group of one instance type it was given; slower, and each mix of capacity and types is another group |
| EKS Auto Mode | A per-instance management fee on top of EC2, and the controllers it runs aren't the ones a self-managed cluster uses |
| Karpenter on Fargate | Fargate isn't on the Free plan's list, and a second compute type for one pod |
| Bottlerocket nodes | A smaller, immutable OS; AL2023 is what the managed node already runs, so one image family to patch |

## Consequences

- **Good:**
  - capacity follows the pods: one node when little runs, more under load, and back down when consolidation finds room;
  - spot where the account allows it, on-demand when it doesn't, or when spot is short;
  - nodes are replaced on a schedule (`expireAfter`), so none runs an old image for long.
- **Bad / risks:**
  - **a spot node can go with two minutes' notice:** Karpenter drains it on the interruption message, and the game's players reconnect to another pod (resume tokens, ADR 0020);
  - **Karpenter's instances are outside Terraform's state,** like the ALB: a teardown that skips the cluster's API leaves them running. `env.sh down` waits until none is left, and the leak check looks for any instance;
  - **one managed node:** while it restarts, nothing new is scheduled onto a new node, though everything already running keeps running.

## How we'll know it was right

- On `up`, the services' pods run on nodes Karpenter started (`kubectl get nodes -L karpenter.sh/capacity-type`), and the capacity type it chose is recorded in the pull request.
- On `down`, no Karpenter instance and no instance profile is left.
