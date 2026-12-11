output "trail_arn" {
  description = "ARN of the example trail."
  value       = module.audit_trail.trail_arn
}

output "bucket_name" {
  description = "Name of the example log bucket."
  value       = module.audit_trail.bucket_name
}
