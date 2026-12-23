# standby-page

The page the domain shows while prod is down (ADR 0161): a few static files in a private S3 bucket, served by CloudFront under the domain's own name, with the SECONDARY half of the domain's Route 53 failover records. Prod runs only while someone works on it (ADR 0143), so most of the day this page is what the domain answers with.

- **Failover:** `platform/env.sh up` writes the PRIMARY A record (set `prod`) to the load balancer, with `EvaluateTargetHealth`; this module owns the SECONDARY A record (set `standby`) to the distribution. Route 53 answers with the page whenever the PRIMARY is missing (`env.sh down` deletes it once the load balancer is gone) or unhealthy (prod is starting, or any target group of the shared load balancer has no healthy target).
- **Files:** `files` maps each file name to its content and media type, written as objects at the bucket's root. `index.html` answers every path: the root by default, any other through CloudFront's 403/404 error responses, with status 200.
- **Access:** the bucket is private (all four public access block settings, ACLs off, SSE-S3, HTTPS only); its policy lets in only this distribution, through an origin access control that signs every request (SigV4).
- **TLS:** a certificate of its own for the domain, in us-east-1 (the only region CloudFront reads), through the resource's own `region` (AWS provider 6), validated by DNS in the domain's zone. ACM normally gives the same validation record in every region, so it is the one `infra/modules/dns` already wrote; `allow_overwrite` writes the same value again. The zone's CAA record lets Amazon issue it. HTTP redirects to HTTPS, TLS 1.2 or later (`TLSv1.2_2021`), SNI only.
- **Headers** (a response headers policy): the load balancer's HSTS (`hsts_max_age_seconds`, no `includeSubDomains`, no `preload`), a strict CSP (no script; styles from the page itself; a `data:` favicon), `nosniff`, `DENY` framing, `no-referrer`, and the web UI's Permissions-Policy and Cross-Origin-Opener-Policy. `Cache-Control: no-store` goes to browsers only, so none keeps showing the page once prod is back.
- **Caching:** the edge keeps each file 5 minutes, keyed by its path alone, so a changed page shows everywhere within 5 minutes of an apply, with no invalidation.
- **No IPv6, no logs, no WAF:** the load balancer answers on IPv4 only, so the domain has no AAAA record, and one for this page alone would send IPv6 clients here while prod is up. The page holds nothing and runs no code; a web ACL bills $5/month and more.
- **Cost:** CloudFront's always-free tier (1 TB and 10 million requests a month), S3 at cents, ACM free, alias queries free (`docs/cost.md`). Nothing bills by the hour.

It's applied from `infra/live/_global/standby-page`, which keeps the page's files in `page/` and reads the zone from `_global/dns` (`docs/runbooks/eks.md` → The domain).

## Usage

```hcl
include "root" {
  path   = find_in_parent_folders("root.hcl")
  expose = true
}

terraform {
  source = "${get_repo_root()}/infra/modules//standby-page"
}

dependency "dns" {
  config_path = "../dns"
}

inputs = {
  domain               = read_terragrunt_config(find_in_parent_folders("shared.hcl")).locals.domain
  zone_id              = dependency.dns.outputs.zone_id
  bucket_name          = include.root.locals.standby_bucket
  hsts_max_age_seconds = 86400
  files = {
    "index.html" = { content = file("${get_terragrunt_dir()}/page/index.html"), content_type = "text/html; charset=utf-8" }
    "style.css"  = { content = file("${get_terragrunt_dir()}/page/style.css"), content_type = "text/css; charset=utf-8" }
  }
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
| [aws_acm_certificate.page](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/acm_certificate) | resource |
| [aws_acm_certificate_validation.page](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/acm_certificate_validation) | resource |
| [aws_cloudfront_cache_policy.page](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/cloudfront_cache_policy) | resource |
| [aws_cloudfront_distribution.page](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/cloudfront_distribution) | resource |
| [aws_cloudfront_origin_access_control.page](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/cloudfront_origin_access_control) | resource |
| [aws_cloudfront_response_headers_policy.page](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/cloudfront_response_headers_policy) | resource |
| [aws_route53_record.standby](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/route53_record) | resource |
| [aws_route53_record.validation](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/route53_record) | resource |
| [aws_s3_bucket.page](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/s3_bucket) | resource |
| [aws_s3_bucket_ownership_controls.page](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/s3_bucket_ownership_controls) | resource |
| [aws_s3_bucket_policy.page](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/s3_bucket_policy) | resource |
| [aws_s3_bucket_public_access_block.page](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/s3_bucket_public_access_block) | resource |
| [aws_s3_bucket_server_side_encryption_configuration.page](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/s3_bucket_server_side_encryption_configuration) | resource |
| [aws_s3_object.file](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/s3_object) | resource |

## Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| bucket\_name | The private bucket that holds the page. Bucket names are global across AWS, so it carries the account ID and region (infra/live/root.hcl). | `string` | n/a | yes |
| domain | The domain players open, e.g. example.com (ADR 0125). The page answers there whenever the domain's primary record (the load balancer's, written by platform/env.sh up) is missing or unhealthy. | `string` | n/a | yes |
| files | The page's files, served from the domain's root: file name => its content and media type. index.html is the page every path answers with; the others are what it links to (its stylesheet). Static only: the Content-Security-Policy allows no script. | ```map(object({ content = string content_type = string }))``` | n/a | yes |
| hsts\_max\_age\_seconds | Strict-Transport-Security's max-age, the same as the load balancer sends (deploy/charts/service/templates/ingress.yaml): a browser sees one HSTS policy for the domain, whichever answers. | `number` | n/a | yes |
| zone\_id | The domain's public hosted zone (infra/modules/dns): the failover record and the certificate's validation record go there. | `string` | n/a | yes |
| answers\_domain | Whether the domain's SECONDARY failover record points at the page. False while a server outside AWS answers for the domain (ADR 0186): its simple record (infra/modules/dns) and a failover record can't share the name. | `bool` | `true` | no |
| name | The name of the CloudFront policies and origin access control, unique in the account. | `string` | `"rarebit-standby"` | no |

## Outputs

| Name | Description |
| ---- | ----------- |
| bucket\_name | The private bucket that holds the page's files. |
| certificate\_arn | The page's certificate, in us-east-1 (CloudFront's). |
| distribution\_domain\_name | The distribution's own name (dxxxx.cloudfront.net): the target of the SECONDARY record, and a way to see the page while prod is up (with the domain as the Host). |
| distribution\_id | The CloudFront distribution's ID: for an invalidation, should a changed page have to show before its 5 minutes at the edge run out. |
<!-- END_TF_DOCS -->
