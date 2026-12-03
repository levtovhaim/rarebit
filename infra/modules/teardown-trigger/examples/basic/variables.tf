# The values, from the shell only (TF_VAR_...): ephemeral, as in the module, so they reach neither the
# plan nor the state.

variable "app_id" {
  description = "A GitHub App's numeric ID."
  type        = string
  ephemeral   = true
  sensitive   = true
}

variable "private_key" {
  description = "That App's private key, PEM."
  type        = string
  ephemeral   = true
  sensitive   = true
}
