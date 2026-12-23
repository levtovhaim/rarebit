# Cost controls

The AWS account runs on limited credits. Prod exists only while someone works on it, and other guards catch what's left on.

![Runtime on AWS](../diagrams/runtime.svg)

## What it is

**Don't create it:**
- No NAT Gateway: one small NAT instance.
- One shared load balancer: every Ingress joins the IngressGroup `rarebit`.
- No interface endpoints, no control-plane logs, and never EKS extended support.
- Karpenter asks for spot nodes first. One managed on-demand node holds the system pods.

**Don't leave it on:**
- [`platform/env.sh`](../../platform/env.sh) brings prod up and down. `plat env up` shows an hourly estimate and asks first.
- [`teardown.yml`](../../.github/workflows/teardown.yml) takes prod down at 21:17 UTC unless the repository variable `KEEP_ALIVE_UNTIL` is later. Prod starts it itself, from a CronJob in the cluster: GitHub's own schedule skipped most nights ([ADR 0118](../adr/0118-prod-starts-its-own-nightly-teardown.md)).
- A teardown ends with a leak check: clusters, load balancers, instances, volumes, addresses, the VPC, NAT gateways and endpoints.

**See what slips through:**
- Budgets (monthly, daily, credits) and an anomaly monitor, kept in Terraform. They count usage before credits.
- An Infracost estimate on infrastructure pull requests.
- Tags on every AWS resource through the provider's `default_tags`.
- Registry lifecycle: pull request images expire after 7 days; each main repository keeps the newest 50.
- Model spend for agents has its own caps ([Many agents](09-many-agents.md)).

## Why

| Decision | ADR |
|---|---|
| Images in public packages on GitHub, which cost nothing | [0185](../adr/0185-images-are-public-packages-on-githubs-container-registry.md) |
| Budgets and the anomaly monitor imported into Terraform | [0041](../adr/0041-cost-alerts-imported.md) |
| A NAT instance instead of a NAT Gateway | [0046](../adr/0046-vpc-with-a-nat-instance.md) |
| A cluster that never enters extended support | [0047](../adr/0047-eks-cluster-shape.md) |
| One script up and down | [0049](../adr/0049-prod-up-and-down-as-one-script.md) |
| Plans and cost estimates on pull requests | [0062](../adr/0062-terraform-plans-and-infracost-on-pull-requests.md) |
| Karpenter nodes, spot first | [0072](../adr/0072-karpenter-nodes-spot-first.md) |
| A nightly teardown from CI | [0075](../adr/0075-nightly-teardown-from-ci.md) |
| A demo, not an always-on product: prod is up only while it's used | [0143](../adr/0143-rarebit-is-a-demo.md) |
| The teardown role limited to prod's resources | [0109](../adr/0109-teardown-role-scoped-by-name-in-iam-and-by-tag-for-the-network.md) |
| A monthly cap and a live off switch for agents | [0114](../adr/0114-agent-spend-capped-at-10-dollars-with-a-live-off-switch.md) |

## How it fails

| Symptom | Runbook |
|---|---|
| A budget or anomaly email arrives | [what it means](../runbooks/cost-alerts.md#what-it-means), [first five minutes](../runbooks/cost-alerts.md#diagnose-first-5-minutes) |
| The teardown stops with something `still there` | [eks: what it means](../runbooks/eks.md#what-it-means) |
| Postgres's volume is kept on purpose after a failed backup | [eks: what it means](../runbooks/eks.md#what-it-means) |
| The nightly job stops half way, or is refused a call | [eks: roll back or escalate](../runbooks/eks.md#roll-back-or-escalate) |
| Prod has to stay up tonight | [eks: `KEEP_ALIVE_UNTIL`](../runbooks/eks.md#prevention) |

Known gaps:
- Billing data lags by hours. An alert arrives after the spend started.
- No budget or anomaly alert has been fired on purpose yet ([runbook](../runbooks/cost-alerts.md)).
- Spot has not paid off yet: in the load test of 2026-12-01 every node Karpenter added was on-demand, as on each earlier bring-up ([game load](../benchmarks/game-load.md#on-eks-2026-12-01)).
- A role in CI can delete prod, and is admin on its cluster. Only `main`, through one protected environment, can take it, and it's scoped to remove prod, not to create ([ADR 0075](../adr/0075-nightly-teardown-from-ci.md)).

## Proof

- **The cost model** by resource, with the first Cost Explorer readings: [docs/cost.md](../cost.md).
- **Capacity follows load:** in the same test, 600 players reached 6 ready game pods in 90 s with 3 new nodes, and Karpenter consolidated back afterwards ([game load](../benchmarks/game-load.md#on-eks-2026-12-01), [cost note](../cost.md#the-platform-hourly-only-while-up)).
- **A budget that can't fire is caught by a test:** the module's tests require every budget to leave out credits and refunds ([runbook](../runbooks/cost-alerts.md#prevention)).
