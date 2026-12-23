# The bucket Postgres's backups go to (ADR 0073). In _global, so no environment's teardown reaches it
# (ADR 0037): prod's data waits here while prod is down, and its next cluster restores from it.

include "root" {
  path   = find_in_parent_folders("root.hcl")
  expose = true
}

terraform {
  source = "${get_repo_root()}/infra/modules//backup-bucket"
}

inputs = {
  bucket_name = include.root.locals.backup_bucket
}

# Only while a deliberate destroy names this unit (root.hcl's destroying, ADR 0186). force_destroy deletes a
# bucket with every version in it; Terraform reads it from the state, so it's applied before the destroy.
generate "deliberate_destroy" {
  path        = "destroy_override.tf"
  if_exists   = "overwrite_terragrunt"
  disable     = !include.root.locals.destroying
  if_disabled = "remove_terragrunt"
  contents    = <<-EOF
    resource "aws_s3_bucket" "backups" {
      force_destroy = true
      lifecycle {
        prevent_destroy = false
      }
    }
    resource "aws_s3_bucket_versioning" "backups" {
      lifecycle {
        prevent_destroy = false
      }
    }
    resource "aws_s3_bucket_policy" "backups" {
      lifecycle {
        prevent_destroy = false
      }
    }
  EOF
}
