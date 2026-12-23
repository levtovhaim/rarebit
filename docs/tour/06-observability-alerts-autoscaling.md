# Observability, alerts and autoscaling

How the platform watches the game, tells someone, and follows the players.

![Runtime: the game and its add-ons on the server](../diagrams/runtime.svg)

## What it is

- **Metrics:** kube-prometheus-stack in every environment (the server, kind, and prod on AWS while it's up): Prometheus, kube-state-metrics, Grafana and Alertmanager. The shared chart renders a ServiceMonitor for each service. Dashboards are files in git: "Game overview" for operations, "Product" for how games go (started, completed, where players drop off), from counters with no player identity in them.
- **Logs:** Alloy reads the game's and the validator's pod logs through the Kubernetes API and sends them to Loki, which keeps them 24 hours on its own volume; Grafana queries them next to the metrics. The web server's access log isn't collected ([logs](../runbooks/logs.md)).
- **Alerts:** rules in [`deploy/platform/alerts/`](../../deploy/platform/alerts/). A page (`critical`) repeats every hour, a ticket (`warning`) every 12 hours. A preview's alerts notify nobody.
- **Canary:** one pod in the cluster plays a whole game every few minutes against the game's Service and pages when two in a row fail, or none has passed for 20 minutes. Its games are marked, so the game keeps them out of the players' figures and of rarity ([ADR 0140](../adr/0140-a-synthetic-canary-in-the-cluster.md)).
- **SLO:** 99% of answers acknowledged within 250 ms. The alert follows how fast the error budget burns, over a long and a short window. Bots in quick play never send an answer through the socket, so they never enter it, and their answers have counters of their own ([ADR 0127](../adr/0127-quick-play-against-bots.md)).
- **Delivery:** alerts go to Slack. An always-firing `Watchdog` pings an outside check, which emails when the pings stop. On the server a person types both addresses once (`server.sh secrets`); on AWS they come from SSM.
- **Autoscaling:** where there are nodes to add, KEDA keeps 100 players per game pod: 2 to 6 pods on AWS, 2 to 4 on kind. Up at once, down slowly: each removed pod makes its players reconnect. The server runs a fixed two pods and no KEDA, since more pods on the same machine add no capacity ([ADR 0188](../adr/0188-every-service-on-the-one-server.md)).

## Why

| Choice | Reason | ADR |
|---|---|---|
| kube-prometheus-stack | parts tested together, from one add-on | [0053](../adr/0053-metrics-with-kube-prometheus-stack.md) |
| ServiceMonitors from the chart, dashboards in git | a service is scraped with no extra step | [0055](../adr/0055-servicemonitors-from-the-shared-chart-and-dashboards-in-git.md) |
| Product numbers as counters, labelled by mode and round only | completion and drop-off, within what the privacy notice says of the metrics | [0141](../adr/0141-anonymous-product-counters-and-a-product-dashboard.md) |
| Rules in git, unit-tested offline | none of the project's alerts merges without a test and a runbook section | [0100](../adr/0100-alerts-from-git-with-alertmanager-and-a-burn-rate-slo.md) |
| A traffic floor, and a wait for new Deployments | a quiet hour or a bring-up doesn't page | [0113](../adr/0113-alerts-wait-for-traffic-and-for-a-new-deployment.md) |
| Destinations in SSM, and a heartbeat | URLs stay out of git; a dead alerting path is noticed from outside | [0110](../adr/0110-alert-destinations-in-ssm-and-a-heartbeat-for-watchdog.md) |
| Scale on players, not CPU | a player is an open WebSocket on one pod | [0101](../adr/0101-the-game-scales-on-players-with-keda.md) |
| Roll out every new pod at once | a rollout moves no player twice | [0106](../adr/0106-autoscaled-websocket-services-surge-every-pod-at-once.md) |
| Fixed minimum until KEDA is served | a new environment doesn't run one pod for minutes | [0107](../adr/0107-autoscaled-services-run-their-minimum-until-keda-is-served.md) |
| Two KEDA metrics server pods | a drained node doesn't take the metrics API down | [0112](../adr/0112-keda-metrics-server-runs-two-pods.md) |
| Loki in the cluster, Alloy through the API | logs outlive their pod for a day, with no AWS resource; no hostPath, one Role in the app namespace | [0139](../adr/0139-the-game-and-validator-logs-in-loki-sent-by-alloy.md) |
| A canary playing whole games in the cluster | a round that doesn't finish correctly pages before a player reports it; the parts' alerts can't see it | [0140](../adr/0140-a-synthetic-canary-in-the-cluster.md) |

## How it fails

| Failure | What happens | Runbook |
|---|---|---|
| Nobody is being notified | alerts still show in Alertmanager and Grafana | [alerts: diagnose](../runbooks/alerts.md#diagnose-first-5-minutes) |
| The whole alerting path dies | the heartbeat check emails after about 7 minutes of silence | [alerts: what it means](../runbooks/alerts.md#what-it-means) |
| Slow answers burn the budget | a page for a fast burn, a ticket for a slow one | [answer SLO](../runbooks/answer-ack-slo.md#gameanswerackbudgetburn) |
| No game pod is ready | a page; refused connections and Redis errors are tickets | [game: alerts](../runbooks/game.md#alerts) |
| The validator is unready or a migrate fails | a page | [validator: alerts](../runbooks/validator.md#alerts) |
| Ingest falls behind, stops, or drops answers | tickets; games play on, and the stream holds about the last 100,000 answers for ingest to catch up on | [ingest: what it means](../runbooks/ingest.md#what-it-means) |
| Rounds don't finish correctly | the canary's games fail: a page after two in a row, or after 20 minutes without a passed game | [canary](../runbooks/canary.md#gamecanaryfailing) |
| KEDA can't read its metric | the pod count holds; it never drops | [autoscaling: fallback](../runbooks/autoscaling.md#kedascaledobjectfallback) |
| KEDA's metrics API is down | the HPA holds; deleted namespaces stay `Terminating` | [autoscaling: API down](../runbooks/autoscaling.md#kubeaggregatedapidown) |
| Argo CD doesn't know an add-on's kind yet (a new cluster) | services run without metrics, and the game without its autoscaler, all Synced and Healthy: an `up` waits for both and fails without them ([ADR 0183](../adr/0183-argo-cd-rereads-the-kinds-hourly-and-an-up-waits-for-the-gated-objects.md)) | [server: Argo CD gave up](../runbooks/server.md#argo-cd-gave-up), [eks: what it means](../runbooks/eks.md#what-it-means) |
| Loki or Alloy is down | Grafana shows no logs; `kubectl logs` still reads live pods; no alert yet | [logs: diagnose](../runbooks/logs.md#diagnose-first-5-minutes-no-logs-in-grafana) |

## Limits

- Loki keeps the logs 24 hours, then deletes them within a few more, by design ([ADR 0139](../adr/0139-the-game-and-validator-logs-in-loki-sent-by-alloy.md)). On the server, each container's own log file also stays on the disk until its pod is replaced, 30 MB at most ([`kubelet.yaml`](../../platform/server/kubelet.yaml)), so it can hold lines Loki has deleted. [The first live run's checks](../runbooks/logs.md#the-first-live-run-not-verified-yet) aren't recorded yet.
- On the server, Prometheus keeps 7 days or 4 GB on a volume, whichever ends first. On AWS and kind it keeps 24 hours, on its pod's own storage: a new pod starts empty, and the SLO's windows start over ([ADR 0100](../adr/0100-alerts-from-git-with-alertmanager-and-a-burn-rate-slo.md)).
- On the server, metrics, logs and alerts share the machine they watch. When it's gone, only the heartbeat's email says so ([ADR 0188](../adr/0188-every-service-on-the-one-server.md)).
- Under 300 answers in a window the burn alert stays quiet. A slow p95 still opens a ticket ([answer SLO](../runbooks/answer-ack-slo.md#gameanswerackbudgetburn)).
- On AWS, every teardown makes the heartbeat check email "down". That one is expected ([alerts](../runbooks/alerts.md#what-it-means)).
- The canary's alerts are unit-tested only: none has fired live yet ([canary](../runbooks/canary.md#prevention)).
- Scaling serves the next players: connected players stay on their pod until their next game ([load test](../benchmarks/game-load.md#keda-on-kind-2026-12-01)).

## Proof

- **Drills:** each of the project's own alerts was fired on purpose on kind on 2026-12-01; each runbook records how ([game](../runbooks/game.md), [validator](../runbooks/validator.md), [SLO](../runbooks/answer-ack-slo.md), [KEDA](../runbooks/autoscaling.md), [policies](../runbooks/policy-violations.md)). The conditions of ADR 0113 came later and are covered by unit tests.
- **What the drills found:** a policy's first violation never alerted, and KEDA's error counters stop once its fallback takes over. Both rules were rewritten ([policies](../runbooks/policy-violations.md), [KEDA](../runbooks/autoscaling.md)).
- **Load, one machine:** from 30 to 484 players per pod, no game failed. The worst 10-second server p95 was 178.8 ms, and memory peaked at 126 MiB ([load test](../benchmarks/game-load.md#results)).
- **On EKS:** 600 players reached 6 ready pods in 90 seconds, with 3 new nodes. Answer p95 stayed about 4.8 ms ([load test](../benchmarks/game-load.md#on-eks-2026-12-01)).
- **Rollouts with slow new pods (kind):** with `maxSurge: 2`, 87 of 480 players (18.1%) reconnected twice; with `100%`, none did. Answer p95 was higher with `100%`, still within the SLO ([load test](../benchmarks/game-load.md#rolling-restarts-under-keda-on-kind-2026-12-02)).
