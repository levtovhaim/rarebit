# The GitHub App that lets prod start its own nightly teardown (ADR 0118): its App ID and private key, as
# SecureString parameters. In _global, so no environment's teardown reaches them (ADR 0037): each new prod
# cluster reads them through External Secrets into the CronJob that starts teardown.yml.
#
# The key is a credential. Both values come only from the shell of the person applying, as TF_VAR_app_id
# and TF_VAR_private_key (docs/runbooks/eks.md → The nightly teardown), never from git, and the module
# writes them write-only: they're in neither the plan nor the state. Every plan of this unit needs both in
# the shell, but a value is sent to SSM only when its version changes. This unit is listed in
# private_state_units: the pull request plan workflow skips it.

include "root" {
  path   = find_in_parent_folders("root.hcl")
  expose = true
}

terraform {
  source = "${get_repo_root()}/infra/modules//teardown-trigger"
}

locals {
  shared = read_terragrunt_config(find_in_parent_folders("shared.hcl")).locals

  # The pull request plan role can't refresh these parameters (it's denied their values) and has no key:
  # this unit runs only while it's listed, so the plan workflow skips it (ADR 0042).
  listed_private = regex("^listed$", contains(
    local.shared.private_state_units,
    path_relative_to_include("root")
  ) ? "listed" : "${path_relative_to_include("root")} is not in private_state_units")
}

inputs = {
  parameter_names = local.listed_private == "listed" ? local.shared.teardown_trigger_parameters : null

  # Raise one by one, with its new value in the shell, to replace that value (runbook: rotate the key).
  app_id_version      = 1
  private_key_version = 1
}
