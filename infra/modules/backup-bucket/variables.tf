variable "bucket_name" {
  description = "The bucket's name. Bucket names are global across AWS, so it carries the account ID and region (infra/live/root.hcl)."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$", var.bucket_name))
    error_message = "bucket_name is 3-63 lowercase letters, digits and dashes, starting and ending with a letter or digit."
  }
}

variable "noncurrent_version_days" {
  description = "How many days a deleted or overwritten object's previous version is kept, so a mistaken delete can be undone."
  type        = number
  default     = 30

  validation {
    condition     = var.noncurrent_version_days >= 7
    error_message = "noncurrent_version_days is at least 7: a mistake has to be noticed before its undo expires."
  }
}
