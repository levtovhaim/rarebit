output "trail_arn" {
  description = "The trail's ARN, for `aws cloudtrail get-trail-status` and `get-event-selectors`."
  value       = aws_cloudtrail.this.arn
}

output "bucket_name" {
  description = "The log bucket's name: the files are under AWSLogs/<account>/CloudTrail/<region>/<yyyy>/<mm>/<dd>/."
  value       = aws_s3_bucket.logs.id
}

output "bucket_arn" {
  description = "The log bucket's ARN, for the IAM policies of whoever reads the audit."
  value       = aws_s3_bucket.logs.arn
}
