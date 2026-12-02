# Where Alertmanager's notifications go (ADR 0110): the Slack webhook's URL and the heartbeat check's,
# as SecureString parameters. In _global, so no environment's teardown reaches them (ADR 0037): each new
# prod cluster reads them through External Secrets.
#
# The URLs are credentials. They come only from the shell of the person applying, as TF_VAR_slack_webhook_url
# and TF_VAR_heartbeat_url (docs/runbooks/alerts.md → Turn delivery on), never from git or a file, and the
# module writes them write-only: they're in neither the plan nor the state. Every plan of this unit needs
# both in the shell (the provider wants a value in the config), but a value is sent to SSM only when its
# version changes. This unit is listed in private_state_units: the pull request plan workflow skips it.

include "root" {
  path   = find_in_parent_folders("root.hcl")
  expose = true
}

terraform {
  source = "${get_repo_root()}/infra/modules//alert-destinations"
}

locals {
  shared = read_terragrunt_config(find_in_parent_folders("shared.hcl")).locals

  # The pull request plan role can't refresh these parameters (it's denied their values) and has no URLs:
  # this unit runs only while it's listed, so the plan workflow skips it (ADR 0042).
  listed_private = regex("^listed$", contains(
    local.shared.private_state_units,
    path_relative_to_include("root")
  ) ? "listed" : "${path_relative_to_include("root")} is not in private_state_units")
}

inputs = {
  parameter_names = local.listed_private == "listed" ? local.shared.alerting_parameters : null

  # Raise one by one, with its new URL in the shell, to replace that value (runbook: Replace the webhook).
  slack_webhook_url_version = 3
  heartbeat_url_version     = 1
}
