# 0101. The game scales on its players per pod with KEDA, and the chart leaves replicas to it

- **Status:** accepted
- **Date:** 2026-12-01
- **Deciders:** platform owner

## Context

- **The game's load is players, not CPU.** Each player holds a WebSocket on one pod; a pod with many players is busy with events and memory, and Node.js uses one core (#83).
- **The shared chart sets a fixed `replicas`** (2 for the game), and Argo CD self-heals the Deployment (ADR 0051): anything else that changes the count is put back within seconds.
- **The game exports `game_players_connected` per pod**, and Prometheus scrapes it in every environment with kube-prometheus-stack (ADR 0055).
- **Each pod removed drains**: its players get `server:draining` and reconnect to another pod (ADR 0020), so scaling down costs every player on that pod one reconnect.

## Decision

**KEDA (chart 2.21.1) as an add-on on kind and in prod** (`deploy/envs/<env>/platform/keda.yaml`, values in `deploy/platform/keda/values.yaml`), in its own Argo CD project: its metrics server is an `APIService` (cluster-wide) and needs one RoleBinding in `kube-system` to read the API server's client CA, which the render test checks is all it puts there. Hardened from the chart's defaults:
- watches the app namespace only (`watchNamespace: rarebit`): its operator's wide ClusterRole (Jobs, ConfigMaps, the scale of every Deployment) is bound in `rarebit` and `keda` by RoleBindings, never cluster-wide, so nothing of KEDA's can run a Job in `kube-system`. That takes one RoleBinding in `rarebit`, the only thing the render test lets its project put there;
- reads Secrets in its own namespace only (the Prometheus trigger needs no credentials);
- scales Deployments and StatefulSets only, not every kind's `scale`;
- its CRDs carry `Prune=false`: deleting the ScaledObject CRD would delete every ScaledObject and their HPAs;
- images by digest, JSON logs, a memory limit and no CPU limit; its operator's metrics scraped. The alert, `KedaScaledObjectFallback`, reads the ScaledObject's `Fallback` condition through kube-state-metrics (list and watch on ScaledObjects): KEDA's own error counters stop counting once its fallback takes over.

**The shared chart renders a ScaledObject** when `autoscaling.enabled` (`deploy/charts/service`):
- a Prometheus trigger, `AverageValue`: KEDA asks for `sum(<metric>{namespace, service})` and the HPA keeps it at `targetPerPod` per pod, between `minReplicas` and `maxReplicas`. The values hold a metric name only (the schema refuses anything else), and the Prometheus address can only be kube-prometheus-stack's, so a service's values can't point KEDA's operator at another service;
- **the Deployment then has no `replicas`**, so Argo CD has no number to put back, and the HPA KEDA owns is the only writer;
- rendered only where the cluster serves the kind, like the ServiceMonitor (ADR 0055); the schema requires the ServiceMonitor (the metric must be scraped), a Deployment and RollingUpdate;
- **fallback `currentReplicasIfHigher`**: when Prometheus can't be read 3 times in a row, the replicas stay (or rise to the minimum), never drop while nobody can see the load;
- **up at once** (2 pods every 30 s), **down slowly** (after 5 minutes, one pod every 2 minutes), since each pod removed reconnects its players;
- the PodDisruptionBudget follows `minReplicas`.

**The game** turns it on in kind and prod (`deploy/envs/<env>/game/values.yaml`): at least 2 pods, at most 4 on kind and 6 in prod, the target from a `bots load` run (`docs/benchmarks/game-load.md`). Previews keep the fixed 2.

**Prod's teardown deletes ScaledObjects first** (`platform/env.sh down`), and names a kind from an add-on's CRD only when the cluster serves it: kubectl refuses a whole delete that names an unknown kind. KEDA holds each ScaledObject with a finalizer; if KEDA is down, the teardown clears it after 2 minutes, so a broken KEDA can't keep prod up and billing.

## Alternatives considered

| Option | Why not |
|---|---|
| A plain HPA on CPU | CPU doesn't follow players: an idle room holds sockets and memory, and the HPA would scale on the wrong signal |
| An HPA on a custom metric through prometheus-adapter | Works, but the adapter's rules are one cluster-wide config for every metric, with no fallback when Prometheus is down; KEDA's ScaledObject sits with the service and has one |
| Keep `replicas` and tell Argo CD to ignore it (`ignoreDifferences` on `/spec/replicas`) | It's the services ApplicationSet's setting for every service, and a service that doesn't autoscale would lose self-healing of its count |
| Scale to zero | A game with no pods can't take the first player's WebSocket; KEDA's HTTP add-on could hold it, at the cost of another proxy in the path |

## Consequences

- **Good:**
  - Capacity follows players, and the replica count has one writer.
  - A Prometheus outage freezes the game's size instead of shrinking it.
  - `make deploy` refuses a Deployment with both `replicas` and a ScaledObject, a ScaledObject where KEDA doesn't run, and a teardown that forgets ScaledObjects.
- **Bad:**
  - On a cluster that already runs the game with `replicas: 2`, the first sync with autoscaling removes the field, so Kubernetes sets the default of 1 and one pod drains before the HPA scales back to 2: one reconnect for that pod's players, once. A new environment starts at 1 pod until KEDA is in.
  - KEDA adds three pods and an aggregated API; when its metrics server is down, the HPA can't read and holds its size.
- **Accepted risks** (from the security review):
  - **KEDA's operator may patch every APIService and every ValidatingWebhookConfiguration** (the chart's minimal ClusterRole, with no resource names): that's how it puts its own certificate's CA into its APIService and webhook. A compromised operator image could re-point one; its images are pinned by digest, and the render test pins the one APIService and the webhook's groups it renders.
  - **The game's pods steer its scale:** each reports its own `game_players_connected`, so a compromised pod or a flood of connections moves the game between its minimum and maximum, bounded by `maxReplicas` and the NodePool's limits.
- **Follow-ups:** measure how long new capacity takes to arrive under a ramp, on EKS (`docs/benchmarks/`).
