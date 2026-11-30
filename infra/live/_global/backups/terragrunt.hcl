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
