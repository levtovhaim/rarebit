# Runbook: the logs (Loki and Alloy)

- **Alert(s):** none yet (ADR 0139 → Follow-ups)
- **Service:** the `loki` and `alloy` add-ons in namespace `logging`, project `logging` (`deploy/platform/loki`, `deploy/platform/alloy`); every environment
- **Severity:** ticket (logs help diagnose; players never notice them missing)
- **Last fired on purpose:** not yet: no alert

## What it is

Alloy (one pod) reads the logs of the app namespace's `game`, `validator` and `validator-migrate` pods through the Kubernetes API, as `kubectl logs` does, and sends them to Loki (one pod, `loki-0`). Loki keeps them 24 hours on a 2 GiB volume and deletes them within about a day and a few hours; `platform/env.sh down` deletes the volume with the cluster. Grafana reads them through its Loki data source. The web server's access log, Redis, Postgres and the add-ons are not collected: `kubectl logs` reads those while their pods live. On the always-on server (`ovh`) that can be long: each container's own log file stays on the disk until its pod is replaced, 30 MB at most (`platform/server/kubelet.yaml`), the lines Loki has deleted included. What is collected and for how long is in the privacy notice (`apps/web/src/locales/he.ts`, legal). Change it in the same pull request as anything here that changes either. `make deploy` pins both (the pods Alloy selects, the 24-hour retention), so such a change fails until its check changes too (ADR 0139).

## Read the logs

1. Open Grafana: `kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 8092:80` (on kind add `--context kind-rarebit`), then <http://127.0.0.1:8092> ([kind.md](kind.md), [eks.md](eks.md) → the password).
2. **Explore**, data source **Loki**. Each stream has the labels `namespace`, `app` (`game`, `validator`, `validator-migrate`), `pod`, `container` and `level`; everything else is a field of the JSON line.

| What | LogQL |
|---|---|
| The game's warnings and errors | `{app="game", level=~"warn\|error"}` |
| One room | `{app="game"} \| json \| room_id = "ABC234"` |
| Player reports ([game.md](game.md#reading-player-reports)) | `{app="game"} \| json \| msg = "player reported"` |
| The validator's failures | `{app="validator", level="error"}` |
| The migrate Job's last run | `{app="validator-migrate"}` |
| Lines a minute, per app | `sum by (app) (count_over_time({namespace="rarebit"}[1m]))` |

Lines older than 24 hours are refused at query time (`max_query_lookback`), and deleted soon after.

## Diagnose (first 5 minutes): no logs in Grafana

1. **The pods**, read-only: `kubectl -n logging get pods,pvc` (expect `loki-0` 1/1, one `alloy-…` 2/2, the claim `storage-loki-0` Bound), then `kubectl -n logging describe pod loki-0` for events. On prod the Applications: `kubectl -n argocd get applications loki alloy`.
2. **Alloy sends?** `kubectl -n logging logs deploy/alloy -c alloy --since=10m`: `level=error` lines from `loki.write` name what Loki answered (429, 5xx, refused). In Prometheus: `rate(loki_write_sent_entries_total[5m])` above 0, `loki_write_dropped_entries_total` flat.
3. **Alloy finds the pods?** Its UI shows each component's health and targets: `kubectl -n logging port-forward deploy/alloy 12345`, then <http://127.0.0.1:12345> (read-only: it shows the config, no secrets in it). `discovery.kubernetes.pods` should list one target per game and validator container; none means its Role is missing in `rarebit` (`kubectl -n rarebit get role,rolebinding alloy`) or the pods' `app.kubernetes.io/name` changed.
4. **Loki takes them?** `kubectl -n logging logs loki-0 --since=10m`; in Prometheus `sum by (reason) (rate(loki_discarded_samples_total[5m]))` (`rate_limited`: over 1 MB/s; `greater_than_max_sample_age`: lines older than 24 hours, after a long outage).
5. **Grafana reaches Loki?** Its data source page → **Save & test**. A timeout with both pods healthy is the NetworkPolicy: Loki lets in only the pods labelled `app.kubernetes.io/name: grafana` and `prometheus` in `monitoring`, and Alloy in `logging` (`kubectl -n logging get networkpolicy loki -o yaml`).

## Failure modes

| Symptom | Cause | Fix |
|---|---|---|
| `loki-0` Pending, its claim Pending | No default StorageClass (prod: the EBS CSI add-on's gp3 class, `infra/modules/eks`) | Find why the class is missing (`kubectl get storageclass`); the claim binds once it exists |
| `loki-0` restarts, `OOMKilled` | A burst of queries or lines past its 512 Mi limit | Narrow the query's range or labels. If it recurs, raise `singleBinary.resources` and `GOMEMLIMIT` together, by pull request |
| Lines refused, `rate_limited` | A log loop: one pod writing far more than usual | Find the pod (`sum by (pod) (rate({namespace="rarebit"}[1m]))` before the cut, or `kubectl logs`), fix its cause. The limit protects the volume; raise it only for a known reason |
| The volume full (`no space left on device` in Loki's log) | More than 2 GiB within the retention, which the rate limit should prevent | Raise `singleBinary.persistence.size` by pull request (the claim resizes if its class allows it), or lower the rate limit |
| Each line twice | Alloy restarted and sent recent lines again (its positions are on an emptyDir); Loki drops exact repeats only | Harmless; the query's `count_over_time` overcounts for those minutes |
| Grafana: "Data source connected, but no labels found" | Nothing sent yet: a fresh cluster, or Alloy down | Diagnose steps 2 and 3 |
| `env.sh down` stops at "the logs' volume" | The EBS volume wasn't deleted within 10 minutes: the CSI driver is down, or the volume is stuck attaching | `kubectl get pv`, then the EBS CSI controller's log (`kubectl -n kube-system logs deploy/ebs-csi-controller -c csi-provisioner`). Run `down` again once it's gone. A volume left after the cluster is a leak, and it holds player nicknames and reported answers: delete it first (state-changing, rule 2: a human runs `aws ec2 delete-volume --volume-id <id>` after checking its tags; its claim was in namespace `logging`) |

## Verify

Within a minute of a game: `{app="game"}` shows its lines, each once; `{app="web"}` shows nothing (not collected). After a teardown: `platform/env.sh status` lists no volume.

## The first live run (not verified yet)

`make deploy` checks the render. The server runs both add-ons since 2026-12-23, Synced and Healthy, but the rest of these checks isn't recorded for any environment yet. On the server, on kind (`make kind-up`) and at the next prod `up`:

1. `kubectl -n argocd get applications loki alloy`: both Synced and Healthy (Alloy may retry until Loki's namespace exists).
2. `kubectl -n logging get pods,pvc`: `loki-0` 1/1, `alloy-…` 2/2, the claim Bound (2Gi).
3. `make kind-smoke` (or the bots in prod), then in Grafana `{app="game"}` and `{app="validator"}` show the game's lines; `sum(count_over_time({app="game"} |= "listening" [1h]))` equals the number of game pods started in that hour (each line once).
4. `{app="web"}` and `{namespace=~".+", namespace!="rarebit"}` return nothing.
5. The NetworkPolicy, from a pod that isn't let in (state-changing, rule 2: a human runs it): `kubectl -n default run np-check --rm -i --restart=Never --image=busybox@sha256:<digest> -- wget -qO- -T 3 http://loki.logging.svc.cluster.local:3100/ready` times out, while Grafana's **Save & test** passes. In `default`, not `rarebit`: the image rules refuse Docker Hub's images there (ADR 0162), and Loki lets in only Alloy and Grafana from any namespace.
6. Prometheus has both targets up: `up{namespace="logging"}` is 1 for Loki and Alloy.
7. Prod: `platform/env.sh down` prints the step "The logs and their volume" and goes on; the leak check finds no volume.

## Roll back or escalate

Deleting the two add-on files (`deploy/envs/<env>/platform/loki.yaml`, `alloy.yaml`) by pull request removes both Applications. Their workloads stay (ADR 0058): a human deletes namespace `logging` (rule 2). Nothing else depends on them: the services log to stdout either way.
