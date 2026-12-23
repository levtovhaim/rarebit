# `terraform test` in the module directory (make infra). The AWS provider is mocked: nothing reaches
# AWS and no credentials are needed.

mock_provider "aws" {
  override_during = plan

  mock_resource "aws_s3_bucket" {
    defaults = {
      id                          = "test-standby-000000000000-eu-central-1"
      arn                         = "arn:aws:s3:::test-standby-000000000000-eu-central-1"
      bucket_regional_domain_name = "test-standby-000000000000-eu-central-1.s3.eu-central-1.amazonaws.com"
    }
  }

  mock_resource "aws_cloudfront_distribution" {
    defaults = {
      id             = "E000000000TEST"
      arn            = "arn:aws:cloudfront::000000000000:distribution/E000000000TEST"
      domain_name    = "d0000000000000.cloudfront.net"
      hosted_zone_id = "Z2FDTNDATAQYW2"
    }
  }

  mock_resource "aws_cloudfront_origin_access_control" {
    defaults = {
      id = "E0000000000OAC"
    }
  }

  mock_resource "aws_cloudfront_cache_policy" {
    defaults = {
      id = "00000000-0000-0000-0000-00000000cace"
    }
  }

  mock_resource "aws_cloudfront_response_headers_policy" {
    defaults = {
      id = "00000000-0000-0000-0000-0000000000ed"
    }
  }

  mock_resource "aws_acm_certificate" {
    defaults = {
      arn = "arn:aws:acm:us-east-1:000000000000:certificate/00000000-0000-0000-0000-000000000000"
      domain_validation_options = [
        {
          domain_name           = "example.com"
          resource_record_name  = "_0000.example.com."
          resource_record_type  = "CNAME"
          resource_record_value = "_1111.acm-validations.aws."
        },
      ]
    }
  }

  mock_resource "aws_acm_certificate_validation" {
    defaults = {
      certificate_arn = "arn:aws:acm:us-east-1:000000000000:certificate/00000000-0000-0000-0000-000000000000"
    }
  }
}

# The same provider as a real plan sees it: what AWS computes (ACM's validation record, the distribution's
# name) stays unknown until apply. The dns module's tests found an invalid for_each this way.
mock_provider "aws" {
  alias = "unknown_until_apply"
}

variables {
  domain               = "example.com"
  zone_id              = "Z0000000000000000TEST"
  bucket_name          = "test-standby-000000000000-eu-central-1"
  hsts_max_age_seconds = 86400
  files = {
    "index.html" = { content = "<!doctype html><title>t</title>", content_type = "text/html; charset=utf-8" }
    "style.css"  = { content = "body{}", content_type = "text/css; charset=utf-8" }
  }
}

run "plans_while_acm_has_not_answered_yet" {
  command = plan

  providers = {
    aws = aws.unknown_until_apply
  }

  assert {
    condition     = toset(keys(aws_route53_record.validation)) == toset(["example.com"])
    error_message = "The validation record's key is the domain, known before ACM answers."
  }
}

run "the_bucket_is_private_and_only_the_distribution_reads_it" {
  command = plan

  assert {
    condition = alltrue([
      aws_s3_bucket_public_access_block.page.block_public_acls,
      aws_s3_bucket_public_access_block.page.block_public_policy,
      aws_s3_bucket_public_access_block.page.ignore_public_acls,
      aws_s3_bucket_public_access_block.page.restrict_public_buckets,
    ])
    error_message = "All four public access block settings must be on: the bucket is never public, CloudFront is."
  }

  assert {
    condition     = one(aws_s3_bucket_ownership_controls.page.rule).object_ownership == "BucketOwnerEnforced"
    error_message = "ACLs must be off (BucketOwnerEnforced): only the bucket policy decides who reads."
  }

  assert {
    condition     = one(one(aws_s3_bucket_server_side_encryption_configuration.page.rule).apply_server_side_encryption_by_default).sse_algorithm == "AES256"
    error_message = "The files are encrypted at rest (SSE-S3)."
  }

  # Exactly one statement lets anyone in: CloudFront's service, for this distribution only (OAC).
  assert {
    condition = [
      for s in jsondecode(aws_s3_bucket_policy.page.policy).Statement : {
        principal = s.Principal
        action    = s.Action
        resource  = s.Resource
        source    = s.Condition.StringEquals["AWS:SourceArn"]
      } if s.Effect == "Allow"
      ] == [{
        principal = { Service = "cloudfront.amazonaws.com" }
        action    = "s3:GetObject"
        resource  = "arn:aws:s3:::test-standby-000000000000-eu-central-1/*"
        source    = "arn:aws:cloudfront::000000000000:distribution/E000000000TEST"
    }]
    error_message = "The bucket policy admits only this distribution, to read objects (s3:GetObject, AWS:SourceArn = its ARN)."
  }

  assert {
    condition = anytrue([
      for s in jsondecode(aws_s3_bucket_policy.page.policy).Statement :
      s.Sid == "DenyInsecureTransport" && s.Effect == "Deny" && s.Condition.Bool["aws:SecureTransport"] == "false"
    ])
    error_message = "The bucket policy refuses plain HTTP."
  }

  assert {
    condition = (
      one(aws_cloudfront_distribution.page.origin).origin_access_control_id == aws_cloudfront_origin_access_control.page.id &&
      aws_cloudfront_origin_access_control.page.origin_access_control_origin_type == "s3" &&
      aws_cloudfront_origin_access_control.page.signing_behavior == "always" &&
      aws_cloudfront_origin_access_control.page.signing_protocol == "sigv4"
    )
    error_message = "CloudFront signs every request to the bucket (origin access control, SigV4, always)."
  }

  assert {
    condition = (
      aws_s3_object.file["index.html"].content_type == "text/html; charset=utf-8" &&
      aws_s3_object.file["style.css"].key == "style.css"
    )
    error_message = "Each file is an object at the root, with its media type."
  }
}

run "the_certificate_is_in_us_east_1" {
  command = plan

  assert {
    condition = (
      aws_acm_certificate.page.region == "us-east-1" &&
      aws_acm_certificate_validation.page.region == "us-east-1"
    )
    error_message = "CloudFront reads certificates from us-east-1 only."
  }

  assert {
    condition = (
      aws_acm_certificate.page.domain_name == "example.com" &&
      length(aws_acm_certificate.page.subject_alternative_names) <= 1 &&
      aws_acm_certificate.page.validation_method == "DNS"
    )
    error_message = "The certificate is the domain's, validated through DNS."
  }

  assert {
    condition = alltrue([
      for r in aws_route53_record.validation :
      r.zone_id == "Z0000000000000000TEST" && r.type == "CNAME" && r.allow_overwrite
    ])
    error_message = "The validation record is a CNAME in the domain's zone, which the dns unit may have written already."
  }

  assert {
    condition = (
      one(aws_cloudfront_distribution.page.viewer_certificate).acm_certificate_arn == aws_acm_certificate_validation.page.certificate_arn &&
      one(aws_cloudfront_distribution.page.viewer_certificate).ssl_support_method == "sni-only" &&
      one(aws_cloudfront_distribution.page.viewer_certificate).minimum_protocol_version == "TLSv1.2_2021"
    )
    error_message = "The distribution uses the validated certificate, SNI only, TLS 1.2 or later (TLSv1.2_2021)."
  }
}

run "the_distribution_shows_the_page_on_every_path" {
  command = plan

  assert {
    condition     = aws_cloudfront_distribution.page.aliases == toset(["example.com"])
    error_message = "The distribution answers for the domain."
  }

  assert {
    condition = (
      one(aws_cloudfront_distribution.page.default_cache_behavior).viewer_protocol_policy == "redirect-to-https" &&
      toset(one(aws_cloudfront_distribution.page.default_cache_behavior).allowed_methods) == toset(["GET", "HEAD"])
    )
    error_message = "HTTP redirects to HTTPS, and only GET and HEAD reach the bucket."
  }

  assert {
    condition = (
      aws_cloudfront_distribution.page.price_class == "PriceClass_100" &&
      aws_cloudfront_distribution.page.default_root_object == "index.html"
    )
    error_message = "The cheapest price class, and index.html at the root."
  }

  assert {
    condition = {
      for e in aws_cloudfront_distribution.page.custom_error_response :
      e.error_code => [e.response_code, e.response_page_path]
    } == { 403 = [200, "/index.html"], 404 = [200, "/index.html"] }
    error_message = "Any other path (S3 answers 403 or 404) shows index.html."
  }

  assert {
    condition     = !aws_cloudfront_distribution.page.is_ipv6_enabled
    error_message = "No IPv6: the domain has no AAAA record, so IPv6 clients never reach the page while prod is up."
  }
}

run "the_record_is_the_secondary_half_of_the_failover_pair" {
  command = plan

  assert {
    condition = (
      aws_route53_record.standby[0].zone_id == "Z0000000000000000TEST" &&
      aws_route53_record.standby[0].name == "example.com" &&
      aws_route53_record.standby[0].type == "A"
    )
    error_message = "An A record for the domain, in its zone (the load balancer's PRIMARY is an A record too)."
  }

  assert {
    condition = (
      one(aws_route53_record.standby[0].failover_routing_policy).type == "SECONDARY" &&
      aws_route53_record.standby[0].set_identifier == "standby"
    )
    error_message = "The page's record is the SECONDARY one (set standby): Route 53 answers with it only when the PRIMARY is missing or unhealthy."
  }

  assert {
    condition = (
      one(aws_route53_record.standby[0].alias).name == "d0000000000000.cloudfront.net" &&
      one(aws_route53_record.standby[0].alias).zone_id == "Z2FDTNDATAQYW2" &&
      !one(aws_route53_record.standby[0].alias).evaluate_target_health
    )
    error_message = "An alias to the distribution, which Route 53 can't health-check."
  }
}

run "the_headers_match_the_load_balancers_and_browsers_keep_nothing" {
  command = plan

  assert {
    condition = (
      one(one(aws_cloudfront_response_headers_policy.page.security_headers_config).strict_transport_security).access_control_max_age_sec == 86400 &&
      !one(one(aws_cloudfront_response_headers_policy.page.security_headers_config).strict_transport_security).include_subdomains &&
      !one(one(aws_cloudfront_response_headers_policy.page.security_headers_config).strict_transport_security).preload &&
      one(one(aws_cloudfront_response_headers_policy.page.security_headers_config).strict_transport_security).override
    )
    error_message = "HSTS is the load balancer's: max-age=86400, no includeSubDomains, no preload."
  }

  assert {
    condition = (
      one(one(aws_cloudfront_response_headers_policy.page.security_headers_config).content_security_policy).content_security_policy == "default-src 'none'; style-src 'self'; img-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'" &&
      one(one(aws_cloudfront_response_headers_policy.page.security_headers_config).content_security_policy).override
    )
    error_message = "A strict CSP: nothing by default, styles from the page's own origin, no script at all."
  }

  assert {
    condition     = one(one(aws_cloudfront_response_headers_policy.page.security_headers_config).content_type_options).override
    error_message = "X-Content-Type-Options: nosniff."
  }

  assert {
    condition = contains([
      for h in one(aws_cloudfront_response_headers_policy.page.custom_headers_config).items : [h.header, h.value, h.override]
    ], ["Cache-Control", "no-store", true])
    error_message = "Browsers get Cache-Control: no-store, so none keeps showing the page once prod is back."
  }

  assert {
    condition     = one(aws_cloudfront_distribution.page.default_cache_behavior).response_headers_policy_id == aws_cloudfront_response_headers_policy.page.id
    error_message = "The headers policy is on the distribution's only behavior."
  }

  assert {
    condition = (
      aws_cloudfront_cache_policy.page.max_ttl <= 300 &&
      one(one(aws_cloudfront_cache_policy.page.parameters_in_cache_key_and_forwarded_to_origin).query_strings_config).query_string_behavior == "none" &&
      one(one(aws_cloudfront_cache_policy.page.parameters_in_cache_key_and_forwarded_to_origin).cookies_config).cookie_behavior == "none"
    )
    error_message = "The edge keeps a file 5 minutes at most, keyed by its path alone."
  }
}

run "follows_the_load_balancers_hsts" {
  command = plan

  variables {
    hsts_max_age_seconds = 31536000
  }

  assert {
    condition     = one(one(aws_cloudfront_response_headers_policy.page.security_headers_config).strict_transport_security).access_control_max_age_sec == 31536000
    error_message = "HSTS's max-age follows its input."
  }
}

run "refuses_a_page_without_index_html" {
  command = plan

  variables {
    files = { "page.html" = { content = "x", content_type = "text/html" } }
  }

  expect_failures = [var.files]
}

run "refuses_a_file_in_a_folder" {
  command = plan

  variables {
    files = {
      "index.html"     = { content = "x", content_type = "text/html" }
      "assets/app.css" = { content = "x", content_type = "text/css" }
    }
  }

  expect_failures = [var.files]
}

run "leaves_the_domain_to_a_server_outside_aws" {
  command = plan

  variables {
    answers_domain = false
  }

  assert {
    condition     = length(aws_route53_record.standby) == 0
    error_message = "No failover record: a simple record for the same name, another server's, needs its place (ADR 0186)."
  }

  assert {
    condition     = aws_cloudfront_distribution.page.enabled && length(aws_route53_record.validation) == 1
    error_message = "The rest of the page stays: setting it back only needs the record."
  }
}

run "refuses_a_trailing_dot" {
  command = plan

  variables {
    domain = "example.com."
  }

  expect_failures = [var.domain]
}

run "refuses_a_zone_that_isnt_one" {
  command = plan

  variables {
    zone_id = "/hostedzone/Z0000000000000000TEST"
  }

  expect_failures = [var.zone_id]
}
