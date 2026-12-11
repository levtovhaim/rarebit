variable "trail_name" {
  description = "The trail's name. Part of its ARN, which the log bucket's policy names (aws:SourceArn)."
  type        = string

  validation {
    condition     = can(regex("^[a-zA-Z0-9][a-zA-Z0-9._-]{2,127}$", var.trail_name))
    error_message = "trail_name is 3-128 letters, digits, periods, underscores and dashes, starting with a letter or digit."
  }
}

variable "bucket_name" {
  description = "The log bucket's name. Bucket names are global across AWS, so it carries the account ID and region."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$", var.bucket_name))
    error_message = "bucket_name is 3-63 lowercase letters, digits and dashes, starting and ending with a letter or digit."
  }
}

variable "state_bucket_name" {
  description = "The Terraform state bucket (infra/live/root.hcl): the only bucket whose object reads and writes the trail records."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$", var.state_bucket_name))
    error_message = "state_bucket_name is 3-63 lowercase letters, digits and dashes, starting and ending with a letter or digit."
  }
}

variable "retention_days" {
  description = "How many days a log file is kept after CloudTrail writes it."
  type        = number
  default     = 365

  validation {
    condition     = var.retention_days >= 90
    error_message = "retention_days is at least 90: the files must outlive CloudTrail's own 90 days of event history, which holds no data events at all."
  }
}

variable "noncurrent_version_days" {
  description = "How many days an overwritten or expired log file's previous version is kept."
  type        = number
  default     = 30

  validation {
    condition     = var.noncurrent_version_days >= 7
    error_message = "noncurrent_version_days is at least 7: a mistake has to be noticed before its undo expires."
  }
}
