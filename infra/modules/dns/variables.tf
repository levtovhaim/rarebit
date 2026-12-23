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
