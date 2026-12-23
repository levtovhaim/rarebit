variable "domain" {
  description = "The domain players open the game at, e.g. example.com: its public hosted zone and a certificate for it and its subdomains (ADR 0125). Empty: nothing is created, and the game stays on the load balancer's own address over HTTP."
  type        = string
  default     = ""

  validation {
    condition = var.domain == "" || (
      length(var.domain) <= 253 &&
      can(regex("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$", var.domain))
    )
    error_message = "domain is a lowercase name like example.com, with no scheme, trailing dot or wildcard, or empty."
  }
}

variable "server_ip" {
  description = "The public IPv4 address of a server outside AWS that answers for the domain (ADR 0186): the domain's A record points there, TTL 60. Sensitive, so no plan shows it. Empty: no such record. Route 53 takes it only while the domain has no failover records (infra/modules/standby-page's answers_domain, platform/env.sh's PRIMARY)."
  type        = string
  default     = ""
  sensitive   = true

  # Four numbers from 0 to 255 without leading zeros, and none of the ranges nobody reaches from the internet:
  # private, carrier NAT, loopback, link-local, documentation, benchmarks, multicast and reserved (RFC 6890).
  validation {
    condition = var.server_ip == "" || (
      can(regex("^((25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])(\\.|$)){4}$", var.server_ip)) &&
      !endswith(var.server_ip, ".") &&
      !can(regex("^(0|10|127|22[4-9]|2[3-5][0-9])\\.|^100\\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\\.|^169\\.254\\.|^172\\.(1[6-9]|2[0-9]|3[01])\\.|^192\\.(0\\.[02]|168)\\.|^198\\.(1[89]|51\\.100)\\.|^203\\.0\\.113\\.", var.server_ip))
    )
    error_message = "server_ip is a public IPv4 address, or empty."
  }
}
