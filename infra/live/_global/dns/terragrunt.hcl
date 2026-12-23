# The domain players open the game at (ADR 0125): its public hosted zone, and the certificate the load
# balancer's HTTPS listener uses. In _global, so no environment's teardown reaches them (ADR 0037): the
# registrar points the domain at this zone's name servers, and a new zone would have other ones.
#
# Applied once, after the domain is set in shared.hcl; then the domain's name servers are set at the
# registrar (docs/runbooks/eks.md → The domain). With no domain it creates nothing.
#
# RAREBIT_SERVER_IP, from .mise.local.toml, is the address of a server outside AWS that answers for the domain
# (ADR 0186): never in the repository, and sensitive, so no plan shows it. Unset: no such record.

include "root" {
  path   = find_in_parent_folders("root.hcl")
  expose = true
}

terraform {
  source = "${get_repo_root()}/infra/modules//dns"
}

inputs = {
  domain    = read_terragrunt_config(find_in_parent_folders("shared.hcl")).locals.domain
  server_ip = get_env("RAREBIT_SERVER_IP", "")
}

# Only while a deliberate destroy names this unit (root.hcl's destroying, ADR 0186). force_destroy: a record Terraform
# doesn't know, one an env.sh down couldn't delete, say, would keep the zone from going.
generate "deliberate_destroy" {
  path        = "destroy_override.tf"
  if_exists   = "overwrite_terragrunt"
  disable     = !include.root.locals.destroying
  if_disabled = "remove_terragrunt"
  contents    = <<-EOF
    resource "aws_route53_zone" "this" {
      force_destroy = true

      lifecycle {
        prevent_destroy = false
      }
    }
  EOF
}
