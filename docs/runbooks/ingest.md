# Runbook: ingest

- **Alert(s):** `IngestBehind`, `IngestDroppingAnswers`, `IngestNotReady`, `IngestDown` ([rules](../../deploy/platform/alerts/ingest.yaml), ADR 0168)
- **Service:** `catalog/ingest.yaml`
- **Severity:** ticket, all three (tier 3: players never see it)
- **Last fired on purpose:** not yet live. Each alert fires and stays quiet in its unit test (`deploy/test/alerts/ingest.test.yaml`); the first live drill is the first time it runs in an environment (Prevention).

Reads the game's scored answers from the Redis stream `rb:answers` and stores one row per answer, with no room, player or address, in Postgres (`ingest.answers`), for the rarity job (ADR 0168). Its settings, endpoints and metrics are in [apps/ingest/README.md](../../apps/ingest/README.md).

## What it means

Ingest is behind, stopped, or dropping entries: its pods aren't ready, `ingest_stream_lag_entries` or `ingest_stream_pending_entries` grows, or `ingest_entries_total` counts results other than `stored` and `duplicate`.

### IngestBehind

More than 1000 answers have waited in the stream for 15 minutes, unread (`ingest_stream_lag_entries`) or read and not acknowledged (`ingest_stream_pending_entries`). Ingest can't keep up, can't read, or can't store: a batch failing over and over leaves its entries pending. Redis keeps nothing on disk, so what ingest hasn't stored by the next teardown or Redis restart is lost.

### IngestDroppingAnswers

Ingest acknowledged answers in the last 30 minutes without storing them: `ingest_entries_total` with result `malformed`, `out_of_window`, `rejected` or `gone`. Each is lost for good. The result says which kind (Fix below), and the pods' warning lines name the field or the constraint, never a value.

### IngestNotReady

Every ingest pod has failed `/readyz` for 15 minutes, on a Deployment more than 10 minutes old. The pods run and are scraped, so `IngestDown` stays quiet, but they read nothing: Redis or Postgres doesn't answer, the `ingest` role can't insert into `ingest.answers`, or the consumer never started (it couldn't make the group or keep the partitions). `/readyz`'s body names which (Diagnose below). The lag gauges read NaN while ingest can't read the group, so `IngestBehind` can't fire meanwhile.

### IngestDown

Prometheus hasn't scraped an ingest pod successfully for 30 minutes: none is running, its `/metrics` don't answer, or its ServiceMonitor is gone. Nothing stores the answers meanwhile, and the two alerts above can't fire.

## Impact on players

None while they play: the game writes the stream whether ingest reads it or not. What's at risk is the answer history: the stream holds about 100,000 entries in a Redis that keeps nothing on disk, so entries ingest hasn't stored when Redis restarts, or when prod is torn down, are lost for good, and the rarity job counts fewer answers.

## Diagnose (first 5 minutes)

1. Argo CD's view and the pods:

   ```bash
   kubectl -n argocd get application ingest
   kubectl -n rarebit get pods -l app.kubernetes.io/name=ingest
   kubectl -n rarebit logs -l app.kubernetes.io/name=ingest --tail=50
   ```

   A pod that isn't ready logs `not ready` once, with the reason for each failed check (`redis`, `postgres`, `consumer`); an `invalid configuration` line names every bad setting.
2. Its metrics in Grafana's Explore:

   ```promql
   ingest_stream_lag_entries                                  # not read yet; -1: Redis can't tell; NaN: unknown
   ingest_stream_pending_entries                              # read, not acknowledged; NaN: unknown
   sum by (result) (rate(ingest_entries_total[5m]))           # what happens to entries
   sum by (op) (rate(ingest_errors_total[5m]))                # which calls fail
   sum(rate(game_answers_total[5m]))                          # what the game writes, for comparison
   ```

   NaN means the pod hasn't read the group yet, or its last read failed (`ingest_errors_total{op="info"}` counts those).

3. The group as Redis sees it (read-only):

   ```bash
   kubectl -n rarebit exec deploy/redis -- sh -c 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli XINFO GROUPS rb:answers'
   kubectl -n rarebit exec deploy/redis -- sh -c 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli XINFO CONSUMERS rb:answers ingest'
   ```

4. The rows, as the database's owner (read-only):

   ```bash
   kubectl -n rarebit exec rarebit-pg-1 -c postgres -- psql -d app -c \
     "SELECT date_trunc('day', answered_at) AS day, verdict, count(*) FROM ingest.answers GROUP BY 1, 2 ORDER BY 1 DESC, 2 LIMIT 20"
   ```

## Fix

| What you see | Why | What to do |
|---|---|---|
| `postgres`: `ingest.answers doesn't exist: has migrate run?` | The validator's `migrate` hasn't run with migration 0003 yet: on the first rollout, ingest's image can reach a cluster before the validator's | Check the `validator-migrate` Job ran to completion with the current validator image (`docs/runbooks/validator.md`); ingest becomes ready on its own after it |
| `postgres`: `can't use the schema ingest` or `can't insert into ingest.answers: has migrate granted it?` | `migrate` didn't grant the role: `VALIDATOR_INGEST_ROLE` missing, or `migrate` failed after the migrations | The Job's `migrate done` line must say `"ingest_role":"ingest"`; its error names the problem (`grant the ingest role: …`) |
| `password authentication failed for user "ingest"` | The role's password isn't the one in the Secret `rarebit-pg-ingest` | CloudNativePG sets it from that Secret (`cnpg.io/reload`); its Cluster status lists a role it couldn't reconcile: `kubectl -n rarebit get cluster rarebit-pg -o jsonpath='{.status.managedRolesStatus}'`. To make a new password, follow the validator's rotation steps (`docs/runbooks/validator.md`) with `rarebit-pg-ingest` and `deploy/ingest` (deleting the Secret is a human's step, rule 2) |
| `redis` not ready, `ingest_errors_total{op="read"}` rising | Redis is down, or its password changed | The game sees the same: `docs/runbooks/game.md` |
| `consumer`: `the consumer hasn't started` | Making the group or keeping the partitions failed at start, and the consumer is trying again: its `making the consumer group failed` or `keeping the answers' partitions failed` lines say why | The same causes as the `redis` and `postgres` rows; it becomes ready on its own once it starts |
| `NOGROUP` in a `reading the answer stream failed` line, once | Redis restarted empty (or the stream was deleted): ingest made the group again from the stream's start | Nothing: the next lines show it reading. What Redis lost is lost |
| `ingest_errors_total{op="store"}` rising, lag growing | Postgres is down, slow, or refusing the role | The pods' `storing answers failed` lines name the error; nothing is acknowledged meanwhile, so nothing is lost while the stream holds the entries |
| `ingest_entries_total{result="rejected"}` > 0 | Postgres refused a row for what it holds: a `Postgres refused an answer's row` line names the SQLSTATE and the constraint | The game and the table disagree on a field: compare the game's events with `apps/ingest/testdata/answer-event.json` and the table's checks; fix by pull request. The rejected entries are gone |
| `ingest_entries_total{result="malformed"}` > 0 | An event missing a field or with a value ingest refuses: `a malformed answer event` names the field | As above |
| `ingest_entries_total{result="out_of_window"}` > 0 | An event older than last month, or past the partitions made ahead, often because `maintain_partitions` keeps failing (`ingest_errors_total{op="maintain"}`, `ingest_partitions_until_seconds` in the past) | The `keeping the answers' partitions failed` line names the error; `migrate` also keeps the partitions on each run |
| Pending entries of a consumer whose pod is gone | It was killed with a batch in hand | Nothing: a live pod takes them over after `CLAIM_IDLE` (1 minute). A consumer left with 0 pending is harmless; removing it (`XGROUP DELCONSUMER`) is a write to Redis, a human's step |

A bad release: revert the promotion pull request that pinned it (a pull request: CLAUDE.md rule 1). Argo CD rolls back to the earlier pin; entries wait in the stream meanwhile.

## Verify

Every pod is ready, `ingest_stream_lag_entries` and `ingest_stream_pending_entries` are near 0, `ingest_entries_total{result="stored"}` follows `game_answers_total`, and the rows query above shows today's answers.

## Roll back or escalate

Revert the promotion as above, and tell the owner in `catalog/ingest.yaml`. Before a teardown, a lag near 0 means the stream's entries are in Postgres, and so in the last backup.

## Prevention

- Fire each alert once on purpose in the first environment ingest runs in: `IngestBehind` by scaling ingest to 0 while bots play, `IngestDown` the same way, `IngestNotReady` by hibernating Postgres, `IngestDroppingAnswers` with an event the table refuses (a write to Redis: a human's step). Record the date above.
- `make ingest-integration` kills a consumer before and after its commit, takes its entries over, loses the stream and drains mid-batch: run it whenever `apps/ingest` or the validator's migrations change.
