variable "parameter_names" {
  description = "Each parameter's name in SSM Parameter Store. External Secrets reads them by these names (deploy/platform/teardown-trigger), and prod's External Secrets role may read exactly these (infra/live/prod/eks)."
  type = object({
    app_id      = string
    private_key = string
  })

  validation {
    condition = alltrue([
      for n in values(var.parameter_names) : can(regex("^(/[a-z0-9-]+)+$", n))
    ])
    error_message = "Each name is a path: it starts with a slash, has no trailing one, and uses lowercase letters, digits and dashes, like /rarebit/global/teardown-trigger/app-id."
  }

  validation {
    condition     = var.parameter_names.app_id != var.parameter_names.private_key
    error_message = "The two parameters need different names."
  }
}

# The values: given at apply time only, from the shell of the person applying (TF_VAR_app_id,
# TF_VAR_private_key), never from git or a file in the repository. Ephemeral: Terraform keeps them out of
# the plan file and the state, and they reach only the parameters' write-only arguments.

variable "app_id" {
  description = "The GitHub App's numeric ID (its settings page, About). Not a secret on its own, kept with its key."
  type        = string
  ephemeral   = true
  sensitive   = true
  nullable    = false

  validation {
    condition     = can(regex("^[0-9]{1,12}$", var.app_id))
    error_message = "app_id is the App's numeric ID (digits only, no Client ID, no spaces or newline)."
  }
}

variable "private_key" {
  description = "The GitHub App's private key, the whole PEM file GitHub downloads. A credential: anyone who has it can start this repository's workflows as the App."
  type        = string
  ephemeral   = true
  sensitive   = true
  nullable    = false

  # One PEM block and nothing else: its header, base64 lines, its footer, and at most a final newline.
  validation {
    condition     = can(regex("^-----BEGIN [A-Z ]*PRIVATE KEY-----\\n([A-Za-z0-9+/=]+\\n)+-----END [A-Z ]*PRIVATE KEY-----\\n?$", var.private_key))
    error_message = "private_key is the PEM file as GitHub gives it: one private key block, with Unix line endings (no CR)."
  }
}

# Write-only values are never read back, so Terraform can't see a new one: a version tells it to write.
# Raise one, with the new value in the shell, to replace that parameter's value (docs/runbooks/eks.md).

variable "app_id_version" {
  description = "Raise it by one to write a new app_id (a new App)."
  type        = number
  default     = 1

  validation {
    condition     = var.app_id_version >= 1 && floor(var.app_id_version) == var.app_id_version
    error_message = "app_id_version is a whole number, 1 or more."
  }
}

variable "private_key_version" {
  description = "Raise it by one to write a new private_key (a key rotated or revoked)."
  type        = number
  default     = 1

  validation {
    condition     = var.private_key_version >= 1 && floor(var.private_key_version) == var.private_key_version
    error_message = "private_key_version is a whole number, 1 or more."
  }
}
