# Runbook: Alertmanager, where alerts go, and firing one on purpose

- **Alert(s):** the chart's own, about the alerting path itself: `AlertmanagerFailedToSendAlerts`, `AlertmanagerConfigInconsistent`, `PrometheusNotConnectedToAlertmanagers`, `PrometheusRuleFailures` (kube-prometheus-stack's default rules, with their upstream runbook links)
- **Service:** the platform: kube-prometheus-stack in `monitoring` ([`deploy/platform/kube-prometheus-stack`](../../deploy/platform/kube-prometheus-stack/values.yaml), ADRs 0053, 0100)
- **Severity:** ticket: alerts still show in Alertmanager and Grafana while delivery is broken
- **Last fired on purpose:** 2026-12-01, on kind: `AlertmanagerFailedToSendAlerts` (no Slack Secret there, so every notification failed, as this page says), with Alertmanager holding each drill's alert (`amtool alert query`); the NetworkPolicy refused a game pod (timeout) and admitted Grafana (200), and Prometheus kept delivering

## What it means

Prometheus evaluates the rules (ours in [`deploy/platform/alerts`](../../deploy/platform/alerts), the chart's own) and sends what fires to Alertmanager, which routes it:

| Alert | Goes to | Repeats |
|---|---|---|
| `severity: critical` (a page) | the Slack channel | every hour until resolved or silenced |
| `severity: warning` (a ticket), or no severity | the Slack channel | every 12 hours |
| `severity: info`, `Watchdog`, `InfoInhibitor` | nowhere (Alertmanager and Grafana only) | |
| anything in a preview's namespace (`pr-<number>`) | nowhere (Alertmanager and Grafana only): a pull request's broken game pages nobody | |

A critical alert hides the warning one of the same name and namespace (inhibit rules), so the SLO's page and ticket don't both post.

The Slack webhook's URL is a secret. Alertmanager reads it from the file `url` in the Secret `alertmanager-slack` (namespace `monitoring`), which is optional: without it, Alertmanager runs, holds every alert, and each notification fails. That's what `AlertmanagerFailedToSendAlerts` reports, so on a cluster without the Secret it fires by design.

Alertmanager's API has no authentication: whatever reaches its port can add a silence or an alert. A NetworkPolicy lets in only Prometheus, Alertmanager's own config reloader and Grafana. kind enforces it, and so does prod's VPC CNI since ADR 0108 (`docs/runbooks/eks.md` → Verify proves it at each `up`).

**Known noise on kind** (the chart's rules, firing on a laptop cluster, not in prod): `AlertmanagerClusterCrashlooping`, because `process_start_time_seconds` is computed from the node's boot time, which drifts with WSL's clock (about a second every 30 s on 2026-12-01), so the start time "changes" without any restart; and `KubeAPIErrorBudgetBurn` for kind's own API server. Silence them on kind (Fix, below) rather than disabling rules prod needs.

**Turned off in both:** the chart's `KubeCPUOvercommit` and `KubeMemoryOvercommit` (`defaultRules.disabled` in the values). They fire when the pods' requests wouldn't fit after losing one node, which assumes a fixed set of nodes; Karpenter adds a node whenever pods don't fit, so in prod they fired on every up (seen 2026-12-02) and pointed at nothing to do. A pod that really can't be placed still fires the chart's `KubePodNotReady` and `KubeDeploymentReplicasMismatch`.

## Impact on players

None directly: the alerting path is how anyone hears about the game's problems. While it's broken, Grafana and Alertmanager still show every alert; nobody is pushed.

## Diagnose (first 5 minutes)

1. What's firing, from Alertmanager itself (read-only; both are ClusterIP only, like Grafana):
   ```bash
   kubectl -n monitoring port-forward svc/kube-prometheus-stack-alertmanager 9093 &
   amtool --alertmanager.url=http://127.0.0.1:9093 alert query
   amtool --alertmanager.url=http://127.0.0.1:9093 silence query
   ```
   Or Grafana → Alerting → choose the data source "Alertmanager".
2. Why a notification failed: `kubectl -n monitoring logs alertmanager-kube-prometheus-stack-alertmanager-0 -c alertmanager | grep -i 'notify'`. "no such file or directory" for `/etc/alertmanager/slack/url` means no Secret; a 404 or `invalid_token` from Slack means a revoked or wrong webhook.
3. Is Prometheus sending at all: `prometheus_notifications_alertmanagers_discovered` is 1, and `rate(prometheus_notifications_errors_total[5m])` is 0.
4. A rule that doesn't load: `PrometheusRuleFailures`, and the operator's log (`kubectl -n monitoring logs deploy/kube-prometheus-stack-operator | grep -i rule`). The rules pass `promtool check rules` in `make deploy`, so this points at a CRD or operator problem.

## Fix

**Turn delivery on.** In Slack, create an incoming webhook for the channel (Slack's free plan allows it). Its URL is a credential: anyone who has it can post to the channel. Make the Secret from it without the URL ever reaching a command line (shell history, the process list); it's state-changing, so a human runs it:

```bash
read -rs url   # paste the webhook URL, then Enter; nothing is echoed
printf %s "$url" | kubectl --context kind-rarebit -n monitoring create secret generic alertmanager-slack \
  --from-file=url=/dev/stdin --dry-run=client -o yaml | kubectl --context kind-rarebit apply -f -
unset url
```

- **kind:** as above. A deleted kind cluster loses it: run it again after `make kind-up`.
- **prod:** the cluster is rebuilt by `plat env up`, so a Secret made by hand dies with it. Until the URL lives in SSM with an ExternalSecret (a follow-up), make it the same way after each `plat env up`, with `--context rarebit-prod`.

Alertmanager reads the file at each notification: no restart. The kubelet refreshes a mounted Secret within about a minute.

**Replace the webhook** (it leaked, or someone left): create a new one in Slack, run the same commands with it (`apply` replaces the Secret), fire a test alert and see it arrive (Verify), then **revoke the old webhook in Slack**: until then, the old URL still posts.

**Silence an alert** while you work on it (expires by itself; Alertmanager keeps silences in its pod's emptyDir, so a restart forgets them):
```bash
amtool --alertmanager.url=http://127.0.0.1:9093 silence add alertname=GameNotReady namespace=rarebit --duration=2h --comment="<why>"
```

## Verify

**A test alert**, to see delivery work (it resolves by itself after 5 minutes):
```bash
amtool --alertmanager.url=http://127.0.0.1:9093 alert add DeliveryTest severity=warning namespace=monitoring \
  --annotation='summary="A test of the alerting path"' --end="$(date -u -d '+5 min' +%FT%TZ)"
```

**Fire one on purpose** (each alert, once, before it counts): make the failure its rule describes, then watch it go pending, firing, and resolved after the fix. Argo CD self-heals what it manages, so a `kubectl scale` or `patch` of ours is undone within seconds: each way below breaks something Argo CD doesn't own. On kind only (state-changing on the local cluster); the date of each goes on the runbook's "Last fired on purpose" line.

| Alert | How |
|---|---|
| `GameNotReady` | Pause Redis's writes for 3 minutes: `redis-cli CLIENT PAUSE 180000 WRITE` in the Redis pod. Every game pod's `/readyz` write times out. |
| `GameConnectionsRefused` | A `bots load` run with more connections than `MAX_CONNECTIONS_PER_IP` allows, against a game pod through `kubectl port-forward` (one address), for 15 minutes. |
| `GameRedisErrors` | `redis-cli CLIENT KILL TYPE normal` in a loop, every 20 s for 7 minutes, during a `bots load` run. |
| `GameAnswerAckSlow`, `GameAnswerAckBudgetBurn` | `redis-cli CLIENT PAUSE 400 WRITE` every half second for 15 minutes during a `bots load` run: every answer's write waits. (`DEBUG SLEEP` would do it too, but Redis turns the `DEBUG` command off by default.) |
| `ValidatorNotReady`, `ValidatorErrors` | Hibernate Postgres: annotate its Cluster `cnpg.io/hibernation=on` for 12 minutes with a `bots load` run, then remove the annotation. |
| `ValidatorMigrateFailed` | A test branch whose migrate Job gets a wrong `DATABASE_URL`, on a kind cluster pointed at it. |
| `ValidatorNormalizerMismatch` | A test branch with a changed normalizer version, and its migrate Job removed. |
| `PolicyViolation` | `kubectl -n rarebit run tagged --image=redis:8 --restart=Never` (an image by tag), then delete the pod. |
| `KedaScaledObjectFallback` | A NetworkPolicy made by hand in `monitoring` that denies ingress to Prometheus from the `keda` namespace, for 15 minutes; then delete it. **Restart KEDA's operator after applying it** (`kubectl -n keda rollout restart deploy/keda-operator`): a NetworkPolicy doesn't cut a connection that's already open, and KEDA keeps one open to Prometheus. |

## Roll back or escalate

A bad Alertmanager config never reaches a cluster: `make deploy` runs `amtool check-config` and the route tests (`deploy/test/alerts.sh`). If one does, the operator keeps the last good config and reports it; revert the PR.

## Prevention

- `deploy/test/alerts.sh` (in `make deploy`): every rule loads and has a unit test where it fires and one where it stays quiet, every alert links its runbook section, and each kind of alert routes where this page says.
- The heartbeat (`Watchdog`) goes nowhere: nothing outside the cluster notices if the whole alerting path is down. A dead man's switch service would; there's none on a free plan yet.
