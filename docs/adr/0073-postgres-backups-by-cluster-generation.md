# 0073. Postgres backs up to S3 continuously, each cluster to its own generation's folder, and a new cluster restores from the last one

- **Status:** accepted
- **Date:** 2026-11-30
- **Deciders:** platform owner

## Context

- **Prod is destroyed every night and created again the next session.** Postgres's volume goes with the cluster, so its data did too: the word lists come back from git (the migrate Job), but anything the game writes didn't.
- **CloudNativePG 1.30 backs up to S3 two ways:**
  - **in-tree Barman Cloud** (`spec.backup.barmanObjectStore`), which needs a Postgres image with the barman-cloud tools: the project's `system` images. Deprecated, and to be removed in 1.32;
  - **the Barman Cloud plugin,** a separate operator that needs cert-manager.
- **A cluster that restores must not write to the archive it restores from:** CloudNativePG refuses a non-empty WAL archive, because two clusters writing one archive corrupt it.
- **The cluster's name is the same on every `up`** (`rarebit-pg`), so the archive's name can't come from it.

## Decision

- **A bucket in `_global`,** `rarebit-backups-<account>-<region>` (`infra/modules/backup-bucket`): versioned, a deleted object's version kept 30 days, nobody may delete the bucket or a version, TLS only, SSE-S3. No teardown reaches it (ADR 0037).
- **Each cluster is a generation,** `pg-<the EKS cluster's creation time>`, so every run of the gitops unit while it lives names the same one. It writes its WAL continuously and its base backups (one at once, then nightly, kept 7 days) to `s3://<bucket>/<env>/<generation>/`, and nothing else.
- **A new cluster restores from the newest older generation that holds a base backup** (a `backup.info` under `base/`), replaying its WAL to the end, then writes to its own folder. No such generation: it starts empty. The gitops unit computes both and writes them on the cluster Secret (`rarebit/values-postgres`); the Postgres add-on is a chart in this repo (`deploy/platform/postgres`) that the platform ApplicationSet renders with those values (ADR 0070). `RAREBIT_PG_RESTORE_FROM` (none, or a generation) overrides the choice.
- **`env.sh down` takes one more base backup once the services are gone** (nothing writes any more), and waits for it: it ends with a WAL switch, so the next cluster restores up to that moment. If it fails, `down` stops, unless it runs unattended (`--yes`, the nightly teardown):
  - when this generation already has a finished base backup, it goes on: that backup and the WAL archive hold all but the last few minutes;
  - when it has none, nothing of it is in S3: Postgres's volume is set to `Retain` and kept, and the run fails at its leak check, naming the volume (the runbook's recovery).
- **In-tree Barman Cloud for now,** with CloudNativePG's `system` image (the same 18.7 build as the minimal image before), and Pod Identity for the role (`inheritFromIAMRole`: the AWS SDK's default chain). The role may list, read and write only `<env>/` in the bucket.

## Alternatives considered

| Option | Why not |
|---|---|
| One fixed archive (`serverName: rarebit-pg`) and `skipEmptyWalArchiveCheck` | Every generation writes over the last one's timeline history; one mistake (two clusters at once) corrupts the only copy |
| The Barman Cloud plugin now | cert-manager and a second operator, for the same backups; due before CloudNativePG 1.32, which removes in-tree Barman |
| `pg_dump` to S3 on `down`, `pg_restore` on `up` | Data only up to the last `down`, nothing since; no point-in-time recovery |
| A `Retain` StorageClass that keeps the EBS volume | The volume is in one zone, billed while the environment is down, and a new cluster can't adopt it without a manual step |
| EBS snapshots through VolumeSnapshots | Needs the snapshot controller and CRDs; restores the volume as of the snapshot, not up to now |

## Consequences

- **Good:**
  - Postgres's data survives every `down` and `up`, up to the last WAL file archived;
  - no two clusters ever write one archive, and every generation stays restorable until its objects are deleted by hand;
  - a mistaken delete in the bucket can be undone for 30 days.
- **Bad / risks:**
  - **old generations stay** (megabytes each); deleting them is by hand, from the oldest;
  - **a generation whose only base backup failed** still has a `backup.info` (status FAILED), and the next cluster would try it: the runbook sets `RAREBIT_PG_RESTORE_FROM` to the one before;
  - **`RAREBIT_PG_RESTORE_FROM=none` starts a generation that hides the older ones:** once it has a base backup, it's the newest, and every later `up` restores it. Use it only to start over on purpose; to skip one bad generation, name the one before;
  - **Renovate holds CloudNativePG on the 1.30 line** (chart 0.29.x) until the plugin migration;
  - **in-tree Barman is deprecated:** the move to the plugin (and cert-manager) is due before CloudNativePG 1.32.
- **Follow-ups:** the Barman Cloud plugin; a lifecycle or script that keeps the last few generations.

## How we'll know it was right

- **The sprint's gate:** a row written before `down` is there after the next `up`, counted with `psql` (recorded in the pull request).
- The second cluster's generation differs from the first, and its first base backup is in its own folder.
