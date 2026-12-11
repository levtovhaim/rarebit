# The account's audit trail (ADR 0158): one CloudTrail trail, in every region, that records every
# management event and the object-level (data) events of the Terraform state bucket only, so each read
# and write of state names who made it (ADR 0032, issue #58). It delivers to a log bucket of its own,
# with the state bucket's baseline and a retention period.

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

locals {
  account_id       = data.aws_caller_identity.current.account_id
  state_bucket_arn = "arn:aws:s3:::${var.state_bucket_name}"

  # Built from its parts, not taken from aws_cloudtrail.this.arn: CloudTrail checks that it can write to
  # the bucket when the trail is created, so the bucket policy comes first and can't wait for the trail.
  trail_arn = "arn:aws:cloudtrail:${data.aws_region.current.region}:${local.account_id}:trail/${var.trail_name}"
}

# No S3 server access logs on the log bucket: they'd need a third bucket, and CloudTrail's own digest
# files already prove whether a log file was changed or removed (enable_log_file_validation below).
#trivy:ignore:AWS-0089
resource "aws_s3_bucket" "logs" {
  bucket = var.bucket_name

  # The audit record of the account: a plan that would delete it fails.
  lifecycle {
    prevent_destroy = true
  }
}

# ACLs off: only IAM policies and the bucket policy decide who reads a log file.
resource "aws_s3_bucket_ownership_controls" "logs" {
  bucket = aws_s3_bucket.logs.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "logs" {
  bucket = aws_s3_bucket.logs.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# A log file overwritten or deleted keeps its previous version for noncurrent_version_days.
resource "aws_s3_bucket_versioning" "logs" {
  bucket = aws_s3_bucket.logs.id

  versioning_configuration {
    status = "Enabled"
  }

  lifecycle {
    prevent_destroy = true
  }
}

# SSE-S3 (AES256), as the state bucket (ADR 0032): IAM decides who reads, and a KMS key would add
# $1/month and a key policy that CloudTrail would need too.
#trivy:ignore:AWS-0132
resource "aws_s3_bucket_server_side_encryption_configuration" "logs" {
  bucket = aws_s3_bucket.logs.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
    blocked_encryption_types = ["SSE-C"]
  }
}

# The retention: a log file expires retention_days after CloudTrail wrote it. In a versioned bucket that
# makes it noncurrent, and noncurrent_version_days later it's gone; S3 then removes the delete marker left
# alone (an expired object delete marker), as part of the same Expiration action.
resource "aws_s3_bucket_lifecycle_configuration" "logs" {
  bucket = aws_s3_bucket.logs.id

  rule {
    id     = "retention"
    status = "Enabled"

    filter {}

    expiration {
      days = var.retention_days
    }

    noncurrent_version_expiration {
      noncurrent_days = var.noncurrent_version_days
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }

  depends_on = [aws_s3_bucket_versioning.logs]
}

# TLS 1.2 or later only; this account's trail, and nothing else, may write here (aws:SourceArn, against a
# confused deputy: CloudTrail writing for another account's trail); and nobody deletes a log file, an old
# version or the bucket. Lifecycle expiry still works: S3 doesn't check bucket policies for it.
resource "aws_s3_bucket_policy" "logs" {
  bucket = aws_s3_bucket.logs.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyInsecureTransport"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = [aws_s3_bucket.logs.arn, "${aws_s3_bucket.logs.arn}/*"]
        Condition = { Bool = { "aws:SecureTransport" = "false" } }
      },
      {
        Sid       = "DenyOutdatedTls"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = [aws_s3_bucket.logs.arn, "${aws_s3_bucket.logs.arn}/*"]
        Condition = { NumericLessThan = { "s3:TlsVersion" = "1.2" } }
      },
      {
        Sid       = "CloudTrailChecksTheBucket"
        Effect    = "Allow"
        Principal = { Service = "cloudtrail.amazonaws.com" }
        Action    = "s3:GetBucketAcl"
        Resource  = aws_s3_bucket.logs.arn
        Condition = { StringEquals = { "aws:SourceArn" = local.trail_arn } }
      },
      {
        Sid       = "CloudTrailWritesThisAccountsLogs"
        Effect    = "Allow"
        Principal = { Service = "cloudtrail.amazonaws.com" }
        Action    = "s3:PutObject"
        Resource  = "${aws_s3_bucket.logs.arn}/AWSLogs/${local.account_id}/*"
        Condition = {
          StringEquals = {
            "aws:SourceArn" = local.trail_arn
            "s3:x-amz-acl"  = "bucket-owner-full-control"
          }
        }
      },
      {
        Sid       = "DenyDeletingLogsOrTheBucket"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["s3:DeleteBucket", "s3:DeleteObject", "s3:DeleteObjectVersion"]
        Resource  = [aws_s3_bucket.logs.arn, "${aws_s3_bucket.logs.arn}/*"]
      },
    ]
  })

  # Applied after the public access block, so the bucket is never briefly without either.
  depends_on = [aws_s3_bucket_public_access_block.logs]

  # Destroying the policy would stop the trail's deliveries and drop the TLS and delete guards.
  lifecycle {
    prevent_destroy = true
  }
}

# One trail for the account, in every region: management events (read and write, the first copy of which
# is free), and data events for the state bucket's objects alone, chosen by ARN. Not every bucket: data
# events cost per event, and the backups' WAL archive alone would be most of them.
#
# No CloudWatch Logs delivery: its ingestion costs, and nothing alerts on these events yet (ADR 0158).
# SSE-S3 rather than a KMS key, as for the bucket.
#trivy:ignore:AWS-0015
#trivy:ignore:AWS-0162
resource "aws_cloudtrail" "this" {
  name           = var.trail_name
  s3_bucket_name = aws_s3_bucket.logs.id

  is_multi_region_trail         = true
  include_global_service_events = true
  enable_log_file_validation    = true
  enable_logging                = true

  advanced_event_selector {
    name = "Every management event"

    field_selector {
      field  = "eventCategory"
      equals = ["Management"]
    }
  }

  advanced_event_selector {
    name = "The Terraform state bucket's objects"

    field_selector {
      field  = "eventCategory"
      equals = ["Data"]
    }

    field_selector {
      field  = "resources.type"
      equals = ["AWS::S3::Object"]
    }

    field_selector {
      field       = "resources.ARN"
      starts_with = ["${local.state_bucket_arn}/"]
    }
  }

  depends_on = [aws_s3_bucket_policy.logs]

  # Removing the trail stops the record without a trace in the trail itself (the DeleteTrail event is the
  # last one it keeps): a plan that would do it fails.
  lifecycle {
    prevent_destroy = true
  }
}
