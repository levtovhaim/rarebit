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
