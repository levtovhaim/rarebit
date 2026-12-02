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
  - **The hand-over:** when the kind becomes served, Argo CD's apply removes `replicas` from the Deployment. A field removed this way is reset to Kubernetes' default (1) unless the HPA has already set it, so one pod may drain for a moment before the new HPA raises the count again: on a new environment, before any player. Measured on kind in the PR that made this change.
  - If KEDA's CRDs are removed from a running cluster (they carry `Prune=false`, so only by hand), the next render puts `replicas: minReplicas` back and Argo CD scales the service to its minimum, whatever the HPA had set.
- **Follow-ups:** none.

## How we'll know it was right

- On a new kind cluster, the game is at 2 pods from its first sync, and at the hand-over to KEDA the count stays at or returns to 2 within the HPA's first sync.
