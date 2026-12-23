# The account's audit trail (ADR 0158): every management event, and every read and write of the
# Terraform state bucket's objects, in a log bucket kept a year. In _global, so no environment's
# teardown reaches it (ADR 0037).

include "root" {
  path   = find_in_parent_folders("root.hcl")
  expose = true
}

terraform {
  source = "${get_repo_root()}/infra/modules//audit-trail"
}

inputs = {
  trail_name        = "rarebit-audit"
  bucket_name       = "rarebit-audit-${include.root.locals.account_id}-${include.root.locals.region}"
  state_bucket_name = include.root.locals.state_bucket
}

# Only while a deliberate destroy names this unit (root.hcl's destroying, ADR 0186). force_destroy deletes a
# bucket with every version in it; Terraform reads it from the state, so it's applied before the destroy.
generate "deliberate_destroy" {
  path        = "destroy_override.tf"
  if_exists   = "overwrite_terragrunt"
  disable     = !include.root.locals.destroying
  if_disabled = "remove_terragrunt"
  contents    = <<-EOF
    resource "aws_s3_bucket" "logs" {
      force_destroy = true
      lifecycle {
        prevent_destroy = false
      }
    }
    resource "aws_s3_bucket_versioning" "logs" {
      lifecycle {
        prevent_destroy = false
      }
    }
    resource "aws_s3_bucket_policy" "logs" {
      lifecycle {
        prevent_destroy = false
      }
    }
    resource "aws_cloudtrail" "this" {
      lifecycle {
        prevent_destroy = false
      }
    }
  EOF
}
