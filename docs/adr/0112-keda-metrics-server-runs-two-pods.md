# 0112. KEDA's metrics server runs two pods, spread over nodes, with a PodDisruptionBudget

- **Status:** accepted; supersedes part of ADR 0101 (KEDA's metrics server as one pod)
- **Date:** 2026-12-02
- **Deciders:** platform owner

## Context

- **KEDA's metrics server serves the external metrics API** (`v1beta1.external.metrics.k8s.io`, an `APIService`) for the whole cluster (ADR 0101). The chart runs it as one pod, with no PodDisruptionBudget, and ADR 0101 kept that.
- **While that pod is gone, the API is down,** and more than the game's scaling notices:
  - the HPA can't read the game's metric and holds its size;
  - the namespace controller lists every API before it deletes what a namespace holds, so a namespace being deleted (a preview's, when its pull request closes) stays in `Terminating` until the API is back;
  - `kubectl` and Argo CD warn on discovery.
- **The pod moves more often than one might think:** Karpenter drains and consolidates nodes, spot nodes are interrupted, and every KEDA upgrade rolls it. Each move takes the API down for as long as the new pod takes to be scheduled, pull its image, start and pass the API server's availability check.
- **KEDA supports more than one** (keda.sh, "Operate → Cluster → High Availability", v2.21): its pods are stateless, and each asks the operator for the metric. Only one KEDA installation may serve `external.metrics.k8s.io` in a cluster, which is about installations, not pods. KEDA recommends the API server's `--enable-aggregator-routing=true`, so the API server sends each request to a pod directly; EKS doesn't let us set API server flags, and its control plane already reaches the pods on their own addresses (`docs/runbooks/autoscaling.md`, Diagnose step 4).
- **The chart supports it:** `metricsServer.replicaCount`, `topologySpreadConstraints.metricsServer` and `podDisruptionBudget.metricServer` (chart 2.21.1).

## Decision

**Two metrics server pods, spread over nodes, and a PodDisruptionBudget that keeps one** (`deploy/platform/keda/values.yaml`):
- `metricsServer.replicaCount: 2`;
- a topology spread on `kubernetes.io/hostname`, `maxSkew: 1`, **`ScheduleAnyway`**: on one node both still run, and the second pod never makes Karpenter add a node for itself;
- `podDisruptionBudget.metricServer.minAvailable: 1`: a drain or a consolidation evicts one pod, waits until it runs again elsewhere, then the other. A rollout already keeps both (the Deployment's default surge of 1, none unavailable at 2 pods);
- the `keda` Argo CD project lists `policy/PodDisruptionBudget` (`deploy/argocd/apps/projects.yaml`), and `make deploy` checks the two pods, their spread, the budget, and that the project lists every kind the chart renders: a kind missing there passes every render check and fails only the sync.

The chart's `KubeAggregatedAPIDown` alert gets a section in `docs/runbooks/autoscaling.md` for when both are down anyway.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep one pod, and document it | The API goes down on every node drain, consolidation, spot interruption and upgrade, for the cost of one small pod |
| One pod with a PodDisruptionBudget | A budget that keeps the only pod blocks every drain of its node: Karpenter couldn't consolidate it, and a node upgrade would wait for its timeout |
| `DoNotSchedule` spread (two nodes required) | With one node that fits (prod's node group has one, before Karpenter adds any) the second pod would stay pending, and Karpenter would add a node only for it |
| Two operators as well | The operator elects a leader: a second one is idle, and only shortens a failover. The HPA keeps its size while the operator restarts, and the ScaledObject's fallback covers a longer outage |

## Consequences

- **Good:**
  - a drain, consolidation or upgrade leaves one metrics server serving, so the HPA keeps reading and namespaces delete promptly;
  - a missing project permission now fails `make deploy`, not a sync.
- **Bad / risks:**
  - **one more pod:** 20m CPU and 64 MiB of memory requested, 1% of the CPU and under 2% of the memory of a `c7i-flex.large` node;
  - **while both pods are unready, the budget blocks evicting either:** a drain waits until one is ready again, or for Karpenter's `terminationGracePeriod` (10 minutes, `deploy/platform/karpenter-nodes/nodepool.yaml`);
  - **on one node, both pods share its fate:** the spread is a preference, so a cluster with one node loses both with it.

## How we'll know it was right

- `kubectl -n keda get pods -l app=keda-operator-metrics-apiserver -o wide` shows two pods on different nodes in prod.
- No `KubeAggregatedAPIDown` while Karpenter consolidates nodes.
