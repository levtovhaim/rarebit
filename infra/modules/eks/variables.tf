variable "name" {
  description = "The cluster's name, e.g. rarebit-prod. It also prefixes its IAM roles."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,30}$", var.name))
    error_message = "name is 3-31 lowercase letters, digits and dashes."
  }
}

variable "kubernetes_version" {
  description = "The EKS Kubernetes version: the newest in standard support (CLAUDE.md rule 6: never one in extended support)."
  type        = string

  validation {
    condition     = can(regex("^1\\.[0-9]{2}$", var.kubernetes_version))
    error_message = "kubernetes_version is a minor version like 1.37."
  }
}

variable "vpc_id" {
  description = "The VPC (infra/modules/network)."
  type        = string
}

variable "subnet_ids" {
  description = "The private subnets for the nodes, the pods and the control plane's network interfaces, in at least two zones."
  type        = list(string)

  validation {
    condition     = length(var.subnet_ids) >= 2
    error_message = "subnet_ids lists at least two private subnets (EKS needs two zones)."
  }
}

variable "admin_cidrs" {
  description = "The addresses allowed to reach the cluster's public API endpoint: the operators' own IPs (/32). CI never talks to the cluster. Personal data: the unit that sets it is a private state unit (ADR 0042)."
  type        = list(string)
  sensitive   = true

  validation {
    condition = length(var.admin_cidrs) > 0 && alltrue([
      for c in var.admin_cidrs : can(cidrhost(c, 0)) && tonumber(split("/", c)[1]) >= 24
    ])
    error_message = "admin_cidrs lists at least one IPv4 range of /24 or smaller: never 0.0.0.0/0."
  }
}

variable "node_instance_types" {
  description = "The managed node group's instance types, on-demand. c7i-flex.large (2 vCPU, 4 GiB): the smallest the AWS Free plan launches with a t3.medium's memory (the plan refuses t3.medium)."
  type        = list(string)
  default     = ["c7i-flex.large"]
}

variable "node_count" {
  description = "How many nodes the managed node group runs (it can grow by one during a rolling update). They hold Karpenter and the system pods; Karpenter adds the nodes everything else needs (ADR 0072)."
  type        = number
  default     = 1

  validation {
    condition     = var.node_count >= 1 && var.node_count <= 5
    error_message = "node_count is 1 to 5."
  }
}

variable "teardown_role_arn" {
  description = "The nightly teardown's CI role (infra/modules/github-oidc, ADR 0075), given the Kubernetes group rarebit-teardown through an access entry (its rights: deploy/platform/teardown-access, ADR 0151), or null for none."
  type        = string
  default     = null

  validation {
    condition     = var.teardown_role_arn == null || can(regex("^arn:aws:iam::[0-9]{12}:role/ci/[A-Za-z0-9+=,.@_-]+$", var.teardown_role_arn))
    error_message = "teardown_role_arn is a role under the /ci/ path, or null."
  }
}

variable "backup_bucket_arn" {
  description = "The bucket Postgres's backups go to (infra/modules/backup-bucket, ADR 0073)."
  type        = string

  validation {
    condition     = can(regex("^arn:aws:s3:::[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$", var.backup_bucket_arn))
    error_message = "backup_bucket_arn is an S3 bucket's ARN."
  }
}

variable "backup_prefix" {
  description = "This environment's folder in the backup bucket, e.g. prod: the Postgres role reads and writes only under it."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9-]+$", var.backup_prefix))
    error_message = "backup_prefix is one folder name: lowercase letters, digits and dashes."
  }
}

variable "parameter_path" {
  description = "This environment's path in SSM Parameter Store, e.g. /rarebit/prod: External Secrets reads only the parameters under it (ADR 0071)."
  type        = string

  validation {
    condition     = can(regex("^(/[a-z0-9-]+)+$", var.parameter_path))
    error_message = "parameter_path starts with a slash and has no trailing one, like /rarebit/prod."
  }
}

variable "shared_parameter_arns" {
  description = "Parameters outside parameter_path that External Secrets may read too, each by its exact ARN (no wildcard): ones no environment owns, like Alertmanager's destinations in _global (ADR 0110)."
  type        = list(string)
  default     = []

  validation {
    condition = alltrue([
      for a in var.shared_parameter_arns : can(regex("^arn:aws:ssm:[a-z0-9-]+:[0-9]{12}:parameter(/[a-z0-9-]+)+$", a))
    ])
    error_message = "Each is one parameter's ARN, arn:aws:ssm:<region>:<account>:parameter/<path>, with no wildcard."
  }
}

variable "postgres_namespace" {
  description = "The namespace of the CloudNativePG cluster whose pods write the backups."
  type        = string
  default     = "rarebit"
}

variable "postgres_cluster" {
  description = "The CloudNativePG cluster's name: CloudNativePG names its pods' service account after it (deploy/platform/postgres)."
  type        = string
  default     = "rarebit-pg"
}
