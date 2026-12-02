# 0107. An autoscaled service runs its minimum of its own until the cluster serves KEDA's kind

- **Status:** accepted; supersedes ADR 0101 in part (the Deployment has no `replicas` "when `autoscaling.enabled`", and its consequence "a new environment starts at 1 pod until KEDA is in")
- **Date:** 2026-12-02
- **Deciders:** platform owner

## Context

- ADR 0101: when `autoscaling.enabled`, the chart leaves the Deployment's `replicas` out, so that Argo CD never resets what KEDA's HPA set; and it renders the ScaledObject only where the cluster serves KEDA's kind (`.Capabilities`), like the ServiceMonitor.
- **On a new environment the game comes up before KEDA's CRDs are in.** The Deployment then has no `replicas` and no HPA, so Kubernetes runs its default of one pod until Argo CD renders the ScaledObject and KEDA's HPA raises it: 7 minutes on prod's `plat env up` (2026-12-01), 7 min 4 s on a new kind cluster (2026-12-02, 07:56:38 to 08:03:42). A single pod is no availability (the game's minimum is 2 so that one pod lost leaves one serving) and has no PodDisruptionBudget headroom.
- The two templates used two conditions: the ScaledObject `autoscaling.enabled` and the kind served; the Deployment's `replicas` `autoscaling.enabled` alone.

## Decision

- **One condition, in one place:** `service.kedaScales` (`deploy/charts/service/templates/_helpers.tpl`) is true when the service is a Deployment, `autoscaling.enabled`, and the cluster serves `keda.sh/v1alpha1/ScaledObject`. The ScaledObject is rendered, and the Deployment's `replicas` left out, on it and nothing else.
- **Otherwise an autoscaled service renders `replicas: autoscaling.minReplicas`.** A service that doesn't autoscale keeps its own `replicas`, as before.
- When the kind becomes served, Argo CD's next render adds the ScaledObject and drops `replicas`: KEDA's HPA takes the count from there.
- `make deploy` renders each autoscaled service of an environment that runs KEDA a second time without KEDA's kind, and requires no ScaledObject and `replicas` equal to the ScaledObject's minimum; the chart's unit tests cover both sides and a service that doesn't autoscale.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep it as is (one pod until KEDA) | 7 minutes of a single game pod on every new environment, with no budget for a node drain |
| Always render `replicas` and tell Argo CD to ignore `/spec/replicas` | Rejected in ADR 0101: it's the ApplicationSet's setting for every service, and a service that doesn't autoscale would lose self-healing of its count |
| Order the sync so that KEDA is in before the services (sync waves across Applications) | The platform and services ApplicationSets are separate; ordering across them needs Argo CD's progressive syncs or app-of-apps waves, for a gap only a new cluster has |

## Consequences

- **Good:**
  - A new environment runs the game at its minimum (2) from its first sync, with its PodDisruptionBudget meaningful from the start.
  - The two templates can't disagree about whether KEDA scales the Deployment.
- **Bad / risks:**
  - **The hand-over still dips to one pod.** When the kind becomes served, Argo CD adds the ScaledObject and removes `replicas`, which Kubernetes resets to its default of 1, and one pod drains; the count returns to the minimum when KEDA's operator, which may still be starting, creates the HPA. On a new kind cluster (2026-12-02): 2 pods from the game's first sync (10:43:46), the ScaledObject at 10:49:09 while KEDA's operator image was still pulling (3 minutes on that machine), 1 pod from 10:49:18 to 10:51:38. One pod for 2 min 20 s instead of 7 min 4 s, on a new environment, before any player. Closing it would take ordering KEDA's operator before its CRDs (it fails without them) or `ignoreDifferences` on `replicas` (ADR 0101's rejected alternative).
  - If KEDA's CRDs are removed from a running cluster (they carry `Prune=false`, so only by hand), the next render puts `replicas: minReplicas` back and Argo CD scales the service to its minimum, whatever the HPA had set.
- **Follow-ups:** none.

## How we'll know it was right

- On a new kind cluster, the game is at 2 pods from its first sync (seen: 2026-12-02), and at the hand-over the single-pod time is KEDA's own start, not the game's whole wait for KEDA (seen: 2 min 20 s against 7 min 4 s). If a prod `plat env up` shows that dip as long as the old gap, the next step is ordering the services after KEDA.
