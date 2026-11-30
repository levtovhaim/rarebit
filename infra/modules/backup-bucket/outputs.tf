output "bucket_name" {
  description = "The bucket's name, for CloudNativePG's destinationPath (s3://<name>/<env>)."
  value       = aws_s3_bucket.backups.id
}

output "bucket_arn" {
  description = "The bucket's ARN, for the IAM policies of the roles that write and read backups."
  value       = aws_s3_bucket.backups.arn
}
