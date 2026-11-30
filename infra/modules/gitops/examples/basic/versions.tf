terraform {
  # ~> 1.17: the Terraform pinned in .mise.toml (1.17.2) and later 1.x releases.
  required_version = "~> 1.17"

  # helm and random come with the module, at its pins (infra/modules/gitops/versions.tf).
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "6.73.0"
    }
  }
}
