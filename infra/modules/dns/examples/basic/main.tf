# Plain Terraform, no Terragrunt: `terraform init && terraform plan` in this directory, with AWS
# credentials. It shows the module on its own; the real zone comes from infra/live/_global/dns.
# Plan, don't apply: a hosted zone bills monthly, and the module's prevent_destroy means `terraform
# destroy` refuses to remove the zone an apply creates, until the module is edited.

provider "aws" {
  region = "eu-central-1"

  # Every AWS resource is tagged through default_tags (CLAUDE.md → Rules, rule 6), examples too.
  default_tags {
    tags = {
      Project   = "rarebit"
      Env       = "example"
      ManagedBy = "terraform"
      Source    = "infra/modules/dns/examples/basic"
    }
  }
}

module "dns" {
  source = "../.."

  # A name reserved for documentation (RFC 2606): plan only.
  domain = "example.com"
}
