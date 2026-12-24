# Runbook: Alertmanager, where alerts go, and firing one on purpose

- **Alert(s):** the chart's own, about the alerting path itself: `AlertmanagerFailedToSendAlerts`, `AlertmanagerConfigInconsistent`, `PrometheusNotConnectedToAlertmanagers`, `PrometheusRuleFailures` (kube-prometheus-stack's default rules, with their upstream runbook links); and the heartbeat check's email when `Watchdog`'s pings stop
- **Service:** the platform: kube-prometheus-stack in `monitoring` ([`deploy/platform/kube-prometheus-stack`](../../deploy/platform/kube-prometheus-stack/values.yaml), ADRs 0053, 0100, 0110), its destinations in SSM ([`infra/live/_global/alerting`](../../infra/live/_global/alerting/terragrunt.hcl)) through External Secrets
- **Severity:** ticket: alerts still show in Alertmanager and Grafana while delivery is broken
- **Last fired on purpose:** 2026-12-01, on kind: `AlertmanagerFailedToSendAlerts` (no Slack Secret there, so every notification failed, as this page says), with Alertmanager holding each drill's alert (`amtool alert query`); the NetworkPolicy refused a game pod (timeout) and admitted Grafana (200), and Prometheus kept delivering

## What it means

Prometheus evaluates the rules (ours in [`deploy/platform/alerts`](../../deploy/platform/alerts), the chart's own) and sends what fires to Alertmanager, which routes it:

| Alert | Goes to | Repeats |
|---|---|---|
| `severity: critical` (a page) | the Slack channel | every hour until resolved or silenced |
| `severity: warning` (a ticket), or no severity | the Slack channel | every 12 hours |
| `Watchdog` (always firing, the dead man's switch) | the heartbeat check (healthchecks.io), which emails when the pings stop | every 1 to 2 minutes |
| `AlertmanagerFailedToSendAlerts` | the heartbeat check's failure path (an email at once) and the Slack channel: whichever still works | every 12 hours |
| `severity: info`, `InfoInhibitor` | nowhere (Alertmanager and Grafana only) | |
| anything in a preview's namespace (`pr-<number>`) | nowhere (Alertmanager and Grafana only): a pull request's broken game pages nobody | |

A critical alert hides the warning one of the same name and namespace (inhibit rules), so the SLO's page and ticket don't both post.

**The URLs are secrets** (ADR 0110). Alertmanager reads each from a file in an optional Secret in `monitoring`:
- `alertmanager-slack`, file `url`: the Slack incoming webhook;
- `alertmanager-heartbeat`, files `url` (the check's ping) and `fail-url` (the same plus `/fail`).

On the server, a person types both into `bash platform/server.sh secrets`, which writes the two Secrets ([server.md](server.md#install)). Nothing there reads SSM.

In prod, External Secrets makes both from the SSM parameters `/rarebit/global/alerting/slack-webhook-url` and `/rarebit/global/alerting/heartbeat-url`, which a person writes once (Fix: Turn delivery on) and which outlive every teardown. Until a parameter exists, its ExternalSecret makes no Secret and stays Ready (so an up isn't held), and `plat env up` warns about it. Without a Secret, Alertmanager runs, holds every alert, and each notification to that destination fails. That's what `AlertmanagerFailedToSendAlerts` reports, so on a cluster without them (kind, by default) it fires by design.

**The heartbeat check's emails:**

| Email | Means |
|---|---|
| "down" while prod is down (about 7 minutes after a teardown or `plat env down`) | Expected: nothing pings it. Each up sends an "up" |
| "down" while prod is up, with no `/fail` in the check's log | The whole alerting path is down: Prometheus, Alertmanager, the cluster or its way out. Diagnose, step 5 |
| "down" from a `/fail` ping, then "up" a minute or two later | A delivery failed (often Slack's webhook): the ping's body in the check's log names the integration. Diagnose, step 2 |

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
2. Why a notification failed: `kubectl -n monitoring logs alertmanager-kube-prometheus-stack-alertmanager-0 -c alertmanager | grep -i 'notify'`. "no such file or directory" for `/etc/alertmanager/slack/url` or `/etc/alertmanager/heartbeat/url` means no Secret (in prod: step 6); a 404 or `invalid_token` from Slack means a revoked or wrong webhook; a 404 from the heartbeat means a deleted check.
3. Is Prometheus sending at all: `prometheus_notifications_alertmanagers_discovered` is 1, and `rate(prometheus_notifications_errors_total[5m])` is 0.
4. A rule that doesn't load: `PrometheusRuleFailures`, and the operator's log (`kubectl -n monitoring logs deploy/kube-prometheus-stack-operator | grep -i rule`). The rules pass `promtool check rules` in `make deploy`, so this points at a CRD or operator problem.
5. The heartbeat says "down" while prod is up: is anything there? `plat status` (the cluster, its nodes, Argo CD), then `kubectl -n monitoring get pods` (Prometheus and Alertmanager running), then whether Watchdog fires (`amtool ... alert query alertname=Watchdog`). Watchdog firing and pings not arriving: Alertmanager's log (step 2) for the heartbeat's errors.
6. In prod, a Secret missing: `kubectl -n monitoring get externalsecret alertmanager-slack alertmanager-heartbeat`. `READY` True with reason `SecretDeleted` means its parameter doesn't exist (`aws ssm describe-parameters --parameter-filters Key=Name,Option=BeginsWith,Values=/rarebit/global/alerting/` lists them, never their values): Fix, Turn delivery on. `READY` False with `AccessDenied` means prod's External Secrets role doesn't name it (`infra/live/prod/eks`, from `shared.hcl`).

## Fix

**Turn delivery on, on the server:** make the webhook and the check as in steps 1 and 2 below, then run `bash platform/server.sh secrets` in a terminal and paste each URL when it asks (nothing shows). Then Verify.

**Turn delivery on, in prod** (once; the parameters outlive every teardown, ADR 0110). Both URLs are credentials: anyone with the webhook can post to the channel, and anyone with the ping URL can keep the heartbeat green while alerting is down.

1. **Slack** (free plan): in the workspace, make a channel for alerts. At https://api.slack.com/apps → **Create New App** → **From scratch**, name it (e.g. "Rarebit Alertmanager") in that workspace → **Incoming Webhooks** → turn on **Activate Incoming Webhooks** → **Add New Webhook to Workspace** → pick the channel → **Allow**. Copy the webhook URL (`https://hooks.slack.com/services/...`).
2. **The heartbeat** (healthchecks.io, the free Hobbyist plan): sign up at https://healthchecks.io → **Add Check** → name it (e.g. `rarebit-alertmanager`) → **Schedule**: Simple, **Period** 2 minutes, **Grace Time** 5 minutes → **Save**. Under **Integrations** on the check, keep **Email** (the account's address) on. Copy the ping URL (`https://hc-ping.com/<uuid>`).
3. **SSM**, from WSL at the repo root after `aws login --profile rarebit`. State-changing, so a person runs it (CLAUDE.md rule 2); it costs nothing (two standard-tier parameters, `docs/cost.md`). `read -rs` keeps each URL out of the shell's history and off the screen:
   ```bash
   cd infra/live/_global/github-oidc && terragrunt apply   # first time only: the plan role's deny of this unit's state (1 to change)
   cd ../alerting
   read -rsp 'Slack webhook URL: ' TF_VAR_slack_webhook_url; echo
   read -rsp 'Heartbeat ping URL: ' TF_VAR_heartbeat_url; echo
   export TF_VAR_slack_webhook_url TF_VAR_heartbeat_url
   terragrunt apply   # the plan: 2 to add, each value "(write-only attribute)"
   unset TF_VAR_slack_webhook_url TF_VAR_heartbeat_url
   ```
   That's bash. In zsh (WSL's default shell here), `read -p` means something else ("no coprocess"): use `read -rs "TF_VAR_slack_webhook_url?Slack webhook URL: "; echo`, and the same for the heartbeat. To check what you pasted without showing it: `echo ${#TF_VAR_slack_webhook_url}` (about 80 characters) and the first 33, `https://hooks.slack.com/services/`.
   Read back (names and versions, never values): `aws ssm describe-parameters --parameter-filters Key=Name,Option=BeginsWith,Values=/rarebit/global/alerting/`.
4. **The next `plat env up`** gives prod's External Secrets role the two ARNs (the eks unit), and External Secrets makes both Secrets within its first sync. On a running cluster, nothing to wait for: force a sync with `kubectl -n monitoring annotate externalsecret alertmanager-slack alertmanager-heartbeat force-sync="$(date +%s)" --overwrite`. Then Verify.

Every plan or apply of `_global/alerting` needs both URLs in the shell, even with no new value: the AWS provider wants a value in the config, though it sends one only when a version changes. For such a run (a tag change, say), export the current values from SSM instead of pasting them, e.g. `export TF_VAR_slack_webhook_url="$(aws ssm get-parameter --name /rarebit/global/alerting/slack-webhook-url --with-decryption --query Parameter.Value --output text)"`, and the same for `heartbeat_url`; `unset` both after.

**On kind** (no External Secrets): the Slack Secret by hand, as below; it dies with the cluster, so again after `make kind-up`. Never the heartbeat's Secret on kind: its pings would keep prod's check green.

```bash
read -rs url   # paste the webhook URL, then Enter; nothing is echoed
printf %s "$url" | kubectl --context kind-rarebit -n monitoring create secret generic alertmanager-slack \
  --from-file=url=/dev/stdin --dry-run=client -o yaml | kubectl --context kind-rarebit apply -f -
unset url
```

Alertmanager reads the files at each notification: no restart. The kubelet refreshes a mounted Secret within about a minute.

**A 404 `no_service` from Slack** in Alertmanager's log (`Notify failed … unexpected status code 404: no_service`) means the stored webhook was removed or revoked in Slack: replace it as below. Seen on 2026-12-02, when the first webhook was removed after it leaked.

**Replace the webhook** (it leaked, or someone left): create a new one in Slack. On the server: run `bash platform/server.sh secrets` again and paste the new URL; Enter keeps what's set for the rest. In prod: raise `slack_webhook_url_version` by one in `infra/live/_global/alerting/terragrunt.hcl` (a pull request), then the apply above with the new URL; External Secrets picks it up within its hour, or at once with the force-sync above. Fire a test alert and see it arrive (Verify), then **revoke the old webhook in Slack**: until then, the old URL still posts. **Replace the heartbeat** the same way: a new check, its URL typed into `secrets` on the server or `heartbeat_url_version` raised in prod, then delete the old check.

**Silence an alert** while you work on it (expires by itself; Alertmanager keeps silences in its pod's emptyDir, so a restart forgets them):
```bash
amtool --alertmanager.url=http://127.0.0.1:9093 silence add alertname=GameNotReady namespace=rarebit --duration=2h --comment="<why>"
```

## Verify

**The Secrets, in prod** (read-only): both ExternalSecrets `READY` True with `SecretSynced`, the Secrets there, and the files in Alertmanager's pod:
```bash
kubectl -n monitoring get externalsecret alertmanager-slack alertmanager-heartbeat
kubectl -n monitoring get secret alertmanager-slack alertmanager-heartbeat
kubectl -n monitoring exec alertmanager-kube-prometheus-stack-alertmanager-0 -c alertmanager -- ls /etc/alertmanager/slack /etc/alertmanager/heartbeat
```
`url` in the first folder, `fail-url` and `url` in the second. The heartbeat check turns "up" (green) within about two minutes of Alertmanager starting, and its log shows a POST every minute or two.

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
| `GameAddressLimited` | A test branch whose `deploy/envs/kind/game/values.yaml` sets `RATE_LIMIT_ROOMS: "1"`, on a kind cluster pointed at it, and a `bots load` run of more rooms than that through `kubectl port-forward` (one address), for 15 minutes. |
| `GameRedisMemoryHigh` | In the Redis pod, read `used_memory` (`redis-cli INFO memory`), then `redis-cli CONFIG SET maxmemory <used_memory / 0.8>` for 7 minutes, and back to `160mb` (a Redis restart resets it too). Not below `used_memory`: Redis then refuses writes, and `GameNotReady` follows. |
| `GameAnswerAckSlow`, `GameAnswerAckBudgetBurn` | `redis-cli CLIENT PAUSE 400 WRITE` every half second for 15 minutes during a `bots load` run: every answer's write waits. (`DEBUG SLEEP` would do it too, but Redis turns the `DEBUG` command off by default.) |
| `GameRoomsOverdue` | During a `bots load` run, take a room in play (`redis-cli ZRANGE rb:deadlines 0 0`) and hold its lease as no pod would: `redis-cli SET rb:lease:<CODE> drill` (no expiry). Every pod's claim on it fails, so it goes overdue 15 s after its deadline; after 7 minutes, `redis-cli DEL rb:lease:<CODE>`, and the next sweep moves it on. That room's bots fail their game. |
| `ValidatorNotReady`, `ValidatorErrors` | Hibernate Postgres: annotate its Cluster `cnpg.io/hibernation=on` for 12 minutes with a `bots load` run, then remove the annotation. |
| `ValidatorMigrateFailed` | A test branch whose migrate Job gets a wrong `DATABASE_URL`, on a kind cluster pointed at it. |
| `ValidatorNormalizerMismatch` | A test branch with a changed normalizer version, and its migrate Job removed. |
| `AnswerCountsNotSaved` | Not on kind: it looks back 3 days, and Prometheus there keeps one. Its unit tests cover it; on the server it fires 3 days after the workflow `answer counts` is disabled in the repository's Actions. |
| `IngestDown` | A test branch whose `deploy/envs/kind/ingest/values.yaml` sets `replicas: 0`, on a kind cluster pointed at it: no pod runs, so nothing is scraped (`IngestDown` after 30 minutes; `IngestNotReady` stays quiet, no replica being asked for). |
| `IngestDroppingAnswers` | `redis-cli XADD rb:answers \* v 1` in the Redis pod: an event without the game's fields, counted `malformed`. |
| `IngestNotReady`, `IngestBehind` | Hibernate Postgres as for `ValidatorNotReady`, on an ingest Deployment more than 10 minutes old, during a `bots load` run, until both fire: every ingest pod fails its `postgres` check (`IngestNotReady` after 15 minutes), and stores nothing while the game's answers wait unread (`IngestBehind` 15 minutes after the lag passes 1000). About 20 minutes with a load that writes 1000 answers in its first 5. `ValidatorNotReady` fires with them. |
| `IngestLagUnknown` | In the Redis pod, take `XINFO` from the user ingest connects as for 20 minutes, then give it back: `ACL SETUSER default -xinfo`, later `ACL SETUSER default +xinfo` (ingest has no Redis user of its own yet, #458; the game never calls `XINFO`). The pods stay ready, and their lag gauges read NaN. |
| `PolicyViolation` | `kubectl -n rarebit create cronjob tagged --image=redis:8 --schedule='0 0 1 1 *' --dry-run=server` (an image by tag, in a CronJob: Pod Security, which runs before the webhooks, refuses a bare pod in `rarebit` that lacks the restricted settings, but not a CronJob). The image rules refuse it (ADR 0162), the refusal counts, and nothing is created. |
| `KedaScaledObjectFallback` | A NetworkPolicy made by hand in `monitoring` that denies ingress to Prometheus from the `keda` namespace, for 15 minutes; then delete it. **Restart KEDA's operator after applying it** (`kubectl -n keda rollout restart deploy/keda-operator`): a NetworkPolicy doesn't cut a connection that's already open, and KEDA keeps one open to Prometheus. |
| `ProdUpOvernight` | Not on kind: it counts only EC2 nodes. Its unit tests cover it; in prod it fires by itself the first morning prod is still up. |

## Roll back or escalate

A bad Alertmanager config never reaches a cluster: `make deploy` runs `amtool check-config` and the route tests (`deploy/test/alerts.sh`). If one does, the operator keeps the last good config and reports it; revert the PR.

## Prevention

- `deploy/test/alerts.sh` (in `make deploy`): every rule loads and has a unit test where it fires and one where it stays quiet, every alert links its runbook section, and each kind of alert routes where this page says.
- The heartbeat (`Watchdog`) pings a check outside the cluster, which emails when the pings stop, and a delivery failure reaches that check's failure path as well as Slack (ADR 0110). `deploy/test/alerts.sh` checks both routes, that the ping repeats within 5 minutes, and that no webhook or ping URL is in Alertmanager's config or in any file git tracks.
- `plat env up` warns at its start and its end when either parameter is missing.
