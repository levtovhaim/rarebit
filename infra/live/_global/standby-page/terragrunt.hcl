# The page the domain shows while prod is down (ADR 0161): its files in a private bucket, CloudFront with
# the domain's certificate in us-east-1, and the SECONDARY half of the domain's failover records. In
# _global, so no teardown reaches it; nothing in it bills by the hour (docs/cost.md).
#
# Applied once, after _global/dns, and again whenever the page's files (page/) change. The domain's old
# simple record must be gone first (docs/runbooks/eks.md → The domain: the standby page).
#
# With RAREBIT_SERVER_IP set, a server outside AWS answers for the domain (ADR 0186), and the failover record goes:
# apply this unit first, then _global/dns, which writes the server's record in its place (docs/runbooks/
# aws-on-demand.md → Move the domain).

include "root" {
  path   = find_in_parent_folders("root.hcl")
  expose = true
}

locals {
  shared = read_terragrunt_config(find_in_parent_folders("shared.hcl")).locals

  # The load balancer's HSTS max-age, read from the shared chart's Ingress: the page sends the same, so a
  # browser sees one policy for the domain whichever answers. regex fails here if the Ingress stops setting it.
  hsts_max_age_seconds = tonumber(regex(
    "strict_transport_security\\.header_value=max-age=([0-9]+)",
    file("${get_repo_root()}/deploy/charts/service/templates/ingress.yaml"),
  )[0])
}

terraform {
  source = "${get_repo_root()}/infra/modules//standby-page"
}

dependency "dns" {
  config_path = "../dns"

  # In a plan too, when the zone is gone (ADR 0186): CI plans every unit, and this one then shows what it would add. An
  # apply still stops until _global/dns has a zone.
  mock_outputs                            = { zone_id = "Z0000000000000000MOCK" }
  mock_outputs_allowed_terraform_commands = ["init", "validate", "plan"]
  skip_outputs                            = contains(["init", "validate"], get_terraform_command())
}

inputs = {
  domain               = local.shared.domain
  answers_domain       = get_env("RAREBIT_SERVER_IP", "") == ""
  zone_id              = dependency.dns.outputs.zone_id
  bucket_name          = include.root.locals.standby_bucket
  hsts_max_age_seconds = local.hsts_max_age_seconds

  # The page, in Hebrew, with its strings here rather than in apps/web's locale file (ADR 0161)
  files = {
    "index.html" = {
      content      = file("${get_terragrunt_dir()}/page/index.html")
      content_type = "text/html; charset=utf-8"
    }
    "style.css" = {
      content      = file("${get_terragrunt_dir()}/page/style.css")
      content_type = "text/css; charset=utf-8"
    }
  }
}
