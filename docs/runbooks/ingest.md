# Runbook: ingest

- **Alert(s):** none yet. Its alerts go in `deploy/platform/alerts/` (ADR 0100), each linking a section of this runbook.
- **Service:** `catalog/ingest.yaml`
- **Severity:** none yet
- **Last fired on purpose:** never (no alerts yet)

Reads the game's scored answers from the Redis stream and stores them in Postgres, anonymous, for the rarity job. Its settings, endpoints and image contract are in [apps/ingest/README.md](../../apps/ingest/README.md). Made by `plat new-service` (ADR 0102): replace this page's generic steps with the service's own as it grows.

## What it means

A failure mode of `ingest`: its pods aren't ready, its requests fail, or it isn't deployed at all.

## Impact on players

What players notice when it's down, by its tier in `catalog/ingest.yaml` (catalog/README.md → Tiers).

## Diagnose (first 5 minutes)

1. Argo CD's view: is the Application Synced and Healthy, at the commit and image prod pins?

   ```bash
   kubectl -n argocd get application ingest
   kubectl -n rarebit get deploy ingest -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
   cat deploy/envs/prod/ingest/image-tags.yaml
   ```

2. The pods, newest events first, then the logs (JSON, one object per line):

   ```bash
   kubectl -n rarebit get pods -l app.kubernetes.io/name=ingest
   kubectl -n rarebit get events --sort-by=.lastTimestamp | grep ingest
   kubectl -n rarebit logs -l app.kubernetes.io/name=ingest --tail=50
   kubectl -n rarebit logs <pod> --previous
   ```

   An `invalid configuration` line names every bad setting (apps/ingest/README.md → Settings).
3. Its metrics in Grafana's Explore: the error ratio and the p95 latency.

   ```promql
   sum(rate(ingest_http_requests_total{code=~"5.."}[5m])) / sum(rate(ingest_http_requests_total[5m]))
   histogram_quantile(0.95, sum by (le) (rate(ingest_http_request_duration_seconds_bucket[5m])))
   ```

## Fix

- **Not deployed, or the Application says the image tag is missing:** prod has no pin yet. The first main build that pushes its image opens a promotion pull request that writes `deploy/envs/prod/ingest/image-tags.yaml` (ADR 0084); check that build's `image` job.
- **CrashLoopBackOff with `invalid configuration`:** fix the setting in `deploy/apps/ingest/values.yaml` or the environment's layer, by pull request.
- **A bad release:** revert the promotion pull request that pinned it (a pull request: CLAUDE.md rule 1). Argo CD rolls back to the earlier pin. Never `kubectl edit`: Argo CD's self-heal puts git's state back.

## Verify

The Application is Synced and Healthy, every pod is ready, and the error ratio above is back to its usual value.

## Roll back or escalate

Revert the promotion as above, and tell the owner in `catalog/ingest.yaml`.

## Prevention

Give each failure mode that hurts players an alert in `deploy/platform/alerts/` and a section here, and fire it once on purpose (docs/runbooks/alerts.md).
