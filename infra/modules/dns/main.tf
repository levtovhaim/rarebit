# The domain's hosted zone and certificate (ADR 0125). Both outlive every environment: the registrar points
# the domain at this zone's name servers, which a new zone wouldn't have, and the certificate stays valid
# while ACM renews it through the validation records below.
locals {
  enabled = var.domain != ""
}

resource "aws_route53_zone" "this" {
  count = local.enabled ? 1 : 0

  name    = var.domain
  comment = "rarebit: the domain players open (ADR 0125)"

  lifecycle {
    prevent_destroy = true
  }
}

# Only ACM may issue certificates for the domain (RFC 8659); every other CA must refuse.
resource "aws_route53_record" "caa" {
  count = local.enabled ? 1 : 0

  zone_id = aws_route53_zone.this[0].zone_id
  name    = var.domain
  type    = "CAA"
  ttl     = 3600
  records = ["0 issue \"amazon.com\""]
}

# For the load balancer's HTTPS listener, in its region: the controller finds it by the Ingresses' host. The
# wildcard is for subdomains later on (previews, say); one certificate covers both.
resource "aws_acm_certificate" "this" {
  count = local.enabled ? 1 : 0

  domain_name               = var.domain
  subject_alternative_names = ["*.${var.domain}"]
  validation_method         = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

# The records ACM checks, first to issue the certificate and then at each renewal. The domain and its
# wildcard get the same record: the second write overwrites the first with the same value.
#
# There's no aws_acm_certificate_validation here on purpose: it would hold the apply until the registrar
# delegates the domain to this zone, which happens by hand after the first apply. ACM keeps checking for
# 72 hours, and the certificate turns ISSUED on its own (docs/runbooks/eks.md → The domain).
resource "aws_route53_record" "validation" {
  for_each = {
    for o in flatten([for c in aws_acm_certificate.this : c.domain_validation_options]) : o.domain_name => o
  }

  zone_id         = aws_route53_zone.this[0].zone_id
  name            = each.value.resource_record_name
  type            = each.value.resource_record_type
  records         = [each.value.resource_record_value]
  ttl             = 300
  allow_overwrite = true
}
