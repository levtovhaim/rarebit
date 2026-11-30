# 0059. A service's ServiceMonitor syncs in the same wave as its workload

- **Status:** accepted
- **Date:** 2026-11-30
- **Deciders:** platform owner

Supersedes, in [0055](0055-servicemonitors-from-the-shared-chart-and-dashboards-in-git.md), the ServiceMonitor's sync wave 1.

## Context

- **ADR 0055 put each service's ServiceMonitor in sync wave 1,** after its workload, so that a failure there would never hold up the service.
- **Argo CD starts a later wave only once every object in the earlier waves is healthy.** With the ServiceMonitor in wave 1, every sync of the game, the validator and the web UI waited for its Deployment's rollout to finish.
- **So a rollout that never becomes healthy held the whole sync,** whether from a crash loop, an image that can't be pulled, or pods waiting for a failed migrate:
  - the sync stays running until the Deployment's progress deadline (600 s by default) marks it Degraded;
  - then it fails, and retries up to 10 times (about 20 min);
  - automated sync starts nothing new while one runs, so the commit that reverts the change waits behind it, up to about 30 minutes, unless someone ends the operation by hand.
- **What wave 1 was for is covered without it:**
  - the template renders the ServiceMonitor only where the cluster serves its kind (`.Capabilities`);
  - `SkipDryRunOnMissingResource` covers the moment the operator's CRDs are being installed.

## Decision

**The ServiceMonitor has no sync wave: it syncs in wave 0, with the workload.**
- A sync ends once its objects are applied, and health is reported apart from it, so the next commit syncs at once.
- No object the shared chart renders has a sync wave: the render test refuses one in any service's render, and the ServiceMonitor's unit test checks that it has none.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep wave 1, and a runbook step to end a stuck sync | Puts a manual step on the revert path, where speed matters most |
| A shorter `progressDeadlineSeconds` | Shortens the wait without removing it, and marks a slow but healthy rollout as failed (a cold node pulling a large image) |
| The ServiceMonitor in wave -1, before the workload | Brings nothing over no wave: the order between the two doesn't matter to Prometheus |

## Consequences

- **Good:** a revert deploys on Argo CD's next look at git, however broken the rollout before it.
- **Bad / risks:** a ServiceMonitor that fails to apply fails its service's sync, which shows on the service's Application, in the same sync as the workload.

## How we'll know it was right

- On kind: with a rollout that can't become healthy, the sync ends once applied, and the revert after it deploys within Argo CD's next look at git, not after the progress deadline.
