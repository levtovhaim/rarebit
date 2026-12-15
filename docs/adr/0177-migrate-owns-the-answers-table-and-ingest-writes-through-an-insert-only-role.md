# 0177. `migrate` owns the answers' table and its monthly partitions; ingest writes through an insert-only role

- **Status:** accepted
- **Date:** 2026-12-14
- **Deciders:** platform owner

## Context

- **The answers ingest stores** (ADR 0168) are kept 12 months, in one Postgres that holds the word lists too.
- **`validator migrate` owns the database's schema** and is the only login that may change it; every other service gets a role of its own with only what it needs (ADRs 0014, 0155). The validator reads as a role that can only read (ADR 0155).
- **A table kept by month** needs each month's partition made before its first row, and dropped once it's past the window, whether or not a release happens that month; prod is often down for days (ADR 0143).
- **Postgres lets every role call a new function** (`EXECUTE` to `PUBLIC`), and a schema's default privileges can't take that back.

## Decision

- **`migrate` owns the schema** `ingest` (migration `0003_ingest_answers.sql`), as it owns the word lists.
- **Partitioned by month (UTC), kept 12 months:** `ingest.maintain_partitions()` creates the partitions from last month to two months ahead, drops every month older than the 12 before this one, and returns the window rows may fall in. It is `SECURITY DEFINER` (it runs as the schema's owner), takes an advisory lock, builds every name from the clock and the catalog only, and sets the session settings its statements read (search path, time zone, date style, tablespace, table access method). Ingest calls it at start and every hour; `migrate` calls it on every run after the word lists, and only logs a warning when it fails, so partition upkeep never holds up a content release.
- **An insert-only role, granted by `migrate`:** CloudNativePG's second managed role, `ingest`, with its login in the Secret `rarebit-pg-ingest`, made like the validator's (ADR 0155: random once, kept by Argo CD with `ignoreDifferences`, `cnpg.io/reload`). On every run, after the word lists, with `VALIDATOR_INGEST_ROLE=ingest`, `migrate` calls `ingest.grant_writer` under the partitions' advisory lock:
  - it takes back everything the role holds on the tables and sequences of `ingest` and `public` and on the functions of `ingest`, then grants `USAGE` on `ingest`, `INSERT` on `ingest.answers` and `EXECUTE` on `maintain_partitions`;
  - it checks through Postgres that the role can do nothing more, and fails naming what's wrong: no attribute besides LOGIN; no membership; no other privilege on any table, view or sequence `migrate` owns, in any schema, a grant to `PUBLIC` included; no `EXECUTE` on another function `migrate` owns, in any schema (so a later migration that adds one revokes it from `PUBLIC`, or `migrate` fails here); no `CREATE` in the database or any schema.
- **12 connections at most** for the role (3 per pod, 4 pods while a rollout surges). The validator's read-only role isn't granted the schema, so it can't read the answers.

## Alternatives considered

| Option | Why not |
|---|---|
| Ingest owns its tables and migrates them itself | Two migrators on one database, and ingest's login would own tables (it could drop or rewrite them); ADR 0155 keeps the owner's login to `migrate` alone. |
| A partition manager extension (`pg_partman`) or a CronJob | One more component or one more Job and its role; a function in the schema, called by `migrate` and ingest, keeps it in one place and needs no privilege beyond `EXECUTE`. |
| One table, deleting old rows | A `DELETE` of a month is slow and leaves the table to vacuum; dropping a partition is instant. |

## Consequences

- **Good:**
  - the role can only add rows: Postgres refuses it reading, changing or deleting them, and any schema change;
  - one migrator, and its checks run on every `migrate`, so a privilege granted by hand is caught at the next release.
- **Bad / risks:**
  - An entry older than last month (a very long outage) is outside the window, dropped and counted `out_of_window`. A batch doesn't meet the window's upper edge: partitions are made two months ahead.
  - **The first rollout:** ingest's pods stay unready until the validator image with migration 0003 has run `migrate` (its promotion), and until CloudNativePG has made the role; `migrate` waits up to 2 minutes for both roles. In the preview of the pull request that adds them, before it merges, the base (the cluster's branch) doesn't make the role yet, so `migrate` fails there until the merge.
  - Every later migration that adds a function must revoke it from `PUBLIC`, or `migrate` stops at the grant.
  - A writer that calls `maintain_partitions` and leaves its transaction open holds the advisory lock, and the table's lock when the call made or dropped a partition, until the connection ends: `migrate`'s grant waits behind it. Only a compromised ingest would do it.

## How we'll know it was right

- The validator's Postgres tests (`TestIngestWriterRole`) keep proving the role can insert and call the upkeep, and nothing more, and that each extra privilege stops the grant.
- `ingest_partitions_until_seconds` stays over a month ahead while prod runs.
- Revisit if the volume outgrows one Postgres instance.
