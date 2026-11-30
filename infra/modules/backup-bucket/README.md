# backup-bucket

The S3 bucket that Postgres's backups go to: CloudNativePG's base backups and WAL archive (ADR 0073). The environments are created and destroyed every day; this bucket stays, so their data outlives each cluster.

- **Layout:** `s3://<bucket>/<env>/<generation>/`, one folder per cluster generation, written by that cluster only. A new cluster restores from the newest generation with a finished base backup, then writes to its own (ADR 0073).
- **Retention:** current objects never expire by lifecycle; CloudNativePG's `retentionPolicy` deletes old backups while a cluster runs, and a generation's last backup waits as long as the environment is down.
- **Versioning:** on. A deleted or overwritten object keeps its previous version for `noncurrent_version_days` (30), so a mistaken delete can be undone; the bucket policy denies deleting a version itself.
- **Access:** no ACLs, all four public access block settings on, TLS 1.2 or later only, and nobody may delete the bucket. Who reads and writes is decided by the roles' IAM policies (the Postgres cluster's Pod Identity role, `infra/modules/eks`).
- **Encryption:** SSE-S3 (AES256), SSE-C blocked, as the state bucket (ADR 0032).
- **Deletion:** `prevent_destroy` on the bucket, its versioning and its policy.

It's applied from `infra/live/_global/backups`, once (`_global` units never take a destroy, ADR 0037).

## Usage

```hcl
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
| [aws_s3_bucket.backups](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/s3_bucket) | resource |
| [aws_s3_bucket_lifecycle_configuration.backups](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/s3_bucket_lifecycle_configuration) | resource |
| [aws_s3_bucket_ownership_controls.backups](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/s3_bucket_ownership_controls) | resource |
| [aws_s3_bucket_policy.backups](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/s3_bucket_policy) | resource |
| [aws_s3_bucket_public_access_block.backups](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/s3_bucket_public_access_block) | resource |
| [aws_s3_bucket_server_side_encryption_configuration.backups](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/s3_bucket_server_side_encryption_configuration) | resource |
| [aws_s3_bucket_versioning.backups](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/s3_bucket_versioning) | resource |

## Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| bucket\_name | The bucket's name. Bucket names are global across AWS, so it carries the account ID and region (infra/live/root.hcl). | `string` | n/a | yes |
| noncurrent\_version\_days | How many days a deleted or overwritten object's previous version is kept, so a mistaken delete can be undone. | `number` | `30` | no |

## Outputs

| Name | Description |
| ---- | ----------- |
| bucket\_arn | The bucket's ARN, for the IAM policies of the roles that write and read backups. |
| bucket\_name | The bucket's name, for CloudNativePG's destinationPath (s3://<name>/<env>). |
<!-- END_TF_DOCS -->
