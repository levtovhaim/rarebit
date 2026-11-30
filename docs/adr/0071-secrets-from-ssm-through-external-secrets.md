# 0071. The cluster's secrets come from SSM Parameter Store through External Secrets; Terraform makes them write-only

- **Status:** accepted
- **Date:** 2026-11-30
- **Deciders:** platform owner

## Context

- **Prod needs two passwords that git can't hold:** Redis's (the game and Redis share it) and Grafana's admin login. `env.sh` made Redis's with `openssl` and a `kubectl create secret`; kind's bootstrap still does.
- **With Argo CD deploying everything (ADR 0070), a Secret made by a script is the one thing in the namespace nobody can reproduce from git** or rotate in one place.
- **CLAUDE.md rule 5:** secrets come from External Secrets (SSM). Nothing secret in git, in Terraform state, or in CI's logs.
- **Terraform 1.11 and later have ephemeral resources and write-only arguments:** a value generated during the run and sent to AWS, never stored in state or shown in a plan.

## Decision

- **The gitops unit makes each password** (`generated_secrets`): an ephemeral `random_password`, written to a SecureString parameter under `/rarebit/<env>/` with `value_wo`. The value is never in Terraform's state or plan. A new cluster gets new passwords: nothing they protect outlives it (Redis keeps no data; Grafana's login is per environment).
- **External Secrets** (chart 2.15.0, in its own namespace) copies them into Kubernetes Secrets:
  - one `ClusterSecretStore`, `ssm`: Parameter Store in this region, usable only from the `rarebit` and `monitoring` namespaces;
  - its role, through Pod Identity, reads only `/rarebit/<env>/*` (`infra/modules/eks`). No KMS permission: the parameters use AWS's own key for SSM, whose key policy lets anyone allowed to read the parameter decrypt it through SSM;
  - `ExternalSecret`s for `redis` (`deploy/platform/rarebit-secrets`) and `grafana-admin` (`deploy/platform/external-secrets-config`), with the same keys kind's bootstrap writes, so the charts read them the same way.
- **The operator reads Grafana's password from SSM** (`aws ssm get-parameter --with-decryption`); `env.sh up` prints the command.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep `kubectl create secret` in the bootstrap | Not in git, not in one place, and Argo CD can't tell it's missing |
| `random_password` + `value` in Terraform | The password would sit in the state file, readable by whoever reads state |
| External Secrets' own Password generator, nothing in SSM | Works, but the password lives only in the cluster: the operator can't read Grafana's without cluster access, and nothing shows the SSM path real secrets will take |
| Secrets Manager | $0.40 per secret per month and per-request charges, for values that Parameter Store's standard tier holds for free |
| Sealed Secrets | Encrypted secrets in git need the controller's key to survive the cluster, which is destroyed every day |

## Consequences

- **Good:** nothing secret in git, in state or in a plan; one path for secrets (SSM → External Secrets) that a real secret, a third-party API key say, takes too.
- **Bad / risks:**
  - **a Secret appears a few seconds after External Secrets is up:** Redis and the game wait for it (their pods can't start without it), then start;
  - **the ExternalSecrets' first syncs fail until External Secrets' CRDs exist,** and Argo CD retries them (the same as Postgres waits for CloudNativePG);
  - **the parameters are deleted with the gitops unit**, so a teardown that skips Terraform (the cluster gone first) leaves them: they cost nothing, and the next `up` overwrites them.

## How we'll know it was right

- On `up`, `redis` and `grafana-admin` exist in their namespaces, the game connects to Redis, and Grafana accepts the password from SSM.
- `terraform show` of the gitops unit has no password value.
