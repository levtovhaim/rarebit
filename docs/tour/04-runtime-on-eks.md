# Runtime on EKS

Where the game runs in AWS, and how the whole environment comes and goes.

![Runtime: the game and its add-ons on EKS](../diagrams/runtime.svg)

## What it is

Prod is an EKS 1.37 cluster in eu-central-1 (Frankfurt). It exists only while it's needed: `plat env up` builds it and `plat env down` removes it. Both call one script, [`platform/env.sh`](../../platform/env.sh).

- **Network:** one VPC across two zones. Nodes and pods are in private subnets. A NAT instance gives them outbound access, and one ALB takes players in: over HTTPS on the project's domain once one is set, otherwise over HTTP on the ALB's own address.
- **Nodes:** one on-demand managed node holds Karpenter and the system pods. Karpenter starts every other node, spot first, under an 8 vCPU ceiling ([NodePool](../../deploy/platform/karpenter-nodes/nodepool.yaml)).
- **Bootstrap:** Terraform makes the network and the cluster, installs Argo CD, and stops. Argo CD deploys the rest from git ([page 5](05-gitops-promotion-previews.md)).
- **State:** room state is in Redis, so any game pod serves any room. Postgres runs on CloudNativePG and writes its backups to S3.
- **Secrets and AWS access:** External Secrets copies passwords from SSM Parameter Store. Pods that call AWS get a role through Pod Identity.

## Why

| Choice | Reason | ADR |
|---|---|---|
| NAT instance, no NAT Gateway | about $7 a month against about $38, if either stayed up | [0046](../adr/0046-vpc-with-a-nat-instance.md) |
| Private nodes, API open to the operator's address only | nothing else reaches the cluster's API | [0047](../adr/0047-eks-cluster-shape.md) |
| One script up and down | the order matters, and a failed check stops the run | [0049](../adr/0049-prod-up-and-down-as-one-script.md) |
| Terraform stops at Argo CD | one way to deploy, the same as on kind | [0070](../adr/0070-terraform-bootstraps-argo-cd-then-stops.md) |
| Write-only secrets in SSM | no value in git, in a plan or in Terraform state | [0071](../adr/0071-secrets-from-ssm-through-external-secrets.md) |
| Karpenter, spot first | capacity follows the pods; on-demand is the fallback | [0072](../adr/0072-karpenter-nodes-spot-first.md) |
| One backup folder per cluster generation | a new cluster restores the last one and never writes over it | [0073](../adr/0073-postgres-backups-by-cluster-generation.md) |
| Nightly teardown from CI | a forgotten cluster stops billing | [0075](../adr/0075-nightly-teardown-from-ci.md), [0109](../adr/0109-teardown-role-scoped-by-name-in-iam-and-by-tag-for-the-network.md), [0151](../adr/0151-teardown-role-needs-the-tag-and-gets-only-its-cleanup-rbac.md) |
| One domain value, HTTPS on the ALB | a link that stays the same every day, TLS where it ends, and one value to set; the zone and certificate outlive prod, and `env.sh up` points the record at each new ALB | [0125](../adr/0125-the-game-on-its-own-domain-over-https.md) |
| A standby page while prod is down | the domain always answers: Route 53 fails over from the ALB to a page on CloudFront and a private bucket, which costs nothing by the hour; `up` writes the PRIMARY record, `down` deletes it | [0161](../adr/0161-a-standby-page-on-the-domain-while-prod-is-down.md) |
| Prod starts that teardown itself | GitHub's schedule created 3 of about 49 scheduled runs; a CronJob in the cluster runs while prod is up | [0118](../adr/0118-prod-starts-its-own-nightly-teardown.md) |
| An alert if prod is still up in the morning | a teardown that never started says nothing; prod's own Prometheus can tell, at no cost, exactly while it exists | [0135](../adr/0135-an-alert-when-prod-is-still-up-in-the-morning.md) |
| Game pods replace their Redis connections themselves; Redis keeps nothing on disk | a failover or a connection that hangs costs a pod a few seconds, not a restart; a disk wouldn't save games, since Redis's pod is replaced, not restarted in place, and its players have given up by the time a volume moves | [0163](../adr/0163-the-game-replaces-its-redis-connections-after-a-failover-or-a-hang.md) |
| A demo, not an always-on product | prod costs only the hours someone uses it; between sessions the game's address shows the standby page (ADR 0161), and the README says so | [0143](../adr/0143-rarebit-is-a-demo.md) |

## Teardown

The ALB, Postgres's volume and Karpenter's nodes are made by controllers inside the cluster, outside Terraform. So they go first, while those controllers still run.

```mermaid
flowchart TD
  night["teardown.yml at 21:17 UTC, started by prod's own CronJob (and GitHub's schedule)"] --> keep{"KEEP_ALIVE_UNTIL later?"}
  keep -->|yes| stay["Prod stays up"]
  keep -->|no| stop
  person["plat env down, by a person"] --> stop["Argo CD stops syncing"]
  stop --> svc["Delete the services; wait for the ALB to go"]
  svc --> backup["Postgres: one last backup to S3"]
  backup --> pg["Delete Postgres and its volume"]
  pg --> nodes["Delete Karpenter's NodePools; wait for its instances"]
  nodes --> dns["Delete the domain's record to the ALB: the standby page answers"]
  dns --> tf["Terraform destroy: Argo CD, cluster, network"]
  tf --> leak{"Leak check: anything left that bills?"}
  leak -->|no| done["Done; Postgres waits in S3"]
  leak -->|yes| fail["The run fails and names it"]
```

## How it fails

| Failure | What happens | Runbook |
|---|---|---|
| The operator's address changed | `env.sh` stops before it touches anything | [eks: what it means](../runbooks/eks.md#what-it-means) |
| Pods stay `Pending`, no new node | NodePool limit, a refused instance type or no spot | [eks: what it means](../runbooks/eks.md#what-it-means) |
| A node goes away | its players reconnect to another pod; a Redis restart ends games in play | [eks: impact on players](../runbooks/eks.md#impact-on-players) |
| Redis fails over, or a game pod's connection to it hangs | the pod replaces its three connections within 2–4 s, unready meanwhile, and is ready again once Redis answers; nothing makes a failover yet (one Redis pod), so a Redis restart still ends games | [game: Fix](../runbooks/game.md#fix) |
| The NAT instance fails | outbound traffic stops until its group replaces it; running pods keep serving | [ADR 0046](../adr/0046-vpc-with-a-nat-instance.md) |
| Postgres doesn't restore | restore from an older generation | [eks: what it means](../runbooks/eks.md#what-it-means) |
| Postgres's last backup fails | an unattended run goes on only with an earlier backup, or keeps the volume | [eks: what it means](../runbooks/eks.md#what-it-means) |
| A teardown stops half way | prod may still bill; run `down` again | [eks: roll back or escalate](../runbooks/eks.md#roll-back-or-escalate) |
| No teardown ran last night | `ProdUpOvernight` posts to Slack between 05:00 and 09:00 UTC | [eks: ProdUpOvernight](../runbooks/eks.md#produpovernight) |
| The domain's certificate isn't issued | `up` stops at `gitops`, before the cluster names the domain | [eks: the domain](../runbooks/eks.md#the-domain) |
| A target group of the ALB has no healthy target | the whole domain shows the standby page until one is healthy again | [eks: the domain](../runbooks/eks.md#the-domain) |

The first run of `teardown.yml` stopped at one EKS add-on. Deleting it made EKS change a Pod Identity association with the role's rights, which the role doesn't have ([postmortem](../postmortems/2026-12-01-teardown-stops-at-the-ebs-add-on.md)).

## Proof

- **Up and down:** about 25 minutes up and about 20 down ([runbook](../runbooks/eks.md)).
- **Cost while up:** about $0.37 an hour with spot nodes, about $0.56 on-demand ([runbook](../runbooks/eks.md)). Up to the load test of 2026-12-01, every up got on-demand nodes, not spot ([load test](../benchmarks/game-load.md#on-eks-2026-12-01)).
- **Teardown with its own role:** the green run of 2026-12-02 made 98 write calls and none was refused ([ADR 0109](../adr/0109-teardown-role-scoped-by-name-in-iam-and-by-tag-for-the-network.md)).
- **Capacity on demand:** in a load test, Karpenter's first new node registered about 30 seconds after pods were pending ([load test](../benchmarks/game-load.md#on-eks-2026-12-01)).
