# The domain players open the game at (ADR 0125): its public hosted zone, and the certificate the load
# balancer's HTTPS listener uses. In _global, so no environment's teardown reaches them (ADR 0037): the
# registrar points the domain at this zone's name servers, and a new zone would have other ones.
#
# Applied once, after the domain is set in shared.hcl; then the domain's name servers are set at the
# registrar (docs/runbooks/eks.md → The domain). With no domain it creates nothing.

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
