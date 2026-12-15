# 0183. Argo CD ends no single watch on a timer and reads the whole cluster again every hour, and an up waits for what the chart renders only for a kind it knows

- **Status:** accepted
- **Date:** 2026-12-15
- **Deciders:** platform owner

## Context

- **The shared chart renders two objects only where the cluster serves their kind** (`.Capabilities.APIVersions`): a service's ServiceMonitor (ADR 0055) and its ScaledObject (ADR 0101, 0107). On a new cluster the services come up before the add-ons' CRDs are in, and Argo CD is to add both on a later sync.
- **Argo CD gives Helm the kinds it knows, not the ones the cluster serves at that moment.** Outside a full read of the cluster, its controller (v3.6.3) learns a kind only from an `ADDED` event of its watch on CRDs. It handles those events one at a time, each with a discovery and a reload of the API schema.
- **By default it ends each watch every 10 minutes and lists again.** Events still in the queue are dropped, and the new list doesn't add the kinds to what it gives Helm. They stay unknown until the next full read: every 12 hours. A hard refresh of the Application doesn't help, since it skips another cache. Reported upstream, with the fix still in review on 2026-12-15 ([argo-cd #31040](https://github.com/argoproj/argo-cd/pull/31040)).
- **It happened on kind on 2026-12-15:** 74 CRDs were installed; the controller handled 58 `ADDED` events in its first 10 minutes, on a busy machine, and none after. The missing 16 were the last ones installed: the Prometheus Operator's 10 and KEDA's 6. 23 minutes after the kind existed, no service had a ServiceMonitor, the game had no ScaledObject, and every Application was Synced and Healthy.
- **Nothing said so.** An Application can't be OutOfSync for an object it doesn't render. Without metrics, the alerts on a service's own metrics can't fire either. Prod installs the same way at each `up`.

## Decision

**Argo CD's controller** (`deploy/argocd/values.yaml`), on every cluster:

- `ARGOCD_CLUSTER_CACHE_WATCH_RESYNC_DURATION=0`: no timer on each watch, so none drops a queue. A watch whose connection ends still resumes from where it was.
- `ARGOCD_CLUSTER_CACHE_RESYNC_DURATION=1h`: the whole cache, kinds included, is read again every hour instead of every 12. It bounds any kind missed another way (a watch that can't resume lists again, with the same gap).

**An up ends only when each of those objects exists.** `platform/env.sh up` and `deploy/kind/kind.sh up` run `deploy/wait-add-on-kinds.sh`, which waits up to 10 minutes for each ServiceMonitor and ScaledObject the environment's values ask for, then fails, names what's missing and prints the remedy (keep the controller's log, restart it). A cluster it can't read (an expired login, no route) is reported as that, not as missing objects. The list is `ci/services.sh add-on-kinds <environment>`; the render test requires it to equal what the chart renders there, so a new service is in it without a step.

## Alternatives considered

| Option | Why not |
|---|---|
| Only the check | It stops an `up` on something Argo CD's settings prevent, and a CRD added later (an add-on's upgrade) would still go missing for up to 12 hours |
| Only a shorter full read | Until the next one, a new cluster runs unscraped, with no sign of it |
| Render both objects always, without the check on the kind | Each service's sync would fail until the add-ons' CRDs are in, and could use up its retries: ADR 0055 rejected it |
| Install the CRDs in the bootstrap, before Argo CD | A second owner and a second version of each add-on's CRDs (ADR 0070: Terraform installs Argo CD and stops) |
| Wait for the upstream fix | No release has it, and nothing would tell us if it came back |

## Consequences

- **Good:**
  - a new cluster's services are scraped, and the game scales, before its `up` says it's done;
  - the controller no longer lists every kind again every 10 minutes.
- **Bad / risks:**
  - the 10-minute list also corrected a cache that had drifted, and recovered a watch the API server keeps refusing to resume. That's now the hourly read's job, so either can last an hour;
  - the hourly read holds the controller's cache lock, so no Application is compared while it runs: 8.4 s for a kind cluster with 77 CRDs on a busy machine (2026-12-15);
  - a game, validator or web pod that stops being scraped later still alerts nobody: only the canary and ingest have an alert for that;
  - an `up` that fails at this check leaves a running, billed environment that players can use: the message says what to run, and `up` again finishes it.
- **Follow-ups:** when a release has the upstream fix, take the two settings out; the check stays. An alert for any service that stops being scraped.

## How we'll know it was right

- **Measured on kind from zero, 2026-12-15, on a busy machine:**

  | | CRDs installed | `ADDED` events handled | The services' 6 objects |
  |---|---|---|---|
  | Defaults (the night before) | 74 | 58 | none after 23 min |
  | Watch timer at 60 s, to provoke it | 74 | 3 | none 15 min after both CRDs were in, the game Synced and Healthy; the check failed and named all 6; all there 3 min 41 s after the controller's restart |
  | This decision | 74 | 74, the last one 14 min after the controller read the cluster | all 6 when the `up` ended |

- If an `up` fails at this check, the settings didn't cover that case: keep the controller's log before restarting it.
