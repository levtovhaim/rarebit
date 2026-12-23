# dns

The domain players open the game at (ADR 0125): its public hosted zone, and the certificate the load balancer's HTTPS listener uses. Both outlive every environment.

- **Zone:** a public Route 53 hosted zone for the domain. The registrar points the domain at its four name servers (the `name_servers` output), once, by hand; a new zone would have other ones, so the zone has `prevent_destroy`.
- **Certificate:** ACM, in the load balancer's region, for the domain and `*.<domain>`, validated through DNS: the validation record is in the zone, so ACM renews the certificate on its own. The load balancer controller finds it by the Ingresses' host; nothing needs its ARN.
- **No validation wait:** without `aws_acm_certificate_validation`, the first apply finishes before the registrar points at the zone. ACM keeps checking for 72 hours, and the certificate turns `ISSUED` once the record resolves. `infra/modules/gitops` names the domain on the cluster only after that.
- **CAA:** only Amazon may issue certificates for the domain.
- **No domain** (`domain = ""`): nothing is created.

It's applied from `infra/live/_global/dns`, with the domain from `infra/live/_global/shared.hcl` (`docs/runbooks/eks.md` → The domain).

## Usage

```hcl
include "root" {
  path   = find_in_parent_folders("root.hcl")
  expose = true
}

terraform {
  source = "${get_repo_root()}/infra/modules//dns"
}

inputs = {
  domain = read_terragrunt_config(find_in_parent_folders("shared.hcl")).locals.domain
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
| [aws_acm_certificate.this](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/acm_certificate) | resource |
| [aws_route53_record.caa](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/route53_record) | resource |
| [aws_route53_record.server](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/route53_record) | resource |
| [aws_route53_record.validation](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/route53_record) | resource |
| [aws_route53_zone.this](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/route53_zone) | resource |

## Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| domain | The domain players open the game at, e.g. example.com: its public hosted zone and a certificate for it and its subdomains (ADR 0125). Empty: nothing is created, and the game stays on the load balancer's own address over HTTP. | `string` | `""` | no |
| server\_ip | The public IPv4 address of a server outside AWS that answers for the domain (ADR 0186): the domain's A record points there, TTL 60. Sensitive, so no plan shows it. Empty: no such record. Route 53 takes it only while the domain has no failover records (infra/modules/standby-page's answers\_domain, platform/env.sh's PRIMARY). | `string` | `""` | no |

## Outputs

| Name | Description |
| ---- | ----------- |
| certificate\_arn | The certificate's ARN. The load balancer controller finds it by the Ingresses' host, so nothing needs it; it's here to check its status. Null without a domain. |
| name\_servers | The zone's four name servers: set them as the domain's name servers at the registrar, once. Empty without a domain. |
| zone\_id | The hosted zone's ID, where platform/env.sh points the domain at each new load balancer. Null without a domain. |
<!-- END_TF_DOCS -->
