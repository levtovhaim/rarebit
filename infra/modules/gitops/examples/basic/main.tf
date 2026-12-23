# Plain Terraform, no Terragrunt: `terraform init && terraform plan` in this directory, with AWS
# credentials and a running cluster (infra/modules/eks/examples/basic). It shows the module on its own;
# the real bootstrap comes from infra/live/prod/gitops. An apply installs Argo CD into that cluster.

provider "aws" {
  region = "eu-central-1"

  # Every AWS resource is tagged through default_tags (CLAUDE.md → Rules, rule 6), examples too.
  default_tags {
    tags = {
      Project   = "rarebit"
      Env       = "example"
      ManagedBy = "terraform"
      Source    = "infra/modules/gitops/examples/basic"
    }
  }
}

module "gitops" {
  source = "../.."

  cluster_name = var.cluster_name
  env          = "example"
  # Public images, so the cluster needs no login to pull them
  image_registry = "ghcr.io/levtovhaim"
  argocd_chart   = yamldecode(file("${path.module}/../../../../../deploy/argocd/chart.yaml"))

  argocd_values     = file("${path.module}/../../../../../deploy/argocd/values.yaml")
  root_manifests    = file("${path.module}/../../../../../deploy/argocd/root.yaml")
  backup_bucket     = var.backup_bucket
  backup_prefix     = "example"
  parameter_path    = "/rarebit/example"
  generated_secrets = ["example-password"]
}
