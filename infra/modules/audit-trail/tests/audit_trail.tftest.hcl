# `terraform test` in the module directory (make infra). The AWS provider is mocked: nothing reaches
# AWS and no credentials are needed.

mock_provider "aws" {
  override_during = plan

  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "000000000000"
    }
  }

  mock_data "aws_region" {
    defaults = {
      region = "eu-central-1"
    }
  }

  mock_resource "aws_s3_bucket" {
    defaults = {
      arn = "arn:aws:s3:::test-audit-000000000000-eu-central-1"
      id  = "test-audit-000000000000-eu-central-1"
    }
  }
}

variables {
  trail_name        = "test-audit"
  bucket_name       = "test-audit-000000000000-eu-central-1"
  state_bucket_name = "test-tfstate-000000000000-eu-central-1"
}

run "trail_records_management_events_and_the_state_bucket_only" {
  command = plan

  assert {
    condition = alltrue([
      aws_cloudtrail.this.is_multi_region_trail,
      aws_cloudtrail.this.include_global_service_events,
      aws_cloudtrail.this.enable_log_file_validation,
      aws_cloudtrail.this.enable_logging,
    ])
    error_message = "One trail for the account: every region, global services (IAM) too, digest files, logging on."
  }

  assert {
    condition     = aws_cloudtrail.this.s3_bucket_name == "test-audit-000000000000-eu-central-1"
    error_message = "The trail delivers to the module's own log bucket."
  }

  assert {
    condition = length([
      for s in aws_cloudtrail.this.advanced_event_selector : s
      if anytrue([for f in s.field_selector : f.field == "eventCategory" && try(contains(f.equals, "Management"), false)])
    ]) == 1
    error_message = "One selector records the management events."
  }

  # Data events are charged per event: exactly one selector takes them, on the state bucket's objects alone.
  assert {
    condition = jsonencode([
      for s in aws_cloudtrail.this.advanced_event_selector : sort(flatten([
        for f in s.field_selector : f.starts_with == null ? [] : f.starts_with if f.field == "resources.ARN"
      ]))
      if anytrue([for f in s.field_selector : f.field == "eventCategory" && try(contains(f.equals, "Data"), false)])
    ]) == jsonencode([["arn:aws:s3:::test-tfstate-000000000000-eu-central-1/"]])
    error_message = "Exactly one data-event selector, and it selects by ARN the state bucket's objects and nothing else."
  }

  assert {
    condition = alltrue([
      for s in aws_cloudtrail.this.advanced_event_selector : anytrue([
        for f in s.field_selector : f.field == "resources.type" && try(jsonencode(f.equals) == jsonencode(["AWS::S3::Object"]), false)
      ])
      if anytrue([for f in s.field_selector : f.field == "eventCategory" && try(contains(f.equals, "Data"), false)])
    ])
    error_message = "The data-event selector is for S3 objects (reads and writes of state files and locks)."
  }

  # No other field narrows the data events (eventName, readOnly): a read of state is as much the point as a write.
  assert {
    condition = alltrue([
      for s in aws_cloudtrail.this.advanced_event_selector : alltrue([
        for f in s.field_selector : contains(["eventCategory", "resources.type", "resources.ARN"], f.field)
      ])
      if anytrue([for f in s.field_selector : f.field == "eventCategory" && try(contains(f.equals, "Data"), false)])
    ])
    error_message = "The data-event selector records every object-level call on state: reads and writes, every event name."
  }
}

run "log_bucket_has_the_state_buckets_baseline" {
  command = plan

  assert {
    condition     = aws_s3_bucket_versioning.logs.versioning_configuration[0].status == "Enabled"
    error_message = "Versioning must be on: an overwritten or deleted log file keeps its previous version."
  }

  assert {
    condition = alltrue([
      aws_s3_bucket_public_access_block.logs.block_public_acls,
      aws_s3_bucket_public_access_block.logs.block_public_policy,
      aws_s3_bucket_public_access_block.logs.ignore_public_acls,
      aws_s3_bucket_public_access_block.logs.restrict_public_buckets,
    ])
    error_message = "All four public access block settings must be on."
  }

  assert {
    condition     = one(aws_s3_bucket_ownership_controls.logs.rule).object_ownership == "BucketOwnerEnforced"
    error_message = "ACLs must be off (BucketOwnerEnforced)."
  }

  assert {
    condition     = one(one(aws_s3_bucket_server_side_encryption_configuration.logs.rule).apply_server_side_encryption_by_default).sse_algorithm == "AES256"
    error_message = "Log files are encrypted at rest (SSE-S3)."
  }

  assert {
    condition = alltrue([for sid in ["DenyInsecureTransport", "DenyOutdatedTls"] :
    contains(jsondecode(aws_s3_bucket_policy.logs.policy).Statement[*].Sid, sid)])
    error_message = "The bucket policy refuses plain HTTP and TLS before 1.2."
  }

  assert {
    condition = alltrue([
      for a in ["s3:DeleteBucket", "s3:DeleteObject", "s3:DeleteObjectVersion"] : contains(one([
        for s in jsondecode(aws_s3_bucket_policy.logs.policy).Statement : s.Action
        if s.Sid == "DenyDeletingLogsOrTheBucket" && s.Effect == "Deny" && s.Principal == "*"
      ]), a)
    ])
    error_message = "Nobody deletes a log file, an old version or the bucket: only lifecycle expiry removes them."
  }

  assert {
    condition     = one(one(aws_s3_bucket_lifecycle_configuration.logs.rule).expiration).days == 365
    error_message = "Log files are kept a year by default."
  }

  assert {
    condition     = one(one(aws_s3_bucket_lifecycle_configuration.logs.rule).noncurrent_version_expiration).noncurrent_days == 30
    error_message = "A replaced or expired log file's previous version stays for 30 days by default."
  }
}

run "only_this_trail_writes_and_only_this_accounts_logs" {
  command = plan

  # The trail's ARN, built from its parts (the policy comes before the trail): it must be the trail the module makes.
  assert {
    condition = alltrue([
      for s in jsondecode(aws_s3_bucket_policy.logs.policy).Statement :
      s.Condition.StringEquals["aws:SourceArn"] == "arn:aws:cloudtrail:eu-central-1:000000000000:trail/test-audit"
      if s.Effect == "Allow"
    ])
    error_message = "Every Allow is for this account's trail only (aws:SourceArn), against a confused deputy."
  }

  assert {
    condition = [
      for s in jsondecode(aws_s3_bucket_policy.logs.policy).Statement : [s.Principal.Service, s.Action, s.Resource]
      if s.Effect == "Allow"
      ] == [
      ["cloudtrail.amazonaws.com", "s3:GetBucketAcl", "arn:aws:s3:::test-audit-000000000000-eu-central-1"],
      ["cloudtrail.amazonaws.com", "s3:PutObject", "arn:aws:s3:::test-audit-000000000000-eu-central-1/AWSLogs/000000000000/*"],
    ]
    error_message = "CloudTrail alone is allowed in, to check the bucket and to write under this account's AWSLogs/ prefix."
  }

  assert {
    condition = one([
      for s in jsondecode(aws_s3_bucket_policy.logs.policy).Statement : s.Condition.StringEquals["s3:x-amz-acl"]
      if s.Action == "s3:PutObject"
    ]) == "bucket-owner-full-control"
    error_message = "CloudTrail's writes leave the bucket owner owning each file."
  }
}

run "keeps_a_shorter_retention_on_request" {
  command = plan

  variables {
    retention_days = 90
  }

  assert {
    condition     = one(one(aws_s3_bucket_lifecycle_configuration.logs.rule).expiration).days == 90
    error_message = "retention_days reaches the lifecycle rule."
  }
}

run "refuses_a_retention_under_90_days" {
  command = plan

  variables {
    retention_days = 30
  }

  expect_failures = [var.retention_days]
}

run "refuses_an_undo_window_under_a_week" {
  command = plan

  variables {
    noncurrent_version_days = 1
  }

  expect_failures = [var.noncurrent_version_days]
}

run "refuses_a_bad_state_bucket_name" {
  command = plan

  variables {
    state_bucket_name = "arn:aws:s3:::state"
  }

  expect_failures = [var.state_bucket_name]
}

run "refuses_a_bad_trail_name" {
  command = plan

  variables {
    trail_name = "-audit"
  }

  expect_failures = [var.trail_name]
}
