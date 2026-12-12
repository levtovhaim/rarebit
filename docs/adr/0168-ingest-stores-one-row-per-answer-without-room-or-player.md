# 0168. Ingest stores one row per answer, without room or player: monthly partitions owned by migrate, an insert-only role, acked after the commit

- **Status:** accepted
- **Date:** 2026-12-13
- **Deciders:** platform owner

## Context

- **The game already writes every player's scored answer to the Redis stream `rb:answers`** (ADR 0148), with an `answer_id` (`<room>:<round>:<player>`) unique per answer. Nothing reads it. The stream lives in a Redis that keeps nothing on disk and is capped at about 100,000 entries, so every teardown (nightly, ADR 0075) and every Redis restart loses it. The rarity table (CLAUDE.md → Data pipeline) needs the answers of many games, kept.
- **Delivery from a Redis consumer group is at least once:** an entry read and not acknowledged is delivered again, to the same consumer or, through `XAUTOCLAIM`, to another. A pod can be killed between any two steps.
- **What is kept is public:** the privacy notice (`apps/web/src/locales/he.ts`) says what the servers keep and for how long, and changes in the same pull request as the code.
- **Constraints:**
  - `validator migrate` owns the database's schema and is the only login that may change it; every other service gets a role of its own with only what it needs (ADRs 0014, 0155);
  - the same on prod, kind, every preview, from git, with no secret in git;
  - prod runs for a work session and is torn down (ADR 0143); its Postgres is restored from the previous generation's backup at each `env up` (ADR 0073), so rows outlive teardowns while the stream doesn't;
  - whether rarity stays relative to the room or uses all games is an open product question (issue 296): what ingest keeps must serve either.

## Decision

- **A Go service, `ingest`** (`plat new-service`, ADR 0102; tier 3), two replicas in one consumer group, `ingest`, each consumer named after its pod. A preview runs one, on the preview's own Redis and Postgres.
- **One row per answer, with no room, player or address:** `ingest.answers (answered_at, answer_hash, category, letter, answer_key, verdict)`.
  - `answered_at`: the event's time, to the hour (UTC); `answer_hash`: sha256 of `answer_id`.
  - `answer_key`: the validator's key the game scored the answer with (ADR 0169), but only where it isn't the player's own text. A valid answer's key is the word-list entry it matched, public text, and is kept. An answer the room voted for keeps its own key only when it's Hebrew letters alone. Every other answer (invalid, rejected, blocked, empty, scored while the validator was down) is stored with an empty key, so a number, an address or a name in Latin letters typed as an answer never reaches the database.
  - Nothing about the room, the player, the nickname, the points or the address, and not the answer as typed.
  - The primary key is `(answered_at, answer_hash)`: a redelivered entry is the same row, and `INSERT … ON CONFLICT DO NOTHING` skips it. The time is part of the key because a partitioned table's key must hold the partition key; an entry always carries the same time, so it always maps to the same row.
  - Rows, not counts: the rarity job aggregates them over any window or grouping, and computes again when the rule or the keys change; counts would need a record of the answers already counted anyway, and `UPDATE`.
- **Partitioned by month (UTC), kept 12 months.** `ingest.maintain_partitions()` creates the partitions from last month to two months ahead, drops every month older than the 12 before this one, and returns the window rows may fall in. It is `SECURITY DEFINER` (it runs as the schema's owner), takes an advisory lock, builds every name from the clock and the catalog only, and sets the session settings its statements read (search path, time zone, date style, tablespace, table access method). Ingest calls it at start and every hour; `migrate` calls it on every run after the word lists, and only logs a warning when it fails, so partition upkeep never holds up a content release. A row is gone 12 to 13 months after it was written; while prod is down, at its next `env up`.
- **`migrate` owns the schema** (migration `0003_ingest_answers.sql`, schema `ingest`), as it owns the word lists, **and grants the role**: CloudNativePG's second managed role, `ingest`, with its login in the Secret `rarebit-pg-ingest`, made like the validator's (ADR 0155: random once, kept by Argo CD with `ignoreDifferences`, `cnpg.io/reload`). On every run, after the word lists, with `VALIDATOR_INGEST_ROLE=ingest`, `migrate` calls `ingest.grant_writer` under the partitions' advisory lock. It takes back everything the role holds on the tables and sequences of `ingest` and `public` and on the functions of `ingest`, grants `USAGE` on `ingest`, `INSERT` on `ingest.answers` and `EXECUTE` on `maintain_partitions`, then checks through Postgres that the role can do nothing more, and fails naming what's wrong. The checks: no attribute besides LOGIN; no membership; no other privilege on any table, view or sequence `migrate` owns, in any schema, a grant to `PUBLIC` included; no `EXECUTE` on another function of `ingest` (Postgres lets every role call a new function, so a later migration that adds one revokes it from `PUBLIC`, or `migrate` fails here); no `CREATE` in the database or any schema. The role is limited to 12 connections (3 per pod, 4 pods while a rollout surges). The validator's read-only role isn't granted the schema, so it can't read the answers.
- **Acknowledged only after the commit:**
  - a consumer reads its own unacknowledged entries first (after a start, a restart under the same pod name, or any failed call), then new ones (`XREADGROUP >`, up to 100, waiting up to 2 s);
  - every 30 s it takes over the entries other consumers read and left unacknowledged for 60 s (`CLAIM_IDLE`, `XAUTOCLAIM`): a killed pod's batch is stored by another within about 90 s;
  - a batch is one `INSERT … SELECT FROM unnest(…)` in one transaction (10 s at most), then one `XACK` for all its entries (3 s of its own). On any failure nothing is acknowledged, and the consumer reads its own entries again after a backoff (doubling from 0.2 s to 5 s, each wait drawn from the step's upper half). The Redis client's own retries are off: a retried read could hide a reply lost on the way.
  - an entry that can never be stored is acknowledged and counted, never retried: malformed, outside the partitions' window, refused by Postgres for what it holds (SQLSTATE classes 22 and 23, found by storing the batch's rows one at a time), or deleted from the stream before it was stored. Logs name the field or the constraint, never a value.
- **A lost stream is made again:** when Redis answers `NOGROUP` (it restarted empty, or the stream was deleted), ingest creates the group from the stream's start (`MKSTREAM`, from `0`), so events the game wrote since are read too.
- **Runtime contract (rule 7):**
  - `/readyz` is 503 while draining, while Redis doesn't answer `PING`, while Postgres doesn't let the role insert into `ingest.answers` (checked on a pool of its own, within 0.8 s), or until the consumer has started (its group made and its partitions' window known), so a pod that can't consume stays out of a rollout; `/healthz` never checks a dependency.
  - On SIGTERM, the consumer starts no new read; it finishes the read in flight and the batch in hand, stored and acknowledged under their own deadlines, then leaves the group if nothing of its own is pending, in one Redis script (`XPENDING`, then `XGROUP DELCONSUMER` only if empty), all within 21 s, inside the pod's 30 s grace period. A pod that stops with entries pending leaves them to the other's takeover.
  - Metrics: `ingest_entries_total{result}` (`stored`, `duplicate`, `malformed`, `out_of_window`, `rejected`, `gone`), `ingest_entries_redelivered_total`, `ingest_errors_total{op}`, `ingest_batch_duration_seconds`, `ingest_stream_lag_entries`, `ingest_stream_pending_entries`, `ingest_partitions_until_seconds`.
- **Alerts, all tickets** (`deploy/platform/alerts/ingest.yaml`): `IngestBehind` (over 1000 entries unread or unacknowledged for 15 minutes), `IngestDroppingAnswers` (any entry acknowledged without a row in 30 minutes), `IngestDown` (no scrape for 30 minutes); none during a teardown.
- **Network:** a preview's `allow-same-namespace` policy already admits ingest to its Redis and Postgres; the app namespace has no NetworkPolicy yet (issue 72). The policies that come for Redis and Postgres there must admit `app.kubernetes.io/name: ingest`.
- **The privacy notice** says what the rows hold, that they are deleted within 13 months, and that old backups may keep a copy longer.

## Alternatives considered

| Option | Why not |
|---|---|
| Counts per category, letter and key, updated as answers come | A redelivered entry can't be told from a new one without keeping each answer anyway; the role would need `UPDATE`; a count can't be windowed, recomputed with a new key, or split another way when the rarity rule is decided. |
| Ingest owns its tables and migrates them itself | Two migrators on one database, and ingest's login would own tables (it could drop or rewrite them); ADR 0155 keeps the owner's login to `migrate` alone. |
| Acknowledge on read (`NOACK`), or before the commit | A pod killed between the read and the commit loses the batch. |
| Deduplicate on the stream entry's id | Stream ids start again when Redis loses the stream (every `env up`); `answer_id` is the game's own and stable (ADR 0148). |
| A partition manager extension or a CronJob | One more component or one more Job and its role; a function in the schema, called by `migrate` and ingest, keeps it in one place and needs no privilege beyond `EXECUTE`. |
| Keep the answer as typed, or the room and player | More than the rarity job needs, and it would tie an answer to a game or a person. |
| A message broker (Kafka, a managed queue) | The stream exists, and the volume is a few answers a second at most; a broker is another always-on cost. |

## Consequences

- **Good:**
  - an answer that reached the stream is stored once, whatever crashes, redeliveries or takeovers happen (the integration tests kill a consumer before and after its commit);
  - the role can only add rows: Postgres refuses it reading, changing or deleting them, and any schema change;
  - the rarity rule stays open: the rows serve a room-relative or a global rule, over any window.
- **Bad / risks:**
  - **Entries Redis loses before ingest reads them are gone:** Redis keeps nothing on disk, so the minutes before a teardown, or before a Redis restart while ingest is behind, can be lost. `IngestBehind` tells only after 15 minutes.
  - An entry older than last month (a very long outage) is dropped, counted `out_of_window`. A batch doesn't meet the partitions' upper edge: they are made two months ahead.
  - **The hash is pseudonymous, not anonymous:** `answer_id` is built from the room code, the round and the player's id, so whoever holds those for a game (its players, the game's Redis while the room lives) can compute a row's hash and find it. It's unkeyed on purpose: a keyed hash would need a secret that outlives every environment, and the row holds nothing a game's players didn't already see.
  - An answer the room voted for keeps its key when it's Hebrew letters, so a Hebrew word or name typed as an answer can be kept 12 months, though linked to no player or room.
  - **An entry that is always refused but not as malformed** (a reply Redis can't parse, say) fails its batch every time: the consumer backs off and retries, and its pending count grows until `IngestBehind` fires. A dead-letter step is left out until such an entry is seen.
  - `gone` is counted only for an entry ingest saw: one trimmed from the stream before any consumer read it leaves no trace but a lag that drops.
  - A failover of Redis between the commit and the `XACK` can deliver a batch again; the rows are the same, counted `duplicate`.
  - Old backup generations keep rows past the 12 months until they are deleted by hand (ADR 0073); the notice says so.
  - **The first rollout:** ingest's pods stay unready until the validator image with migration 0003 has run `migrate` (its promotion), and until CloudNativePG has made the role; `migrate` waits up to 2 minutes for both roles.
- **Follow-ups:**
  - the `rarity` job that reads these rows (its own issue);
  - a dashboard panel on ingest's lag and results, and each alert fired once on purpose in a live environment;
  - `env.sh down` letting ingest catch up before the last backup;
  - the app namespace's NetworkPolicies (issue 72) admitting ingest to Redis and Postgres;
  - the local stack (`compose/`) doesn't run ingest.

## How we'll know it was right

- `ingest_entries_total{result="stored"}` follows the game's `game_answers_total`, `duplicate` stays a small share, and the lag stays near 0 while prod runs.
- The integration tests (`make ingest-integration`) keep proving one row per answer through kills, takeovers, a lost stream and a drain; the validator's Postgres tests keep proving the role can't do more than insert (`TestIngestWriterRole`).
- Revisit if the rarity job needs a shape these rows can't give, or if the volume outgrows one Postgres instance.
