# Prod's EKS cluster (ADR 0047), in the network unit's VPC.

include "root" {
  path   = find_in_parent_folders("root.hcl")
  expose = true
}

locals {
  shared = read_terragrunt_config(find_in_parent_folders("_global/shared.hcl")).locals

  # This unit's state holds the operator's home address and IAM user name: it runs only while it's
  # listed as private, so pull request plans can't read it (ADR 0042).
  listed_private = regex("^listed$", contains(
    local.shared.private_state_units,
    path_relative_to_include("root")
  ) ? "listed" : "${path_relative_to_include("root")} is not in private_state_units")
}

terraform {
  source = "${get_repo_root()}/infra/modules//eks"
}

# The VPC and subnets come from the network unit's state. The mock values let `make infra` validate this
# unit before the network exists; a plan or an apply always reads the real outputs.
dependency "network" {
  config_path = "../network"

  mock_outputs = {
    vpc_id             = "vpc-00000000000000000"
    private_subnet_ids = ["subnet-00000000000000001", "subnet-00000000000000002"]
  }
  mock_outputs_allowed_terraform_commands = ["init", "validate"]
  # make infra runs init and validate with no backend and no credentials: don't read the network's
  # state then, use the mocks. A plan or an apply always reads it.
  skip_outputs = contains(["init", "validate"], get_terraform_command())
}

inputs = {
  name               = "rarebit-prod"
  kubernetes_version = "1.37"
  vpc_id             = dependency.network.outputs.vpc_id
  subnet_ids         = dependency.network.outputs.private_subnet_ids
  # The operator's own address as a /32, from .mise.local.toml (git ignores it): the only address the
  # cluster's API answers. Unset, this unit refuses to run.
  admin_cidrs = local.listed_private == "listed" ? [regex("^[0-9.]+/32$", get_env("RAREBIT_ADMIN_CIDR"))] : []

  # The nightly teardown's CI role (ADR 0075), by name like the ecr unit's (ADR 0039): it must exist
  # before this unit's apply, since EKS refuses an access entry for a role that doesn't.
  teardown_role_arn = "arn:aws:iam::${include.root.locals.account_id}:role${local.shared.ci_role_path}${local.shared.ci_roles.teardown}"

  # Postgres's backups (ADR 0073): the bucket from _global/backups, by name (root.hcl), and prod's folder in it.
  backup_bucket_arn = "arn:aws:s3:::${include.root.locals.backup_bucket}"
  backup_prefix     = "prod"
  # prod's secrets in SSM Parameter Store, which External Secrets reads (ADR 0071)
  parameter_path = "/rarebit/prod"
  # And, by exact name, where Alertmanager's notifications go (the _global/alerting unit's parameters, ADR
  # 0110) and the teardown trigger's App (the _global/teardown-trigger unit's, ADR 0118), named in shared.hcl.
  # Allowed whether or not they exist yet: a missing one reads as missing.
  shared_parameter_arns = [for name in concat(values(local.shared.alerting_parameters), values(local.shared.teardown_trigger_parameters)) :
    "arn:aws:ssm:${include.root.locals.region}:${include.root.locals.account_id}:parameter${name}"
  ]
}
