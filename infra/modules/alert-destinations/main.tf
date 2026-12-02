# Where Alertmanager's notifications go (ADR 0110): the Slack webhook's URL and the heartbeat check's,
# as SecureString parameters in SSM Parameter Store. They belong to no environment, so prod's teardown
# never takes them (its role removes only what's tagged Env=prod, ADR 0075): each new prod cluster reads
# them again through External Secrets.
#
# Write-only: the values go from the applying person's shell to SSM and nowhere else, neither the plan nor
# the state. Encrypted with AWS's own key for SSM (alias/aws/ssm), whose key policy lets any role allowed to
# read a parameter decrypt it through SSM, so no KMS key or permission of our own. The standard tier: free.
#
# The AWS provider (6.73.0) rewrites the whole parameter on any change but its tags, and has no value to
# send unless the version changes: a new description, say, needs a version raise and the value with it,
# or the apply fails (SSM refuses an empty value). It never blanks the parameter.

resource "aws_ssm_parameter" "slack_webhook_url" {
  name             = var.parameter_names.slack_webhook_url
  description      = "Slack incoming webhook for Alertmanager's notifications (ADR 0110)"
  type             = "SecureString"
  tier             = "Standard"
  value_wo         = var.slack_webhook_url
  value_wo_version = var.slack_webhook_url_version

  # Alerting's only way out to a person: a plan that would delete it fails. Getting the URL back means
  # asking Slack for a new webhook.
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_ssm_parameter" "heartbeat_url" {
  name             = var.parameter_names.heartbeat_url
  description      = "Heartbeat check pinged by Alertmanager's Watchdog (ADR 0110)"
  type             = "SecureString"
  tier             = "Standard"
  value_wo         = var.heartbeat_url
  value_wo_version = var.heartbeat_url_version

  lifecycle {
    prevent_destroy = true
  }
}
