# Shared by every unit under infra/live: each unit's terragrunt.hcl `include`s this file. It generates
# the provider and the backend, so a unit only says which module it runs and with which inputs
# (ADR 0033).

terraform_version_constraint  = "~> 1.17"
terragrunt_version_constraint = "~> 1.2"

locals {
  # The one AWS account every unit may run in. It isn't committed (the repo is public): set it in
  # .mise.local.toml, which git ignores (infra/README.md; ADR 0035). get_env without a default fails
  # when the variable is unset, and regex fails unless it's exactly 12 digits. An empty value must
  # fail too: allowed_account_ids = [""] turns the provider's account check off.
  account_id = regex("^[0-9]{12}$", get_env("RAREBIT_AWS_ACCOUNT_ID"))
  region     = "eu-central-1"

  # The environment comes from the env.hcl of the directory the unit sits in (_global, later dev, prod).
  env = read_terragrunt_config(find_in_parent_folders("env.hcl")).locals.env

  # Bucket names are global across AWS: the account ID and region make this one ours (ADR 0032).
  state_bucket = "rarebit-tfstate-${local.account_id}-${local.region}"
  # Postgres's backups (_global/backups, ADR 0073). Named here so the units that write to it (prod's
  # cluster and its bootstrap) build the name the same way, without reading that unit's state.
  backup_bucket = "rarebit-backups-${local.account_id}-${local.region}"
  # The standby page's files (_global/standby-page, ADR 0161). Named here so the CI roles' unit can let pull
  # request plans read them (they're public once served) without reading that unit's state.
  standby_bucket = "rarebit-standby-${local.account_id}-${local.region}"

  # Who owns the infrastructure, in the service catalog's owner format (catalog/README.md).
  owner = "user:haimlevtov"

  # A deliberate destroy of one _global unit (ADR 0186): RAREBIT_DESTROY_UNIT names it, and platform/aws-empty.sh sets
  # that for one command at a time. It lifts two guards for that unit alone: the exclude below, and the module's
  # prevent_destroy, through the override file such a unit generates (deliberate_destroy in its terragrunt.hcl). Only
  # these units: the state bucket, CI's access and the alerts cost nothing and stay.
  destroyable = ["_global/standby-page", "_global/ecr", "_global/backups", "_global/audit", "_global/dns"]
  destroying  = contains(local.destroyable, path_relative_to_include()) && get_env("RAREBIT_DESTROY_UNIT", "") == path_relative_to_include()
}

# The destroy command never runs in the account's foundation (_global: the state bucket, the
# registries, CI access, the budgets): a `run --all destroy` meant for an environment leaves _global
# out of its queue, and `destroy` in the unit itself stops early with exit 0 (no_run). This catches
# the destroy command only: `apply -destroy`, or a resource removed from the code, still deletes.
# The modules' prevent_destroy stops those, and review and rule 2 come before any apply (ADR 0037).
# The one way past it is a deliberate destroy, which names the unit (ADR 0186).
exclude {
  if      = local.env == "global" && !local.destroying
  actions = ["destroy"]
  no_run  = true
}

# A command that takes the state lock waits up to 10 minutes for it instead of failing at once (#62): two
# runs of a unit that meet, say two applies by hand, go one after the other. Terragrunt's list of the
# commands that lock (apply, destroy, import, plan, refresh, taint, untaint and the like). Pull request plans
# run with -lock=false, which makes this a no-op for them (ADR 0038). platform/env.sh up and down check every
# prod unit's lock before they change anything and stop at once with the command that releases it, since a
# run that was cut off leaves its lock behind (postmortem 2026-12-10); the wait covers only a run that starts
# after that check. A left-behind lock still needs force-unlock (docs/runbooks/terraform-state.md).
terraform {
  extra_arguments "lock_timeout" {
    commands  = get_terraform_commands_that_need_locking()
    arguments = ["-lock-timeout=10m"]
  }
}

# The AWS provider for every unit. allowed_account_ids makes plan and apply stop before they touch
# any other account, whatever credentials are active (ADR 0002). default_tags puts the same tags on
# every resource the provider creates (CLAUDE.md → Rules, rule 6).
generate "provider" {
  path      = "provider.generated.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<-EOF
    provider "aws" {
      region              = "${local.region}"
      allowed_account_ids = ["${local.account_id}"]

      default_tags {
        tags = {
          Project   = "rarebit"
          Env       = "${local.env}"
          ManagedBy = "terraform"
          Owner     = "${local.owner}"
          Source    = "infra/live/${path_relative_to_include()}"
        }
      }
    }
  EOF
}

# Every unit's state: one file per unit in the state bucket, named by the unit's path, locked by a
# lockfile next to it (ADR 0032). Terragrunt never creates or changes the bucket: the module owns it
# (ADR 0034).
remote_state {
  backend = "s3"

  generate = {
    path      = "backend.generated.tf"
    if_exists = "overwrite_terragrunt"
  }

  config = {
    bucket                = local.state_bucket
    key                   = "${path_relative_to_include()}/terraform.tfstate"
    region                = local.region
    encrypt               = true
    use_lockfile          = true
    allowed_account_ids   = [local.account_id]
    disable_bucket_update = true
  }
}
