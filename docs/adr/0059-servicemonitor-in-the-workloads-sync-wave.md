# 0059. A service's ServiceMonitor syncs in the same wave as its workload

- **Status:** accepted; supersedes ADR 0055 in part (the ServiceMonitor's sync wave 1)
- **Date:** 2026-11-30
- **Deciders:** platform owner

## Context

- **ADR 0055 put each service's ServiceMonitor in sync wave 1,** after its workload, so that a failure there would never hold up the service.
- **Argo CD starts a later wave only once every object in the earlier waves is healthy.** With the ServiceMonitor in wave 1, every sync of the game, the validator and the web UI waited for its Deployment's rollout to finish.
- **So a rollout that never became healthy held its sync, and automated sync starts nothing new while one runs.** The commit that reverts the change waited behind it.
- **On kind, 2026-11-30:**
  - the game's image was set to one that can't be pulled. Its sync stayed at `waiting for healthy state of apps/Deployment/game`;
  - the revert hadn't deployed 4 minutes after it was made;
  - it deployed 6 s after the stuck sync was ended by hand.

  Left alone, the sync waits until the Deployment's progress deadline (600 s by default) marks it Degraded, then fails and retries. That wasn't measured.
- **What wave 1 was for is covered without it:**
  - the template renders the ServiceMonitor only where the cluster serves its kind (`.Capabilities`);
  - `SkipDryRunOnMissingResource` covers the moment the operator's CRDs are being installed.

## Decision

**The ServiceMonitor has no sync wave: it syncs in wave 0, with the workload.**
- A sync ends once its objects are applied, and health is reported apart from it, so the next commit syncs at once.
- No object the shared chart renders has a sync wave: the render test refuses one in any service's render, and the ServiceMonitor's unit test checks that it has none.

This covers a rollout that fails its health. A commit the API server refuses fails the sync itself; a revert behind one of those is ADR 0060's.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep wave 1, and a runbook step to end a stuck sync | Puts a manual step on the revert path, where speed matters most |
| A shorter `progressDeadlineSeconds` | Shortens the wait without removing it, and marks a slow but healthy rollout as failed (a cold node pulling a large image) |
| The ServiceMonitor in wave -1, before the workload | Brings nothing over no wave: the order between the two doesn't matter to Prometheus |

## Consequences

- **Good:** on kind, with the same image that can't be pulled, the sync ended at once, and the revert rolled out 7 s after it was made.
- **Bad / risks:**
  - a ServiceMonitor that fails to apply fails its service's sync, which shows on the service's Application, in the same sync as the workload;
  - **a broken rollout no longer shows as a failed sync, only as Synced and Degraded.** Whatever watches for one has to watch health, not sync: the alerts in #85, a dashboard, a script.
- **Follow-ups:** the deploy alerts (#85) key on an Application's health.

## How we'll know it was right

- A revert of a rollout that can't become healthy deploys on Argo CD's next look at git. Measured on kind: 7 s.
