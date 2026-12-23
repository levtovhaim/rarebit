# Legacy: the game on AWS EKS

From 2026-11-27 to 2026-12-23, the game ran on a Kubernetes cluster in AWS that was brought up for a work session and taken down after it. It now runs on one rented server, all the time, for a fixed price ([ADR 0187](../adr/0187-an-always-on-environment-on-one-rented-server.md)). The AWS side is switched off to save money, not removed: the code, the scripts and the runbooks are in the repository, and one person can start it again ([how](#start-it-again)).

> Nothing here describes what runs today. For that, see [the tour](../tour/04-runtime.md).

![Prod at runtime on AWS: EKS, Argo CD, Karpenter, External Secrets, Postgres with S3 backups, Kyverno, Prometheus, Alertmanager and KEDA](diagrams/aws-eks/runtime.svg)

The other pictures of that time: [delivery](diagrams/aws-eks/delivery.svg), [CI, runners and agents end to end](diagrams/aws-eks/ci-end-to-end.svg) ([PNG](diagrams/aws-eks/ci-end-to-end.png)), and [their draw.io source](diagrams/aws-eks/rarebit-platform.drawio).

## Why it moved

| | On AWS | On the server |
|---|---|---|
| Price | about $0.37 to $0.56 an hour, so about $270 to $410 for a whole month | EUR 8.49 a month plus VAT |
| When people can play | while a session is up; otherwise the domain showed a standby page | always |
| When a machine dies | another node takes over | the game is down until the server is back |
| More players than one machine holds | KEDA adds game pods, Karpenter adds nodes | a bigger server |

The game is small enough for one machine, and it's more use online than resilient. For a game that has to survive a dead machine or grow by itself, the AWS side is the better design, which is one reason it's kept.

## How it worked

Prod was an EKS 1.37 cluster in eu-central-1 (Frankfurt). `plat env up` built it and `plat env down` removed it. Both call one script, [`platform/env.sh`](../../platform/env.sh).

- **Network:** one VPC across two zones. Nodes and pods were in private subnets. A NAT instance gave them outbound access, and one ALB took players in: over HTTPS on the project's domain, or over HTTP on the ALB's own address when no domain is set.
- **Nodes:** one on-demand managed node held Karpenter and the system pods. Karpenter started every other node, spot first, under an 8 vCPU ceiling ([NodePool](../../deploy/platform/karpenter-nodes/nodepool.yaml)).
- **Bootstrap:** Terraform made the network and the cluster, installed Argo CD, and stopped. Argo CD deployed the rest from git, as it does on the server today ([tour page 5](../tour/05-gitops-promotion-previews.md)).
- **State:** room state was in Redis, so any game pod served any room. Postgres ran on CloudNativePG and wrote its backups to S3, and each new cluster started from the last one's.
- **Secrets and AWS access:** External Secrets copied passwords from SSM Parameter Store. Pods that called AWS got a role through Pod Identity.

### The decisions behind it

They hold whenever AWS is on.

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
| Prod starts that teardown itself | GitHub's schedule created 3 of about 49 scheduled runs; a CronJob in the cluster runs while prod is up | [0118](../adr/0118-prod-starts-its-own-nightly-teardown.md) |
| An alert if prod is still up in the morning | a teardown that never started says nothing; prod's own Prometheus can tell, at no cost, exactly while it exists | [0135](../adr/0135-an-alert-when-prod-is-still-up-in-the-morning.md) |
| One domain value, HTTPS on the ALB | a link that stays the same every day, TLS where it ends, and one value to set; `env.sh up` points the record at each new ALB | [0125](../adr/0125-the-game-on-its-own-domain-over-https.md) |
| A standby page while prod is down | Route 53 fails over from the ALB to a page on CloudFront and a private bucket, which costs nothing by the hour | [0161](../adr/0161-a-standby-page-on-the-domain-while-prod-is-down.md) |
| A demo, not an always-on product | prod on AWS costs only the hours someone uses it. The server's price is fixed, so the game stays up there ([ADR 0190](../adr/0190-the-docs-describe-the-server-and-keep-aws-as-legacy.md)) | [0143](../adr/0143-rarebit-is-a-demo.md) |

### The teardown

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

## What worked well

- **An environment from nothing in one command:** about 25 minutes up and about 20 down ([runbook](../runbooks/eks.md)).
- **Capacity on demand:** in the load test of 2026-12-01, 600 players reached 6 ready game pods in 90 seconds. Karpenter's first new node registered about 30 seconds after pods were pending ([load test](../benchmarks/game-load.md#on-eks-2026-12-01)).
- **No stored key anywhere:** CI and the pods took short-lived roles.
- **A teardown with its own narrow role:** the green run of 2026-12-02 made 98 write calls and none was refused ([ADR 0109](../adr/0109-teardown-role-scoped-by-name-in-iam-and-by-tag-for-the-network.md)).

## What didn't

- **It was off most of the time.** Nobody could play between sessions.
- **Spot never came.** Up to the load test of 2026-12-01, every bring-up got on-demand nodes, which is the higher of the two prices above ([load test](../benchmarks/game-load.md#on-eks-2026-12-01)).
- **Taking it down was the hard part.** Two of the four [postmortems](../postmortems/) are about it: a teardown that [stopped at one EKS add-on](../postmortems/2026-12-01-teardown-stops-at-the-ebs-add-on.md), and one that was [cut off and then refused to run again](../postmortems/2026-12-10-a-teardown-cut-off-stops-every-rerun.md). A third is about [the load balancer's controller](../postmortems/2026-12-08-the-game-never-reaches-the-alb.md).

## What's still here, and works

| Part | Where | State |
|---|---|---|
| Terraform modules and the Terragrunt units | [`infra/`](../../infra/README.md) | checked on every change with no AWS account: `make infra` |
| Up, down and status in one script | [`platform/env.sh`](../../platform/env.sh), `plat env up` and `down` | tested by `make check` against stand-ins for AWS |
| Prod's settings and add-ons | [`deploy/envs/prod`](../../deploy/envs/prod/) | rendered and checked by `make deploy`; promotions still pin its images |
| The nightly teardown | [`teardown.yml`](../../.github/workflows/teardown.yml) | says `AWS is off` and passes until AWS is switched on |
| Plans and cost estimates on pull requests | [`_tf-plan.yml`](../../.github/workflows/_tf-plan.yml) | the same |
| Runbooks | [EKS](../runbooks/eks.md), [Terraform state](../runbooks/terraform-state.md), [CI and AWS](../runbooks/github-oidc.md), [cost alerts](../runbooks/cost-alerts.md) | current |

Two things differ from the picture above when it's started today. The images come from GitHub's container registry, not ECR ([ADR 0185](../adr/0185-images-are-public-packages-on-githubs-container-registry.md)). And prod answers on its load balancer's own address over plain HTTP, since the domain belongs to the server ([ADR 0186](../adr/0186-aws-on-demand-at-zero-when-off.md)).

## Start it again

A person does this. The server isn't touched, so both can run side by side. The steps are in the runbook [AWS on demand](../runbooks/aws-on-demand.md#go-back-to-aws). In short:

1. Check the account and apply the foundation units again, if they were emptied.
2. Let CI use AWS: set the repository variable `AWS_ENABLED` to `true`. Without it, `env.sh up` refuses to start, because the nightly teardown would be off too.
3. `plat env up`, and `plat env down` at the end of the session.
4. When the sessions are over, switch `AWS_ENABLED` off again and [empty the account](../runbooks/aws-on-demand.md#empty-the-account), so that it costs $0.

## How it fails

| Failure | What happens | Runbook |
|---|---|---|
| The operator's address changed | `env.sh` stops before it touches anything | [eks: what it means](../runbooks/eks.md#what-it-means) |
| Pods stay `Pending`, no new node | NodePool limit, a refused instance type or no spot | [eks: what it means](../runbooks/eks.md#what-it-means) |
| A node goes away | its players reconnect to another pod; a Redis restart ends games in play | [eks: impact on players](../runbooks/eks.md#impact-on-players) |
| The NAT instance fails | outbound traffic stops until its group replaces it; running pods keep serving | [ADR 0046](../adr/0046-vpc-with-a-nat-instance.md) |
| Postgres doesn't restore | restore from an older generation | [eks: what it means](../runbooks/eks.md#what-it-means) |
| Postgres's last backup fails | an unattended run goes on only with an earlier backup, or keeps the volume | [eks: what it means](../runbooks/eks.md#what-it-means) |
| A teardown stops half way | prod may still bill; run `down` again | [eks: roll back or escalate](../runbooks/eks.md#roll-back-or-escalate) |
| No teardown ran last night | `ProdUpOvernight` posts to Slack between 05:00 and 09:00 UTC | [eks: ProdUpOvernight](../runbooks/eks.md#produpovernight) |
| The domain's certificate isn't issued (only with a domain set) | `up` stops at `gitops`, before the cluster names the domain | [eks: the domain](../runbooks/eks.md#the-domain) |
| A target group of the ALB has no healthy target | with a domain set, all of it shows the standby page until one is healthy again | [eks: the domain](../runbooks/eks.md#the-domain) |
