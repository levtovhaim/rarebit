# The GitHub App that lets prod start its own nightly teardown (ADR 0118): its App ID and private key, as
# SecureString parameters in SSM Parameter Store. They belong to no environment, so prod's teardown never
# takes them (its role removes only what's tagged Env=prod, ADR 0075): each new prod cluster reads them
# again through External Secrets, into the CronJob that starts teardown.yml.
#
# Write-only, like the alert destinations (ADR 0110): the values go from the applying person's shell to SSM
# and nowhere else, neither the plan nor the state. Encrypted with AWS's own key for SSM (alias/aws/ssm), so
# no KMS key or permission of our own. The standard tier: free (a key is under its 4 KB).

resource "aws_ssm_parameter" "app_id" {
  name             = var.parameter_names.app_id
  description      = "The teardown trigger GitHub App's ID (ADR 0118)"
  type             = "SecureString"
  tier             = "Standard"
  value_wo         = var.app_id
  value_wo_version = var.app_id_version

  # Without it the nightly trigger can't start the teardown: a plan that would delete it fails.
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_ssm_parameter" "private_key" {
  name             = var.parameter_names.private_key
  description      = "The teardown trigger GitHub App's private key, PEM (ADR 0118)"
  type             = "SecureString"
  tier             = "Standard"
  value_wo         = var.private_key
  value_wo_version = var.private_key_version

  lifecycle {
    prevent_destroy = true
  }
}
