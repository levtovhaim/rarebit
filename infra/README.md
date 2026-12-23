# infra

The AWS infrastructure as code: plain Terraform modules, and a thin Terragrunt layer that applies them to the account (ADRs 0032–0042).

```
infra/
├── modules/                 plain Terraform, one directory per module
│   ├── cost-alerts/         the cost budgets and the anomaly monitor
│   │   ├── examples/basic/  the module with plain terraform (plan only)
│   │   └── tests/           terraform test, AWS mocked
│   ├── state-bootstrap/     the S3 bucket for Terraform state
│   │   ├── examples/basic/  the module with plain terraform (plan only)
│   │   └── tests/           terraform test, AWS mocked
│   ├── audit-trail/         the account's CloudTrail trail: management events, and reads and writes of state (ADR 0158)
│   │   ├── examples/basic/  the module with plain terraform (plan only)
│   │   └── tests/           terraform test, AWS mocked
│   ├── dns/                 the domain players open: its hosted zone and certificate (ADR 0125)
│   │   ├── examples/basic/  the module with plain terraform (plan only)
│   │   └── tests/           terraform test, AWS mocked
│   ├── ecr-repositories/    the private image registries (main and PR repositories per service)
│   │   ├── examples/basic/  the module with plain terraform (plan only)
│   │   └── tests/           terraform test, AWS mocked
│   └── github-oidc/         how CI reaches AWS: the OIDC provider and one role per kind of job
│       ├── examples/basic/  the module with plain terraform (plan only)
│       └── tests/           terraform test, AWS mocked
└── live/                    the only place with real account config
    ├── root.hcl             provider, backend, version constraints: shared by every unit
    └── _global/             the account's foundation, shared by every environment
        ├── env.hcl
        ├── shared.hcl       names more than one unit needs: repositories, CI roles, private state units (ADR 0039)
        ├── bootstrap/       unit: the state bucket
        ├── audit/           unit: the audit trail and its log bucket ([runbook](../docs/runbooks/audit-trail.md))
        ├── cost-alerts/     unit: the budgets and the anomaly monitor, planned locally only ([runbook](../docs/runbooks/cost-alerts.md))
        ├── dns/             unit: the domain's zone and certificate, until the domain has moved ([runbook](../docs/runbooks/aws-on-demand.md))
        ├── ecr/             unit: the image registries ([runbook](../docs/runbooks/ecr.md))
        └── github-oidc/     unit: the CI roles ([runbook](../docs/runbooks/github-oidc.md))
```

A **unit** is a directory under `live/` with a `terragrunt.hcl`. Each unit is its own state file, keyed by its path, so one unit's change can't touch another's resources. Moving a unit means moving its state first ([runbook](../docs/runbooks/terraform-state.md) → Move or rename a unit); a pull request's plan fails while a moved unit's state hasn't followed (ADR 0173).

## Setup (once per machine)

Run these in WSL, inside the repo, where mise is active.

1. `mise install` in the repo root (Terraform, Terragrunt, tflint, terraform-docs, Trivy, the AWS CLI).
2. Credentials: `aws login --profile rarebit`, then `aws sts get-caller-identity --profile rarebit`. Check that `Arn` is your user in the project account. Terraform and Terragrunt read these `aws login` credentials as they are: no access key and no `credential_process` (checked on 2026-11-26 by the bucket's first apply, which closes ADR 0002's open question).
3. The account ID: create `.mise.local.toml` in the repo root (git ignores it, and the repo is public; ADR 0035) with:

   ```toml
   [env]
   RAREBIT_AWS_ACCOUNT_ID = "<12-digit account ID>"
   ```

   Take it from `aws sts get-caller-identity --profile rarebit --query Account --output text`, after the check in step 2. Every unit's provider and backend refuse to run in any other account, and nothing runs while the variable is unset, empty or not 12 digits.

   For `_global/cost-alerts`, add `RAREBIT_ALERT_EMAIL = "<address>"` to the same `[env]`: where the budget and anomaly alerts go (ADR 0042). Only that unit needs it.

   For moving the domain to a server outside AWS, add `RAREBIT_SERVER_IP = "<its public IPv4>"` until its zone is destroyed (ADR 0186, [runbook](../docs/runbooks/aws-on-demand.md)). `_global/dns`, `_global/standby-page` and `platform/aws-empty.sh domain` read it.

   For `prod/eks`, add `RAREBIT_ADMIN_CIDR = "<your public IPv4>/32"` (`curl -s https://checkip.amazonaws.com`): the only address the cluster's API answers (ADR 0047). When your address changes, update it and apply the unit again.

Terragrunt keeps its working copies in `~/.cache/terragrunt` (`TG_DOWNLOAD_DIR` in `.mise.toml`), not in the checkout. On a Windows drive mounted into WSL, Terragrunt can't replace its own generated files (ADR 0033), so run Terragrunt only where mise is active. With `TG_PROVIDER_CACHE=1` (also in `.mise.toml`), Terragrunt keeps one copy of each provider for all units instead of one per working copy.

## Working with a unit

```bash
cd infra/live/_global/bootstrap
terragrunt render --format json   # the effective config: generated provider, backend, inputs
terragrunt plan                   # what would change; it reads state and takes the lock for a moment
```

`render --format json`, `plan -json` and `show -json` print every input in the clear, sensitive ones included: for `_global/cost-alerts` that's the alert address. Don't paste their output anywhere (ADR 0042).

These change real infrastructure or its state: `apply`, `destroy`, `import`, `refresh`, `taint`/`untaint`, `force-unlock`, `init -migrate-state`, and the `state` commands that write (`push`, `mv`, `rm`). A human runs them or approves the exact command (CLAUDE.md → Rules, rule 2), and says what the change costs per hour first. In agent sessions the permission prompt also asks for the read-only `state list`, `show` and `pull`.

Terragrunt's destroy command skips units under `_global`, the account's foundation (the `exclude` block in `root.hcl`, ADR 0037). A `run --all destroy` leaves them out of its queue. A `destroy` in the unit prints `Early exit … due to exclude block with no_run = true` and exits 0, and nothing was destroyed. That guard knows only the command: `apply -destroy`, or a resource removed from the code, still deletes, and the modules' `prevent_destroy` is what refuses those.

**To destroy one on purpose,** a person runs `bash platform/aws-empty.sh` ([runbook](../docs/runbooks/aws-on-demand.md)). It sets `RAREBIT_DESTROY_UNIT` to the one unit it destroys, which lifts both guards for that command only. Five units can be named (`destroyable` in `root.hcl`), and never the state bucket's (ADR 0186).

**The account may be empty.** Between sessions on EKS only `bootstrap`, `github-oidc`, `cost-alerts`, `alerting` and `teardown-trigger` stay applied, and CI plans pull requests only while the repository variable `AWS_ENABLED` is `true`.

The state bucket's unit is special the first time: its state starts in a local file and then moves into the bucket it created (ADR 0034; [runbook](../docs/runbooks/terraform-state.md) → Bootstrap from nothing).

## Checks

- `make infra` runs with no AWS credentials at all, so nothing can reach AWS:
  - for every module, `init -lockfile=readonly`, `validate`, `terraform test` against a mocked AWS provider, and its example's `validate`;
  - for every unit, the generated provider and backend are validated with a placeholder account ID and no backend, and the unit must refuse an empty account ID and wait 10 minutes for the state lock on apply, destroy and import;
  - for the five units that can be destroyed on purpose, the guards refuse unless that unit is named (`test-deliberate-destroy.sh`, ADR 0186).

  It needs network access the first time, to download the provider.
- `make check` (the pre-commit hooks): `terraform fmt`, `terragrunt hcl format`, tflint (the `terraform` rules, all of them, and the AWS ruleset), `trivy config` with the checks built into the pinned Trivy (every severity fails; an accepted finding gets a `#trivy:ignore:<ID>` comment with its reason) and terraform-docs (each module README's inputs and outputs table is up to date). The tflint AWS ruleset is a mise tool, installed by `mise install` from `mise.lock` (ADR 0180).

## Adding a module or a unit

- A module: `versions.tf` with the exact provider version, `variables.tf` and `outputs.tf` with descriptions, `README.md` with the terraform-docs markers, `examples/basic` (with `default_tags`), and tests in `tests/` with `mock_provider`. Then regenerate its table: `terraform-docs --config infra/.terraform-docs.yml infra/modules/<name>`. The provider's lock file goes in the module, its example and every unit that uses it, with hashes for all four platforms (`.claude/skills/dependency-versioning`).
- A unit: a `terragrunt.hcl` that `include`s `root.hcl`, names its module with `terraform { source = ... }` and passes `inputs`. The backend and provider come from `root.hcl`: don't write them in the unit.
- Names that more than one `_global` unit needs go in `_global/shared.hcl`, read with `read_terragrunt_config` (ADR 0039). A change there needs a plan and an apply of every unit that reads it.
- A unit whose state will hold personal data or a secret value is private (ADR 0042). In this order:
  1. take the value from the environment (`.mise.local.toml`), never from git, into a `sensitive` variable;
  2. list the unit in `private_state_units` in `_global/shared.hcl`, and plan and apply `_global/github-oidc`, which denies its state to pull request plans;
  3. give the unit the same check as `_global/cost-alerts`: it refuses to run unless it's listed;
  4. only then apply the unit. Plan it locally: pull request plans can't read its state.
- Removing a `generate` block doesn't remove the file it wrote: Terragrunt leaves it in the unit's working copy under `~/.cache/terragrunt`, and Terraform keeps reading it. Delete it there too (`find ~/.cache/terragrunt -name '<file>' -delete`). Seen on 2026-11-27 with the cost-alerts import blocks: harmless only because Terraform ignores an import block whose resource is already in state.
