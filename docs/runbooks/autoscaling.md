# Runbook: the game doesn't scale with its players

- **Alert(s):** [`KedaScaledObjectFallback`](#kedascaledobjectfallback), from [`deploy/platform/alerts/autoscaling.yaml`](../../deploy/platform/alerts/autoscaling.yaml); the chart's own `KubeHpaMaxedOut` (at its maximum) and `KubeHpaReplicasMismatch` (can't reach what it wants)
- **Service:** [`catalog/game.yaml`](../../catalog/game.yaml), and KEDA in `keda` ([`deploy/platform/keda`](../../deploy/platform/keda/values.yaml), ADR 0101)
- **Severity:** ticket: the game keeps serving on the pods it has
- **Last fired on purpose:** 2026-12-01, on kind: a NetworkPolicy kept KEDA from Prometheus (after a restart of KEDA's operator, which kept its open connection otherwise); the ScaledObject went into fallback and the alert fired 5 minutes later, and resolved within a minute of the policy's removal. The first try found that KEDA's error counters stop once its fallback takes over (the alert reads the condition instead).

## What it means

KEDA scales the game on its players (ADR 0101). The shared chart renders a ScaledObject for it (`autoscaling` in `deploy/envs/<env>/game/values.yaml`): every 15 s KEDA's operator asks Prometheus for `sum(game_players_connected{namespace, service="game"})`, and the HPA it owns keeps that at `targetPerPod` per pod, between `minReplicas` and `maxReplicas`. Up at once, 2 pods every 30 s; down after 5 minutes of fewer players, one pod every 2 minutes, since each pod removed drains and its players reconnect to another.

The Deployment has no `replicas` of its own: the HPA sets it, and Argo CD never puts a number back.

KEDA watches the `rarebit` namespace only (`watchNamespace`): a ScaledObject anywhere else, a preview's say, is never acted on.

On a new environment the game starts at one pod and stays there until KEDA's HPA exists (about 7 minutes after `plat env up` starts the game, on 2026-12-01), because the chart leaves `replicas` out as soon as autoscaling is on. Nothing to do: the HPA raises it to the minimum of 2 as soon as it's there. A fix would render `replicas: minReplicas` until the cluster serves KEDA's kind.

### KedaScaledObjectFallback

The ScaledObject has been in fallback for 5 minutes: KEDA failed to read its metric 3 times in a row (Prometheus down or slow, a wrong query, or KEDA can't reach it), and the fallback holds the replicas where they are (or raises them to the minimum), so the game keeps its pods and doesn't follow its players.

The signal is the ScaledObject's `Fallback` condition, which kube-state-metrics exports as `kube_keda_scaledobject_condition{condition="Fallback"}`. KEDA's own error counters (`keda_scaled_object_errors_total`) stop counting once the fallback takes over ("Suppressing error, using fallback metrics" in its log), so they show only the outage's first minutes.

## Impact on players

None while the players fit the pods there are. When more come, each pod takes more than its target: answers get slower (`GameAnswerAckSlow`, the SLO's budget burn), and at worst a pod runs out of memory.

## Diagnose (first 5 minutes)

1. What KEDA and the HPA see (read-only):
   ```bash
   kubectl -n rarebit get scaledobject game          # READY, ACTIVE, FALLBACK
   kubectl -n rarebit describe scaledobject game     # Conditions and Events: the scaler's error
   kubectl -n rarebit get hpa keda-hpa-game          # TARGETS: players per pod / target; REPLICAS
   kubectl -n rarebit describe hpa keda-hpa-game     # ScalingActive, AbleToScale, ScalingLimited
   ```
2. KEDA's own log: `kubectl -n keda logs deploy/keda-operator | grep -i -E 'error|prometheus'`.
3. Is Prometheus up and answering the query (Grafana → Explore): `sum(game_players_connected{namespace="rarebit", service="game"})`. No result means the game's ServiceMonitor isn't scraped (Prometheus → Status → Targets).
4. The external metrics API, as the HPA reads it: `kubectl get apiservice v1beta1.external.metrics.k8s.io` is `Available=True`. If not, the API server can't reach KEDA's metrics server (in EKS, the control plane reaches it on port 6443 of the pod: the node security group must allow it).

## Fix

| Cause | Fix |
|---|---|
| Prometheus down | Its own recovery (the operator restarts it); the fallback holds the game meanwhile. |
| The query returns nothing | The game's ServiceMonitor, or the metric's name in the values: a PR. |
| APIService unavailable | KEDA's metrics server: its pod and its certificate (the operator writes it into `kedaorg-certs` and the APIService's CA bundle). Restarting the operator (`kubectl -n keda rollout restart deploy/keda-operator`, state-changing) regenerates them. |
| The operator's log says `ValidatingAdmissionPolicy 'keda-operator-fence'` … `denied request` | The fence (ADR 0105, `platform/policies/keda-operator-fence.yaml`) refused one of its writes: it may only change the CA of the APIService `v1beta1.external.metrics.k8s.io` and of the webhook configuration `keda-admission`, and write no Job. After a KEDA upgrade, check whether the chart renamed its service account or either object (`make deploy` checks the account): the fence's names change in a PR, never by removing its binding by hand. Anything else it refused is KEDA writing what it shouldn't: keep the fence, and look at the operator's image. |
| At `maxReplicas` (`KubeHpaMaxedOut`) | More pods need room: raise `maxReplicas` in the environment's values (a PR), within what the NodePool allows. |
| The target is wrong | A new load test (`docs/benchmarks/game-load.md`), then `targetPerPod` in a PR. |

## Verify

`kubectl -n rarebit get scaledobject game` shows `READY True`, `FALLBACK False`; the HPA's TARGETS shows a number, not `<unknown>`; under a `bots load` run, the replicas follow the players.

## Roll back or escalate

To pin the game at a fixed size, turn `autoscaling.enabled` off in the environment's values (a PR): the chart renders `replicas` again and Argo CD removes the ScaledObject and its HPA.

## Prevention

`make deploy` checks that the game's Deployment has no `replicas` wherever its ScaledObject is, and that the ScaledObject reads Prometheus with a fallback that never scales down.
