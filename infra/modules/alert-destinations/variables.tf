variable "parameter_names" {
  description = "Each parameter's name in SSM Parameter Store. External Secrets reads them by these names (deploy/platform/external-secrets-config), and prod's External Secrets role may read exactly these (infra/live/prod/eks)."
  type = object({
    slack_webhook_url = string
    heartbeat_url     = string
  })

  validation {
    condition = alltrue([
      for n in values(var.parameter_names) : can(regex("^(/[a-z0-9-]+)+$", n))
    ])
    error_message = "Each name is a path: it starts with a slash, has no trailing one, and uses lowercase letters, digits and dashes, like /rarebit/global/alerting/slack-webhook-url."
  }

  validation {
    condition     = var.parameter_names.slack_webhook_url != var.parameter_names.heartbeat_url
    error_message = "The two parameters need different names."
  }
}

# The values: given at apply time only, from the shell of the person applying (TF_VAR_slack_webhook_url,
# TF_VAR_heartbeat_url), never from git or a file. Ephemeral: Terraform keeps them out of the plan file and
# the state, and they reach only the parameters' write-only arguments.

variable "slack_webhook_url" {
  description = "The Slack incoming webhook's URL that Alertmanager posts every alert to (https://hooks.slack.com/services/...). A credential: anyone who has it can post to the channel."
  type        = string
  ephemeral   = true
  sensitive   = true
  nullable    = false

  validation {
    condition     = can(regex("^https://hooks\\.slack\\.com/services/[A-Za-z0-9]+/[A-Za-z0-9]+/[A-Za-z0-9]+$", var.slack_webhook_url))
    error_message = "slack_webhook_url is a Slack incoming webhook: https://hooks.slack.com/services/<team>/<channel>/<token>, with no spaces or newline."
  }
}

variable "heartbeat_url" {
  description = "The heartbeat (dead man's switch) check's ping URL, which Alertmanager calls about every minute while it runs, from Watchdog. Its failure path is the same URL plus /fail (healthchecks.io's)."
  type        = string
  ephemeral   = true
  sensitive   = true
  nullable    = false

  # No query or fragment and no trailing slash: External Secrets appends /fail to it for the failure path.
  validation {
    condition     = can(regex("^https://[a-z0-9.-]+(/[A-Za-z0-9._~-]+)+$", var.heartbeat_url))
    error_message = "heartbeat_url is an https URL with a path and no query, fragment, trailing slash, spaces or newline, like https://hc-ping.com/<uuid>."
  }
}

# Write-only values are never read back, so Terraform can't see a new one: a version tells it to write.
# Raise one, with the new value in the shell, to replace that parameter's value (docs/runbooks/alerts.md).

variable "slack_webhook_url_version" {
  description = "Raise it by one to write a new slack_webhook_url (the old webhook replaced or revoked)."
  type        = number
  default     = 1

  validation {
    condition     = var.slack_webhook_url_version >= 1 && floor(var.slack_webhook_url_version) == var.slack_webhook_url_version
    error_message = "slack_webhook_url_version is a whole number, 1 or more."
  }
}

variable "heartbeat_url_version" {
  description = "Raise it by one to write a new heartbeat_url (a new check)."
  type        = number
  default     = 1

  validation {
    condition     = var.heartbeat_url_version >= 1 && floor(var.heartbeat_url_version) == var.heartbeat_url_version
    error_message = "heartbeat_url_version is a whole number, 1 or more."
  }
}
