# What prod's cluster gets from Terraform before Argo CD takes over (ADR 0070): Argo CD, its cluster
# Secret, the root Application, and the passwords External Secrets reads. Everything else comes from git.

include "root" {
  path   = find_in_parent_folders("root.hcl")
  expose = true
}

locals {
  # Its plan reads the cluster's description and the eks unit's outputs, both private (ADR 0042), and
  # only works while the cluster exists: listed, so pull request plans skip it and can't read its state.
  listed_private = regex("^listed$", contains(
    read_terragrunt_config(find_in_parent_folders("_global/shared.hcl")).locals.private_state_units,
    path_relative_to_include("root")
  ) ? "listed" : "${path_relative_to_include("root")} is not in private_state_units")

  # The Argo CD chart every environment installs, kind's included
  argocd_chart = yamldecode(file("${get_repo_root()}/deploy/argocd/chart.yaml"))
}

terraform {
  source = "${get_repo_root()}/infra/modules//gitops"
}

dependency "eks" {
  config_path = "../eks"

  mock_outputs                            = { cluster_name = "rarebit-prod" }
  mock_outputs_allowed_terraform_commands = ["init", "validate"]
  skip_outputs                            = contains(["init", "validate"], get_terraform_command())
}

inputs = {
  cluster_name = dependency.eks.outputs.cluster_name
  env          = "prod"
  # main, always, but to try a branch before it merges (docs/runbooks/eks.md); Argo CD reads it from GitHub,
  # so push it first.
  revision = get_env("RAREBIT_PROD_REVISION", "main")

  # Our images: public packages on GitHub's container registry, pulled without a login (ADR 0185)
  image_registry = "ghcr.io/levtovhaim"

  argocd_chart = {
    repository = local.argocd_chart.repository
    name       = local.argocd_chart.name
    version    = local.argocd_chart.version
  }
  argocd_values  = file("${get_repo_root()}/deploy/argocd/values.yaml")
  root_manifests = file("${get_repo_root()}/deploy/argocd/root.yaml")

  # Postgres's backups (ADR 0073): the newest finished generation, unless RAREBIT_PG_RESTORE_FROM names
  # one, or none (docs/runbooks/eks.md)
  backup_bucket = include.root.locals.backup_bucket
  backup_prefix = "prod"
  restore_from  = get_env("RAREBIT_PG_RESTORE_FROM", "")

  # Read by deploy/platform/external-secrets-config (ADR 0071)
  parameter_path    = "/rarebit/prod"
  generated_secrets = ["redis-password", "grafana-admin-password"]

  # The domain players open on this prod (ADRs 0125, 0186): on the cluster for the Ingresses, once its certificate
  # is issued. Empty: the game is on the load balancer's own address.
  domain = read_terragrunt_config(find_in_parent_folders("_global/shared.hcl")).locals.prod_domain
}
