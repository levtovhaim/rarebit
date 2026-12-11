# Plain Terraform, no Terragrunt: `terraform init && terraform plan` in this directory, with AWS
# credentials and a hosted zone of your own. It shows the module on its own; the real page comes from
# infra/live/_global/standby-page. Plan, don't apply: the record would answer for the zone's domain.

provider "aws" {
  region = "eu-central-1"

  # Every AWS resource is tagged through default_tags (CLAUDE.md → Rules, rule 6), examples too.
  default_tags {
    tags = {
      Project   = "rarebit"
      Env       = "example"
      ManagedBy = "terraform"
      Source    = "infra/modules/standby-page/examples/basic"
    }
  }
}

data "aws_caller_identity" "current" {}

module "standby_page" {
  source = "../.."

  # A name reserved for documentation (RFC 2606), and its zone: plan only.
  domain               = "example.com"
  zone_id              = var.zone_id
  bucket_name          = "example-standby-${data.aws_caller_identity.current.account_id}-eu-central-1"
  hsts_max_age_seconds = 86400
  files = {
    "index.html" = {
      content      = "<!doctype html><html lang=\"en\"><meta charset=\"utf-8\"><title>Back soon</title><link rel=\"stylesheet\" href=\"/style.css\"><p>Back soon.</p></html>"
      content_type = "text/html; charset=utf-8"
    }
    "style.css" = {
      content      = "body { font-family: system-ui, sans-serif; }"
      content_type = "text/css; charset=utf-8"
    }
  }
}
