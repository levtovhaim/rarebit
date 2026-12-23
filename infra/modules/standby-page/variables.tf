variable "domain" {
  description = "The domain players open, e.g. example.com (ADR 0125). The page answers there whenever the domain's primary record (the load balancer's, written by platform/env.sh up) is missing or unhealthy."
  type        = string

  validation {
    condition = (
      length(var.domain) <= 253 &&
      can(regex("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$", var.domain))
    )
    error_message = "domain is a lowercase name like example.com, with no scheme, trailing dot or wildcard."
  }
}

variable "answers_domain" {
  description = "Whether the domain's SECONDARY failover record points at the page. False while a server outside AWS answers for the domain (ADR 0186): its simple record (infra/modules/dns) and a failover record can't share the name."
  type        = bool
  default     = true
}

variable "zone_id" {
  description = "The domain's public hosted zone (infra/modules/dns): the failover record and the certificate's validation record go there."
  type        = string

  validation {
    condition     = can(regex("^Z[A-Z0-9]{1,32}$", var.zone_id))
    error_message = "zone_id is a Route 53 hosted zone ID, like Z0123456789ABCDEFGHIJ."
  }
}

variable "bucket_name" {
  description = "The private bucket that holds the page. Bucket names are global across AWS, so it carries the account ID and region (infra/live/root.hcl)."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$", var.bucket_name))
    error_message = "bucket_name is 3 to 63 lowercase letters, digits and hyphens."
  }
}

variable "name" {
  description = "The name of the CloudFront policies and origin access control, unique in the account."
  type        = string
  default     = "rarebit-standby"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,47}$", var.name))
    error_message = "name is up to 48 lowercase letters, digits and hyphens, starting with a letter."
  }
}

variable "files" {
  description = "The page's files, served from the domain's root: file name => its content and media type. index.html is the page every path answers with; the others are what it links to (its stylesheet). Static only: the Content-Security-Policy allows no script."
  type = map(object({
    content      = string
    content_type = string
  }))

  validation {
    condition     = contains(keys(var.files), "index.html")
    error_message = "files holds index.html: every path of the domain answers with it."
  }

  validation {
    condition     = alltrue([for name in keys(var.files) : can(regex("^[a-z0-9][a-z0-9._-]{0,62}$", name))])
    error_message = "Each file name is a plain lowercase name at the root, like style.css: no folders."
  }
}

variable "hsts_max_age_seconds" {
  description = "Strict-Transport-Security's max-age, the same as the load balancer sends (deploy/charts/service/templates/ingress.yaml): a browser sees one HSTS policy for the domain, whichever answers."
  type        = number

  validation {
    condition     = var.hsts_max_age_seconds >= 300 && var.hsts_max_age_seconds == floor(var.hsts_max_age_seconds)
    error_message = "hsts_max_age_seconds is a whole number of seconds, at least 300."
  }
}
