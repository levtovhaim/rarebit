# The S3 bucket Postgres's backups go to: CloudNativePG's base backups and its WAL archive, one folder
# per environment and per cluster generation (ADR 0073). The environments come and go every day; this
# bucket stays, so their data survives a teardown.

# No S3 server access logs, as for the state bucket (ADR 0032). The account's trail records this bucket's
# settings changes (management events) but not its objects: data events are for the state bucket only (ADR 0158).
#trivy:ignore:AWS-0089
resource "aws_s3_bucket" "backups" {
  bucket = var.bucket_name

  # The only copy of the data while the environments are down: a plan that would delete it fails.
  lifecycle {
    prevent_destroy = true
  }
}

# ACLs off: only IAM policies and the bucket policy decide who reads a backup.
resource "aws_s3_bucket_ownership_controls" "backups" {
  bucket = aws_s3_bucket.backups.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "backups" {
  bucket = aws_s3_bucket.backups.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# An overwritten or deleted object keeps its previous version for noncurrent_version_days: a mistaken
# delete (a retention policy set too short, a person's command) is undone by restoring that version.
resource "aws_s3_bucket_versioning" "backups" {
  bucket = aws_s3_bucket.backups.id

  versioning_configuration {
    status = "Enabled"
  }

  lifecycle {
    prevent_destroy = true
  }
}

# SSE-S3 (AES256), as the state bucket (ADR 0032): IAM decides who reads, and a KMS key would add
# $1/month and a key policy.
#trivy:ignore:AWS-0132
resource "aws_s3_bucket_server_side_encryption_configuration" "backups" {
  bucket = aws_s3_bucket.backups.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
    blocked_encryption_types = ["SSE-C"]
  }
}

# Current objects never expire here: CloudNativePG's retention policy deletes old backups and their
# WAL while a cluster runs, and a generation's last backup must outlive any time the environment is
# down. What expires is what a delete left behind.
resource "aws_s3_bucket_lifecycle_configuration" "backups" {
  bucket = aws_s3_bucket.backups.id

  rule {
    id     = "expire-deleted-objects"
    status = "Enabled"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = var.noncurrent_version_days
    }

    expiration {
      expired_object_delete_marker = true
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }

  depends_on = [aws_s3_bucket_versioning.backups]
}

# TLS 1.2 or later only, and nobody deletes the bucket or an object's old versions.
resource "aws_s3_bucket_policy" "backups" {
  bucket = aws_s3_bucket.backups.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyInsecureTransport"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = [aws_s3_bucket.backups.arn, "${aws_s3_bucket.backups.arn}/*"]
        Condition = { Bool = { "aws:SecureTransport" = "false" } }
      },
      {
        Sid       = "DenyOutdatedTls"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = [aws_s3_bucket.backups.arn, "${aws_s3_bucket.backups.arn}/*"]
        Condition = { NumericLessThan = { "s3:TlsVersion" = "1.2" } }
      },
      # A plain delete (CloudNativePG's retention) leaves the previous version, which lifecycle expires
      # later; deleting a version itself is what would lose data for good. Lifecycle expiry still works:
      # S3 doesn't check bucket policies for it.
      {
        Sid       = "DenyDeletingTheBucketOrItsHistory"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["s3:DeleteBucket", "s3:DeleteObjectVersion"]
        Resource  = [aws_s3_bucket.backups.arn, "${aws_s3_bucket.backups.arn}/*"]
      },
    ]
  })

  depends_on = [aws_s3_bucket_public_access_block.backups]

  lifecycle {
    prevent_destroy = true
  }
}
