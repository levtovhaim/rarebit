terraform {
  # ~> 1.17: the Terraform pinned in .mise.toml (1.17.2) and later 1.x releases. Ephemeral resources and
  # write-only arguments need 1.11 or later.
  required_version = "~> 1.17"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "6.73.0"
    }
    # 3.3.0, 2026-09-02
    helm = {
      source  = "hashicorp/helm"
      version = "3.3.0"
    }
    # 3.9.1, 2026-09-11: ephemeral random_password, never in state
    random = {
      source  = "hashicorp/random"
      version = "3.9.1"
    }
  }
}
