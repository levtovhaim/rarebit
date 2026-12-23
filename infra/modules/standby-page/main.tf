# The page the domain shows while prod is down (ADR 0161): a few static files in a private S3 bucket,
# served by CloudFront under the domain's own name and certificate. Route 53 sends players here through
# failover routing: platform/env.sh up writes the PRIMARY record to the load balancer, with
# EvaluateTargetHealth; this module owns the SECONDARY record. With no PRIMARY (prod is down, env.sh down
# deleted it) or an unhealthy one (prod is starting, or its targets fail), the domain answers with this page.
# Nothing here bills by the hour, so it stays up through every teardown (docs/cost.md).

locals {
  # The edge keeps a copy this long, so a changed page reaches every visitor within 5 minutes of an apply,
  # without an invalidation. Browsers keep nothing (Cache-Control: no-store, below).
  edge_ttl_seconds = 300

  # The page is plain HTML and CSS from this bucket: no script, no font or image from anywhere else, no form,
  # no frame. Its favicon is a data: URI.
  content_security_policy = "default-src 'none'; style-src 'self'; img-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"

  # ACM's validation record for the domain, once it has answered (unknown until then: only the values
  # wait for it, the key is the domain, known at plan)
  acm_records = { for o in aws_acm_certificate.page.domain_validation_options : o.domain_name => o }
}

# ---- The files: a private bucket only this distribution reads ---------------------------------------

# No access logs, as for the other buckets (ADR 0032): CloudFront serves the page, and nothing in the bucket
# is data. No versioning: the files come from git, and an apply writes them again.
#trivy:ignore:AWS-0089
#trivy:ignore:AWS-0090
resource "aws_s3_bucket" "page" {
  bucket = var.bucket_name

  # It only ever holds the files below, which git has: removing the module may empty it.
  force_destroy = true
}

# ACLs off: only the bucket policy decides who reads.
resource "aws_s3_bucket_ownership_controls" "page" {
  bucket = aws_s3_bucket.page.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "page" {
  bucket = aws_s3_bucket.page.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# SSE-S3 (AES256), as the state and backup buckets (ADR 0032): the page is public once served, and a KMS
# key would add $1/month and a grant for CloudFront.
#trivy:ignore:AWS-0132
resource "aws_s3_bucket_server_side_encryption_configuration" "page" {
  bucket = aws_s3_bucket.page.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
    blocked_encryption_types = ["SSE-C"]
  }
}

# Only this distribution, through its origin access control (signed requests), reads the files; nobody
# reads the bucket directly, and nothing over plain HTTP.
resource "aws_s3_bucket_policy" "page" {
  bucket = aws_s3_bucket.page.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "OnlyTheStandbyDistribution"
        Effect    = "Allow"
        Principal = { Service = "cloudfront.amazonaws.com" }
        Action    = "s3:GetObject"
        Resource  = "${aws_s3_bucket.page.arn}/*"
        Condition = { StringEquals = { "AWS:SourceArn" = aws_cloudfront_distribution.page.arn } }
      },
      {
        Sid       = "DenyInsecureTransport"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = [aws_s3_bucket.page.arn, "${aws_s3_bucket.page.arn}/*"]
        Condition = { Bool = { "aws:SecureTransport" = "false" } }
      },
    ]
  })

  depends_on = [aws_s3_bucket_public_access_block.page]
}

resource "aws_s3_object" "file" {
  for_each = var.files

  bucket       = aws_s3_bucket.page.id
  key          = each.key
  content      = each.value.content
  content_type = each.value.content_type
}

# ---- The certificate: CloudFront reads it from us-east-1 only ---------------------------------------

# The load balancer's certificate (infra/modules/dns) is in eu-central-1, where CloudFront can't use it. This
# one is the domain's alone, in us-east-1 through the resource's own region (AWS provider 6): the unit keeps
# one provider, with one set of default_tags. The zone's CAA record already lets Amazon issue it.
resource "aws_acm_certificate" "page" {
  region            = "us-east-1"
  domain_name       = var.domain
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

# ACM gives the same validation record for a domain in every region of an account, so this is normally the
# record infra/modules/dns already wrote for the load balancer's certificate: allow_overwrite writes the same
# value again. Both units are _global, which never take a destroy (ADR 0037).
resource "aws_route53_record" "validation" {
  for_each = toset([var.domain])

  zone_id         = var.zone_id
  name            = local.acm_records[each.key].resource_record_name
  type            = local.acm_records[each.key].resource_record_type
  records         = [local.acm_records[each.key].resource_record_value]
  ttl             = 300
  allow_overwrite = true
}

# CloudFront refuses a certificate that isn't issued yet: the apply waits here (minutes, the zone is
# delegated already).
resource "aws_acm_certificate_validation" "page" {
  region                  = "us-east-1"
  certificate_arn         = aws_acm_certificate.page.arn
  validation_record_fqdns = [for r in aws_route53_record.validation : r.fqdn]
}

# ---- CloudFront --------------------------------------------------------------------------------------

resource "aws_cloudfront_origin_access_control" "page" {
  name                              = var.name
  description                       = "rarebit: the standby page reads its bucket (ADR 0161)"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

# The cache key is the path alone: no cookie, header or query string reaches the bucket.
resource "aws_cloudfront_cache_policy" "page" {
  name    = "${var.name}-cache"
  comment = "rarebit: the standby page, 5 minutes at the edge (ADR 0161)"
  min_ttl = 0
  # The bucket sends no Cache-Control: the edge keeps each file edge_ttl_seconds.
  default_ttl = local.edge_ttl_seconds
  max_ttl     = local.edge_ttl_seconds

  parameters_in_cache_key_and_forwarded_to_origin {
    enable_accept_encoding_brotli = true
    enable_accept_encoding_gzip   = true

    cookies_config {
      cookie_behavior = "none"
    }
    headers_config {
      header_behavior = "none"
    }
    query_strings_config {
      query_string_behavior = "none"
    }
  }
}

# The headers the web UI's own server sends (apps/web/nginx.conf), with the load balancer's HSTS: a browser
# sees one policy for the domain, whichever answers. Cache-Control: no-store goes to the browser only (the
# edge still caches by the policy above): no browser keeps showing this page once prod is back.
resource "aws_cloudfront_response_headers_policy" "page" {
  name    = "${var.name}-headers"
  comment = "rarebit: the standby page's security headers, no-store for browsers (ADR 0161)"

  security_headers_config {
    strict_transport_security {
      access_control_max_age_sec = var.hsts_max_age_seconds
      include_subdomains         = false
      preload                    = false
      override                   = true
    }

    content_security_policy {
      content_security_policy = local.content_security_policy
      override                = true
    }

    content_type_options {
      override = true
    }

    frame_options {
      frame_option = "DENY"
      override     = true
    }

    referrer_policy {
      referrer_policy = "no-referrer"
      override        = true
    }
  }

  custom_headers_config {
    items {
      header   = "Cache-Control"
      value    = "no-store"
      override = true
    }
    items {
      header   = "Permissions-Policy"
      value    = "camera=(), microphone=(), geolocation=(), payment=(), usb=()"
      override = true
    }
    items {
      header   = "Cross-Origin-Opener-Policy"
      value    = "same-origin"
      override = true
    }
  }
}

# No access logs and no WAF: the page is static, holds nothing, and runs no code; a web ACL bills $5/month
# and more per rule (docs/cost.md). CloudFront's own DDoS protection (Shield Standard) applies anyway.
# No IPv6: the load balancer answers on IPv4 only, so the domain has an A record and no AAAA; an AAAA record
# for this page alone would send IPv6 clients here while prod is up.
#trivy:ignore:AWS-0010
#trivy:ignore:AWS-0011
resource "aws_cloudfront_distribution" "page" {
  enabled             = true
  comment             = "rarebit: the standby page while prod is down (ADR 0161)"
  aliases             = [var.domain]
  default_root_object = "index.html"
  # North America and Europe's edges only: the cheapest class, and the free tier covers it all the same.
  price_class     = "PriceClass_100"
  http_version    = "http2and3"
  is_ipv6_enabled = false

  origin {
    origin_id                = "page"
    domain_name              = aws_s3_bucket.page.bucket_regional_domain_name
    origin_access_control_id = aws_cloudfront_origin_access_control.page.id
  }

  default_cache_behavior {
    target_origin_id           = "page"
    viewer_protocol_policy     = "redirect-to-https"
    allowed_methods            = ["GET", "HEAD"]
    cached_methods             = ["GET", "HEAD"]
    compress                   = true
    cache_policy_id            = aws_cloudfront_cache_policy.page.id
    response_headers_policy_id = aws_cloudfront_response_headers_policy.page.id
  }

  # Every other path shows the page too: a game's link, an old tab's script. S3 answers 403 for a missing
  # file (CloudFront may not list the bucket), and 404 is here for completeness.
  dynamic "custom_error_response" {
    for_each = [403, 404]

    content {
      error_code            = custom_error_response.value
      response_code         = 200
      response_page_path    = "/index.html"
      error_caching_min_ttl = local.edge_ttl_seconds
    }
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    acm_certificate_arn      = aws_acm_certificate_validation.page.certificate_arn
    ssl_support_method       = "sni-only"
    minimum_protocol_version = "TLSv1.2_2021"
  }
}

# ---- The domain: the SECONDARY half of the failover pair ---------------------------------------------

# The PRIMARY half is platform/env.sh's: up writes it (set "prod", the load balancer, EvaluateTargetHealth)
# and down deletes it. Route 53 answers with this record whenever the PRIMARY is missing or unhealthy. With a server
# outside AWS answering for the domain (ADR 0186), there's no pair, and no such record.
resource "aws_route53_record" "standby" {
  count = var.answers_domain ? 1 : 0

  zone_id        = var.zone_id
  name           = var.domain
  type           = "A"
  set_identifier = "standby"

  failover_routing_policy {
    type = "SECONDARY"
  }

  alias {
    name    = aws_cloudfront_distribution.page.domain_name
    zone_id = aws_cloudfront_distribution.page.hosted_zone_id
    # Route 53 can't check a CloudFront target's health; the page is the last resort anyway.
    evaluate_target_health = false
  }
}
