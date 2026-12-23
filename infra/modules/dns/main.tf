# The domain's hosted zone and certificate (ADR 0125). Both outlive every environment: the registrar points
# the domain at this zone's name servers, which a new zone wouldn't have, and the certificate stays valid
# while ACM renews it through the validation records below.
locals {
  enabled = var.domain != ""
  # The names the certificate covers. The validation records are keyed by them: for_each's keys must be known
  # when Terraform plans, and ACM's own records are known only after it has made the certificate.
  names = local.enabled ? [var.domain, "*.${var.domain}"] : []
  # ACM's record for each name, once it has answered (unknown until then: only the values wait for it)
  acm_records = {
    for o in flatten([for c in aws_acm_certificate.this : c.domain_validation_options]) : o.domain_name => o
  }
}

resource "aws_route53_zone" "this" {
  count = local.enabled ? 1 : 0

  name    = var.domain
  comment = "rarebit: the domain players open (ADR 0125)"

  lifecycle {
    prevent_destroy = true
  }
}

# Only ACM, for the load balancer and the standby page, and Let's Encrypt, for a server outside AWS (ADR 0186), may
# issue certificates for the domain (RFC 8659); every other CA must refuse.
resource "aws_route53_record" "caa" {
  count = local.enabled ? 1 : 0

  zone_id = aws_route53_zone.this[0].zone_id
  name    = var.domain
  type    = "CAA"
  ttl     = 3600
  records = ["0 issue \"amazon.com\"", "0 issue \"letsencrypt.org\""]
}

# A server outside AWS that answers for the domain (ADR 0186). A simple record, not the PRIMARY of a failover pair:
# Route 53 refuses a PRIMARY to a plain address without a health check, and health checks bill monthly. So the
# standby page's SECONDARY goes first (its unit, with the same address set): the two can't share a name and type.
# TTL 60, as short as an alias to a load balancer: a wrong address is corrected within a minute.
resource "aws_route53_record" "server" {
  # Whether there is an address is no secret; the address stays sensitive
  count = local.enabled && nonsensitive(var.server_ip != "") ? 1 : 0

  zone_id = aws_route53_zone.this[0].zone_id
  name    = var.domain
  type    = "A"
  ttl     = 60
  records = [var.server_ip]
}

# For the load balancer's HTTPS listener, in its region: the controller finds it by the Ingresses' host. The
# wildcard is for subdomains later on (previews, say); one certificate covers both.
resource "aws_acm_certificate" "this" {
  count = local.enabled ? 1 : 0

  domain_name               = local.names[0]
  subject_alternative_names = [local.names[1]]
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
  for_each = toset(local.names)

  zone_id         = aws_route53_zone.this[0].zone_id
  name            = local.acm_records[each.key].resource_record_name
  type            = local.acm_records[each.key].resource_record_type
  records         = [local.acm_records[each.key].resource_record_value]
  ttl             = 300
  allow_overwrite = true
}
