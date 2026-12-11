output "distribution_id" {
  description = "The CloudFront distribution's ID: for an invalidation, should a changed page have to show before its 5 minutes at the edge run out."
  value       = aws_cloudfront_distribution.page.id
}

output "distribution_domain_name" {
  description = "The distribution's own name (dxxxx.cloudfront.net): the target of the SECONDARY record, and a way to see the page while prod is up (with the domain as the Host)."
  value       = aws_cloudfront_distribution.page.domain_name
}

output "bucket_name" {
  description = "The private bucket that holds the page's files."
  value       = aws_s3_bucket.page.id
}

output "certificate_arn" {
  description = "The page's certificate, in us-east-1 (CloudFront's)."
  value       = aws_acm_certificate.page.arn
}
