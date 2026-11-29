# 0056. `validator migrate` waits for its database itself, and the Job's retries are for real failures

- **Status:** accepted; supersedes ADR 0051 in part (the migrate Job retrying until Postgres answers)
- **Date:** 2026-11-29
- **Deciders:** platform owner

## Context

- **ADR 0051 counted on the migrate Job to retry until Postgres answers** (its `backoffLimit`), so the services could start in any order.
- **On a cluster built from nothing, that didn't hold** (`make kind-up`, 2026-11-29, with the add-ons of ADRs 0053–0055):
  - Argo CD creates the Job right away, while Postgres waits for CloudNativePG's operator, its CRD and its first pod. With the monitoring stack and Kyverno starting at the same time, that took longer than the Job's 6 tries with their back-off;
  - the Job ended `Failed`, the validator never became ready, and the bring-up stopped after 20 min;
  - Kubernetes never makes a new Job by itself, and Argo CD doesn't either: the Job's name is a hash of its pod template, which hadn't changed.
- **A longer `backoffLimit` would only move the limit.** Every failed pod also costs a container start, and a real failure (a bad word list, a changed migration) would take longer to show up as `Failed`.

## Decision

**`validator migrate` waits for its database before it does anything else:**

- it tries to connect again after 1, 2, 4 and 8 s, then every 10 s, for up to `VALIDATOR_MIGRATE_DB_WAIT` (10 min by default, at most 30 min), and logs a warning for each wait;
- it doesn't wait on errors that waiting can't fix: a malformed `DATABASE_URL`, a refused login (SQLSTATE class 28) or a missing database (3D000);
- a SIGTERM ends the wait at once;
- the migration's own 5-minute limit starts only once it's connected.

**The Job keeps its retries for real failures:** `backoffLimit: 6`, and `activeDeadlineSeconds: 1200`, which covers the 10-minute wait plus one run.

`validator serve` doesn't change: it already starts without its database and stays unready until it answers.

## Alternatives considered

| Option | Why not |
|---|---|
| A larger `backoffLimit` or deadline | It moves the limit without removing it, and a real failure takes longer to end the Job |
| An init container that waits for Postgres's port | The image has no shell or tools (ADR 0017), so it needs another image to pin and scan; and an open port isn't a database that accepts logins |
| Sync waves: Postgres first, the Job after | Postgres is an add-on of the `platform` ApplicationSet and the Job belongs to the `services` one (ADR 0051). Waves order resources inside one Application, and ApplicationSet progressive syncs order Applications inside one ApplicationSet; neither reaches across the two |
| An Argo CD `PreSync` hook for the Job | The Job would rerun on every sync, and a hook that fails blocks the sync, the validator included |

## Consequences

- A from-zero bring-up no longer depends on how fast Postgres starts, within 10 minutes.
- A Job that waits shows `Progressing`, with one pod and warnings in its log, instead of a row of failed pods.
- A database that stays down is reported after 10 minutes, not after the back-off of 6 pods. The runbooks say what each log line means (`docs/runbooks/validator.md`, `docs/runbooks/kind.md`).
