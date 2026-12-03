# Plain Terraform, no Terragrunt: `terraform init && terraform plan` in this directory, with AWS
# credentials and both values in the shell (TF_VAR_app_id, TF_VAR_private_key). It shows the module on its
# own; the real parameters come from infra/live/_global/teardown-trigger. Plan, don't apply: the module's
# prevent_destroy means `terraform destroy` refuses to remove what an apply creates, until the module is
# edited.

provider "aws" {
  region = "eu-central-1"

  # Every AWS resource is tagged through default_tags (CLAUDE.md → Rules, rule 6), examples too.
  default_tags {
    tags = {
      Project   = "rarebit"
      Env       = "example"
      ManagedBy = "terraform"
      Source    = "infra/modules/teardown-trigger/examples/basic"
    }
  }
}

module "teardown_trigger" {
  source = "../.."

  parameter_names = {
    app_id      = "/example/teardown-trigger/app-id"
    private_key = "/example/teardown-trigger/private-key"
  }
  app_id      = var.app_id
  private_key = var.private_key
}
