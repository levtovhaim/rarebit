# audit-trail

The account's audit trail (ADR 0158): one CloudTrail trail that records every management event in every region, and every object-level call on the Terraform state bucket, so a read or a write of state says who made it, from where and when (ADR 0032, issue #58).

- **What's recorded:**
  - management events, read and write, in every region, global services (IAM, STS) included: the first copy of management events is free;
  - data events for the state bucket's objects only, chosen with an advanced event selector on `arn:aws:s3:::<state bucket>/`: `GetObject` of a `terraform.tfstate`, `PutObject` and `DeleteObject` of its `.tflock`, and every other object-level call there. No other bucket: data events are charged per event.
- **Where:** a log bucket of its own, `AWSLogs/<account>/CloudTrail/<region>/<yyyy>/<mm>/<dd>/`, one gzipped JSON file every few minutes per region with events, and a digest file per hour (`CloudTrail-Digest/`) that proves whether a log file was changed or deleted (`aws cloudtrail validate-logs`).
- **Retention:** a log file expires `retention_days` (365) after it's written; its previous version stays `noncurrent_version_days` (30) more.
- **The log bucket's baseline**, as the state bucket's: versioning, no ACLs, all four public access block settings, TLS 1.2 or later only, SSE-S3 with SSE-C blocked. Only this trail may write to it (`aws:SourceArn`), only under this account's `AWSLogs/` prefix, and nobody may delete a log file, a version or the bucket: lifecycle expiry is the only way out.
- **Not here:** no CloudWatch Logs delivery and no alert on these events (ADR 0158), no KMS key (SSE-S3, as the state bucket), no S3 server access logs on the log bucket (they'd need a third bucket; the digest files already show tampering).
- **Deletion:** `prevent_destroy` on the trail, the bucket, its versioning and its policy.

It's applied from `infra/live/_global/audit`, once (`_global` units never take a destroy, ADR 0037). Reading the audit: [runbook](../../../docs/runbooks/audit-trail.md).

## Usage

```hcl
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
```

<!-- BEGIN_TF_DOCS -->
## Requirements

| Name | Version |
| ---- | ------- |
| terraform | ~> 1.17 |
| aws | 6.73.0 |

## Providers

| Name | Version |
| ---- | ------- |
| aws | 6.73.0 |

## Resources

| Name | Type |
| ---- | ---- |
| [aws_cloudtrail.this](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/cloudtrail) | resource |
| [aws_s3_bucket.logs](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/s3_bucket) | resource |
| [aws_s3_bucket_lifecycle_configuration.logs](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/s3_bucket_lifecycle_configuration) | resource |
| [aws_s3_bucket_ownership_controls.logs](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/s3_bucket_ownership_controls) | resource |
| [aws_s3_bucket_policy.logs](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/s3_bucket_policy) | resource |
| [aws_s3_bucket_public_access_block.logs](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/s3_bucket_public_access_block) | resource |
| [aws_s3_bucket_server_side_encryption_configuration.logs](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/s3_bucket_server_side_encryption_configuration) | resource |
| [aws_s3_bucket_versioning.logs](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/s3_bucket_versioning) | resource |
| [aws_caller_identity.current](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/data-sources/caller_identity) | data source |
| [aws_region.current](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/data-sources/region) | data source |

## Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| bucket\_name | The log bucket's name. Bucket names are global across AWS, so it carries the account ID and region. | `string` | n/a | yes |
| state\_bucket\_name | The Terraform state bucket (infra/live/root.hcl): the only bucket whose object reads and writes the trail records. | `string` | n/a | yes |
| trail\_name | The trail's name. Part of its ARN, which the log bucket's policy names (aws:SourceArn). | `string` | n/a | yes |
| noncurrent\_version\_days | How many days an overwritten or expired log file's previous version is kept. | `number` | `30` | no |
| retention\_days | How many days a log file is kept after CloudTrail writes it. | `number` | `365` | no |

## Outputs

| Name | Description |
| ---- | ----------- |
| bucket\_arn | The log bucket's ARN, for the IAM policies of whoever reads the audit. |
| bucket\_name | The log bucket's name: the files are under AWSLogs/<account>/CloudTrail/<region>/<yyyy>/<mm>/<dd>/. |
| trail\_arn | The trail's ARN, for `aws cloudtrail get-trail-status` and `get-event-selectors`. |
<!-- END_TF_DOCS -->
