output "name_servers" {
  description = "The zone's four name servers: set them as the domain's name servers at the registrar, once. Empty without a domain."
  value       = try(aws_route53_zone.this[0].name_servers, [])
}

output "zone_id" {
  description = "The hosted zone's ID, where platform/env.sh points the domain at each new load balancer. Null without a domain."
  value       = try(aws_route53_zone.this[0].zone_id, null)
}

output "certificate_arn" {
  description = "The certificate's ARN. The load balancer controller finds it by the Ingresses' host, so nothing needs it; it's here to check its status. Null without a domain."
  value       = try(aws_acm_certificate.this[0].arn, null)
}
