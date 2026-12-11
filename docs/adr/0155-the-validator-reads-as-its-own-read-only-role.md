# 0155. The validator reads as its own read-only Postgres role: CloudNativePG makes the role, a Secret from the same chart holds its login, and migrate grants it

- **Status:** accepted; supersedes ADR 0014 in part (which tables the read-only role may read) and ADR 0051 in part (what the `rarebit-platform` project deploys)
- **Date:** 2026-12-11
- **Deciders:** platform owner

## Context

- **`validator serve` runs on player input** (every answer of every round), and until now it connected with the same login as `validator migrate`: `rarebit-pg-app`, the owner of the database `app` and of every table in it. A bug or an injection in that code could change or drop the word lists, and nothing in Postgres would stop it. The local stack was wider still: both connected as the superuser `postgres`.
- **ADR 0014 already said `serve` should hold only `SELECT`**, and ADR 0152 kept that in mind (`serve` records nothing), but nothing made it so. It is one of the hardening items of issue 72.
- **Constraints:**
  - the same on prod, kind, every preview and the local stack, from git, with no secret in git (CLAUDE.md, rule 5);
  - a cluster is new at every `plat env up`, restored from its previous generation's backup (ADR 0073), and a preview's is new for each pull request;
  - CloudNativePG can create a role and set its password, but it can't grant privileges on tables: only their owner, `migrate`'s login, can;
  - a later migration may add a table, and `serve` must be able to read it as soon as the new image runs, without a separate step.

## Decision

- **A role `validator` in each Postgres cluster**, declared in the `Cluster` itself (`spec.managed.roles`, in `deploy/platform/postgres` and `deploy/preview`): a login and nothing else (no superuser, no database or role creation, no replication, no membership). The operator creates it and puts it back as declared whenever it drifts.
- **Its login is the Secret `rarebit-pg-validator`**, rendered by the same chart: `kubernetes.io/basic-auth` (the username and password CloudNativePG reads) plus `uri`, the validator's `DATABASE_URL`. The password is 48 random characters, made by Helm when Argo CD first creates the Secret. Each render makes another one, so the Application ignores the Secret's `/data` (`ignoreDifferences` with `RespectIgnoreDifferences`, ADR 0124, in the add-on file and in the preview base) and the first value stays for the life of the cluster. The label `cnpg.io/reload` makes the operator set the password on the role, on a new or restored cluster too (its status starts empty).
- **`migrate` keeps the owner's login** (`rarebit-pg-app`, written by the operator) **and grants the role**, named by `VALIDATOR_READER_ROLE=validator`. On every run, after the migrations and under the migration lock, in one transaction:
  - `USAGE` on schema `public`;
  - on every table of `public` it owns: `REVOKE ALL`, then `GRANT SELECT`, so a grant made by hand doesn't outlive the next run;
  - its default privileges in `public`: `SELECT` for the role on every table it creates later, so a new migration's table is readable at once;
  - a check through Postgres itself (`has_table_privilege` with `MAINTAIN`, `has_any_column_privilege`, `has_schema_privilege`, and the role's own row): the role reads every one of those tables, changes none, can't create a table in `public`, has no attribute besides LOGIN and is a member of no role. Otherwise `migrate` fails and names what's wrong: a superuser, a member of a role that can write (even without INHERIT, since `SET ROLE` still works), or a write granted to `PUBLIC` can't be made read-only by the role's own grants.
  Tables someone else owns (one made by hand as `postgres`) are left alone. Before granting, `migrate` waits up to 2 minutes for the role: on a new cluster the database accepts connections a little before the operator has made it.
- **The validator connects with `rarebit-pg-validator`** in every environment, and logs the role at start (`database pool`, `db_user`). It reads every table `migrate` owns (`schema_migrations`, `content_loads`, `key_sets`, `categories`, `word_lists`, `words`), not only the three ADR 0014 named: `serve`'s readiness reads the first three since ADRs 0015 and 0152, and reading is harmless where writing is not.
- **The local stack, the image smoke test and the Postgres tests use the same split:** a database `app` owned by `app`, which `migrate` connects as, and a login role `validator` for `serve`. The local stack's init script (`compose/postgres-roles.sh`) makes them, with passwords from `compose/.env`.
- **The `rarebit-platform` project may deploy a `Secret`** besides the `Cluster` and its backup objects, into `rarebit` only: the role's login.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep `serve` on the owner's login and rely on review and parameterized queries | They make an injection unlikely; they don't stop a bug, or code that runs on player input, from writing. The database is the one place that can refuse every write. |
| The password from SSM through External Secrets (ADR 0071) | Prod only: kind and previews have no External Secrets. A parameter per environment adds a Terraform apply, and the password protects nothing that outlives the cluster. |
| The grants in a SQL migration | A migration runs once per database, so a grant made by hand would stay; it can't name a role per environment; and the role must exist before it runs. |
| The grants from CloudNativePG's SQL at `initdb` | Runs only when a cluster is created empty, never on a restore from a backup (every prod `env up`), nor when a later migration adds a table. |
| Membership in `pg_read_all_data` | Reads every table of every schema of every database in the cluster, present and future, not only `migrate`'s tables. |
| A Secret written by `env.sh` or the kind bootstrap | A manual step outside git for each cluster, and previews would need CI to write one. |

## Consequences

- **Good:**
  - `serve` can't insert, change, delete, truncate, create or drop anything: Postgres refuses it (permission denied), whatever the code does;
  - a later migration's table is readable without touching a grant, and a grant made by hand goes at the next rollout;
  - one mechanism on prod, kind, previews and the local stack, with nothing new in Terraform or SSM.
- **Bad / risks:**
  - **The first rollout after this change:** the validator's new `DATABASE_URL` reaches each cluster with the merge, before the image whose `migrate` grants (its promotion). The new validator pods stay unready (`permission denied for table schema_migrations`) until then; the old pods keep serving (`maxUnavailable: 0`). It happens once.
  - The password is rendered by Argo CD and kept by `ignoreDifferences`: a change to that Secret's data never shows as drift. Rotating it is deleting the Secret, then restarting the validator (runbook `validator.md`).
  - Like any rendered Secret, the password passes through Argo CD's repo server and its manifest cache. The cache also means a deleted Secret comes back with the same password unless its Application is hard-refreshed first: the rotation steps in the runbook do that.
  - An AppProject can't limit a kind by name, so the project's three add-ons may each render any Secret in `rarebit` now, not only this one. A merged change to one of them could add a ServiceAccount token or replace another login. Argo CD's sync impersonation per project (#78) is what narrows it; `ExternalSecret` already let the project make Secrets there.
  - The role can still connect to the cluster's other databases and create temporary tables, as any login can by default; neither changes shared data.
- **Follow-ups:**
  - TLS: ADR 0014 asks for `sslmode=verify-full` for both logins, but CloudNativePG's `uri` sets no `sslmode`, so pgx connects with `prefer` (encrypted, server not verified). Not changed here.

## How we'll know it was right

- In each environment: `migrate done` logs `"reader_role":"validator"`, the validator logs `"db_user":"validator"`, and its pods are ready.
- The Postgres tests prove the role reads what `serve` reads and is refused every write and every schema change, a later table included (`TestReaderRole`).
- Revisit if `serve` ever needs to write (it would get a role of its own for that table, never the owner's login), or if a migration needs a schema other than `public`.
