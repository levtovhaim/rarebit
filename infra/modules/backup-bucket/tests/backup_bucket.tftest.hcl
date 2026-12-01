# `terraform test` in the module directory (make infra). The AWS provider is mocked: nothing reaches
# AWS and no credentials are needed.

mock_provider "aws" {
  override_during = plan

  mock_resource "aws_s3_bucket" {
    defaults = {
      arn = "arn:aws:s3:::test-backups-000000000000-eu-central-1"
      id  = "test-backups-000000000000-eu-central-1"
    }
  }
}

variables {
  bucket_name = "test-backups-000000000000-eu-central-1"
}

run "bucket_is_locked_down" {
  command = plan

  assert {
    condition     = aws_s3_bucket_versioning.backups.versioning_configuration[0].status == "Enabled"
    error_message = "Versioning must be on: a mistaken delete is undone by restoring the version before it."
  }

  assert {
    condition = alltrue([
      aws_s3_bucket_public_access_block.backups.block_public_acls,
      aws_s3_bucket_public_access_block.backups.block_public_policy,
      aws_s3_bucket_public_access_block.backups.ignore_public_acls,
      aws_s3_bucket_public_access_block.backups.restrict_public_buckets,
    ])
    error_message = "All four public access block settings must be on."
  }

  assert {
    condition     = one(aws_s3_bucket_ownership_controls.backups.rule).object_ownership == "BucketOwnerEnforced"
    error_message = "ACLs must be off (BucketOwnerEnforced)."
  }

  assert {
    condition     = one(one(aws_s3_bucket_server_side_encryption_configuration.backups.rule).apply_server_side_encryption_by_default).sse_algorithm == "AES256"
    error_message = "Backups are encrypted at rest (SSE-S3)."
  }

  assert {
    condition     = contains(jsondecode(aws_s3_bucket_policy.backups.policy).Statement[*].Sid, "DenyDeletingTheBucketOrItsHistory")
    error_message = "The bucket policy denies deleting the bucket or an old version."
  }

  assert {
    condition     = contains(jsondecode(aws_s3_bucket_policy.backups.policy).Statement[*].Sid, "DenyInsecureTransport")
    error_message = "The bucket policy refuses plain HTTP."
  }

  # A current object must never expire by lifecycle: a generation's last backup has to outlive any time
  # the environment is down. The only expiration is of delete markers (S3 allows no days or date next to
  # expired_object_delete_marker).
  assert {
    condition = alltrue([
      for r in aws_s3_bucket_lifecycle_configuration.backups.rule :
      alltrue([for e in r.expiration : e.expired_object_delete_marker == true])
    ])
    error_message = "No lifecycle rule expires current objects."
  }

  assert {
    condition     = one(one(aws_s3_bucket_lifecycle_configuration.backups.rule).noncurrent_version_expiration).noncurrent_days == 30
    error_message = "A deleted object's previous version stays for 30 days by default."
  }

  assert {
    condition     = output.bucket_name == "test-backups-000000000000-eu-central-1"
    error_message = "The bucket's name comes through."
  }
}

run "refuses_an_undo_window_under_a_week" {
  command = plan

  variables {
    noncurrent_version_days = 1
  }

  expect_failures = [var.noncurrent_version_days]
}

run "refuses_a_bad_bucket_name" {
  command = plan

  variables {
    bucket_name = "Backups_Bucket"
  }

  expect_failures = [var.bucket_name]
}
