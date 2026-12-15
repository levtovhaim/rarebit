# 0168. Ingest stores one row per answer, with no room or player, kept 12 months

- **Status:** accepted
- **Date:** 2026-12-13
- **Deciders:** platform owner

## Context

- **The game already writes every player's scored answer to the Redis stream `rb:answers`** (ADR 0148), with an `answer_id` (`<room>:<round>:<player>`) unique per answer. Nothing reads it. The stream lives in a Redis that keeps nothing on disk and is capped at about 100,000 entries, so every teardown (nightly, ADR 0075) and every Redis restart loses it. The rarity table (CLAUDE.md → Data pipeline) needs the answers of many games, kept.
- **What is kept is public:** the privacy notice (`apps/web/src/locales/he.ts`) says what the servers keep and for how long, and changes in the same pull request as the code.
- **Constraints:**
  - the same on prod, kind, every preview, from git, with no secret in git;
  - prod runs for a work session and is torn down (ADR 0143); its Postgres is restored from the previous generation's backup at each `env up` (ADR 0073), so rows outlive teardowns while the stream doesn't;
  - whether rarity stays relative to the room or uses all games is an open product question (issue 296): what ingest keeps must serve either.
- How the table is owned, kept and written is ADR 0177; how an entry gets from the stream into it, once, is ADR 0178.

## Decision

- **A Go service, `ingest`** (`plat new-service`, ADR 0102; tier 3), two replicas reading the stream. A preview runs one, on the preview's own Redis and Postgres.
- **A preview older than ingest runs without it:** the previews set reads each service's values files at the pull request's commit, which for a pull request older than ingest has none for it. So the set leaves out a service the preview's state names no image for, rather than failing that whole preview; an image that fails the checks still shows as `invalid` (ADR 0082). `make deploy` renders the set's template for each case.
- **One row per answer, with no room, player or address:** `ingest.answers (answered_at, answer_hash, category, letter, answer_key, verdict)`.
  - `answered_at`: the event's time, to the hour (UTC); `answer_hash`: sha256 of `answer_id`.
  - `answer_key`: the validator's key the game scored the answer with (ADR 0169), but only where it isn't the player's own text. A valid answer's key is the word-list entry it matched, public text, and is kept. An answer the room voted for keeps its own key only when it's Hebrew letters alone. Every other answer (invalid, rejected, blocked, empty, scored while the validator was down) is stored with an empty key, so a number, an address or a name in Latin letters typed as an answer never reaches the database.
  - Nothing about the room, the player, the nickname, the points or the address, and not the answer as typed.
  - The primary key is `(answered_at, answer_hash)`, so the same answer is always the same row (ADR 0178 relies on it). The time is part of the key because a partitioned table's key must hold the partition key; an entry always carries the same time, so it always maps to the same row.
  - Rows, not counts: the rarity job aggregates them over any window or grouping, and computes again when the rule or the keys change; counts would need a record of the answers already counted anyway, and `UPDATE`.
- **Kept 12 months:** a row is gone 12 to 13 months after it was written (monthly partitions, ADR 0177); while prod is down, at its next `env up`.
- **Runtime contract (rule 7):**
  - `/readyz` is 503 while draining, while Redis doesn't answer `PING`, while Postgres doesn't let the role insert into `ingest.answers` (checked on a pool of its own, within 0.8 s), or until the consumer has started (its group made and its partitions' window known), so a pod that can't consume stays out of a rollout; `/healthz` never checks a dependency.
  - SIGTERM drains as ADR 0178 says, within the pod's 30 s grace period.
  - Metrics: `ingest_entries_total{result}` (`stored`, `duplicate`, `malformed`, `out_of_window`, `rejected`, `gone`), `ingest_entries_redelivered_total`, `ingest_errors_total{op}`, `ingest_batch_duration_seconds`, `ingest_stream_lag_entries`, `ingest_stream_pending_entries`, `ingest_partitions_until_seconds`.
- **Alerts, all tickets** (`deploy/platform/alerts/ingest.yaml`): `IngestBehind` (over 1000 entries unread or unacknowledged for 15 minutes), `IngestDroppingAnswers` (any entry acknowledged without a row in 30 minutes), `IngestDown` (no scrape for 30 minutes); none during a teardown.
- **Network:** a preview's `allow-same-namespace` policy already admits ingest to its Redis and Postgres; the app namespace has no NetworkPolicy yet ([#72](https://github.com/levtovhaim/rarebit/issues/72)). The policies that come for Redis and Postgres there must admit `app.kubernetes.io/name: ingest`.
- **The privacy notice** says what the rows hold, that they are deleted within 13 months, and that old backups may keep a copy longer.

## Alternatives considered

| Option | Why not |
|---|---|
| Counts per category, letter and key, updated as answers come | A redelivered entry can't be told from a new one without keeping each answer anyway; the role would need `UPDATE`; a count can't be windowed, recomputed with a new key, or split another way when the rarity rule is decided. |
| Keep the answer as typed, or the room and player | More than the rarity job needs, and it would tie an answer to a game or a person. |
| A keyed hash of `answer_id` | It would need a secret that outlives every environment; the row holds nothing a game's players didn't already see. |
| A message broker (Kafka, a managed queue) | The stream exists, and the volume is a few answers a second at most; a broker is another always-on cost. |

## Consequences

- **Good:**
  - the rarity rule stays open: the rows serve a room-relative or a global rule, over any window;
  - a row names no player or game.
- **Bad / risks:**
  - **The hash is pseudonymous, not anonymous:** `answer_id` is built from the room code, the round and the player's id, so whoever holds those for a game (its players, the game's Redis while the room lives) can compute a row's hash and find it.
  - An answer the room voted for keeps its key when it's Hebrew letters, so a Hebrew word or name typed as an answer can be kept 12 months, though linked to no player or room.
  - Old backup generations keep rows past the 12 months until they are deleted by hand (ADR 0073); the notice says so.
  - **Ingest logs into Redis with the game's password,** Redis's only login: a compromised ingest pod could change or end the games in play, not only read the stream. Accepted until ingest has a Redis user of its own, limited to the stream ([#458](https://github.com/levtovhaim/rarebit/issues/458)); its Postgres role already can only insert (ADR 0177).
- **Follow-ups:**
  - the `rarity` job that reads these rows: [#450](https://github.com/levtovhaim/rarebit/issues/450);
  - a dashboard panel on ingest's lag and results, each alert fired once on purpose in a live environment, `env.sh down` letting ingest catch up before the last backup, and ingest in the local stack (`compose/`): [#454](https://github.com/levtovhaim/rarebit/issues/454);
  - the app namespace's NetworkPolicies admitting ingest to Redis and Postgres: [#72](https://github.com/levtovhaim/rarebit/issues/72);
  - a Redis user for ingest that can only read the answer stream: [#458](https://github.com/levtovhaim/rarebit/issues/458).

## How we'll know it was right

- `ingest_entries_total{result="stored"}` follows the game's `game_answers_total`, and the lag stays near 0 while prod runs.
- Revisit if the rarity job needs a shape these rows can't give.
