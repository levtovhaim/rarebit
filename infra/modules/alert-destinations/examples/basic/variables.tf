# The URLs, from the shell only (TF_VAR_...): ephemeral, as in the module, so they reach neither the plan
# nor the state.

variable "slack_webhook_url" {
  description = "A Slack incoming webhook's URL."
  type        = string
  ephemeral   = true
  sensitive   = true
}

variable "heartbeat_url" {
  description = "A heartbeat check's ping URL."
  type        = string
  ephemeral   = true
  sensitive   = true
}
