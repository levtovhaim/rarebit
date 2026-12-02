# Plain Terraform, no Terragrunt: `terraform init && terraform plan` in this directory, with AWS
# credentials and both URLs in the shell (TF_VAR_slack_webhook_url, TF_VAR_heartbeat_url). It shows the
# module on its own; the real parameters come from infra/live/_global/alerting. Plan, don't apply: the
# module's prevent_destroy means `terraform destroy` refuses to remove what an apply creates, until the
# module is edited.

provider "aws" {
  region = "eu-central-1"

  # Every AWS resource is tagged through default_tags (CLAUDE.md → Rules, rule 6), examples too.
  default_tags {
    tags = {
      Project   = "rarebit"
      Env       = "example"
      ManagedBy = "terraform"
      Source    = "infra/modules/alert-destinations/examples/basic"
    }
  }
}

module "alert_destinations" {
  source = "../.."

  parameter_names = {
    slack_webhook_url = "/example/alerting/slack-webhook-url"
    heartbeat_url     = "/example/alerting/heartbeat-url"
  }
  slack_webhook_url = var.slack_webhook_url
  heartbeat_url     = var.heartbeat_url
}
