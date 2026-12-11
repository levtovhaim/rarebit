variable "github_repository" {
  description = "The GitHub repository, owner/name, whose workflow runs may take the roles."
  type        = string

  validation {
    condition     = can(regex("^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$", var.github_repository))
    error_message = "Use owner/name, e.g. levtovhaim/rarebit."
  }
}

variable "github_owner_id" {
  description = "The numeric ID of the repository's owner on GitHub (gh api repos/<owner>/<name> → .owner.id). GitHub's immutable subject puts it in the token's sub."
  type        = string

  validation {
    condition     = can(regex("^[0-9]+$", var.github_owner_id))
    error_message = "A GitHub owner ID is a number, e.g. 360220203."
  }
}

variable "github_repository_id" {
  description = "The numeric ID of the repository on GitHub (gh api repos/<owner>/<name> → .id). GitHub's immutable subject puts it in the token's sub."
  type        = string

  validation {
    condition     = can(regex("^[0-9]+$", var.github_repository_id))
    error_message = "A GitHub repository ID is a number, e.g. 1468801318."
  }
}

variable "account_id" {
  description = "The AWS account the roles and repositories are in, for the ARNs in the policies."
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "An AWS account ID is exactly 12 digits."
  }
}

variable "region" {
  description = "The region of the ECR repositories."
  type        = string

  validation {
    condition     = can(regex("^[a-z]{2}(-[a-z]+)+-[0-9]$", var.region))
    error_message = "Use an AWS region name, e.g. eu-central-1."
  }
}

variable "role_path" {
  description = "The IAM path for the roles, e.g. /ci/; repository policies match the roles by their ARN, which includes it."
  type        = string
  default     = "/ci/"

  validation {
    condition     = can(regex("^/([A-Za-z0-9_+=,.@-]+/)*$", var.role_path))
    error_message = "An IAM path starts and ends with /, e.g. /ci/."
  }
}

variable "roles" {
  description = "The role names: pr (pull request image builds), main (main image builds), tf_plan (pull request terraform plans), teardown (the nightly environment teardown)."
  type        = map(string)

  validation {
    condition     = toset(keys(var.roles)) == toset(["pr", "main", "tf_plan", "teardown"])
    error_message = "Name exactly four roles: pr, main, tf_plan and teardown."
  }
}

variable "teardown_github_environment" {
  description = "The GitHub environment whose jobs may take the teardown role. Its deployment rule (a repository setting) must admit main only."
  type        = string
  default     = "teardown"

  validation {
    condition     = can(regex("^[A-Za-z0-9_-]+$", var.teardown_github_environment))
    error_message = "A GitHub environment name: letters, digits, dashes and underscores."
  }
}

variable "teardown_env" {
  description = "The environment the teardown role takes down: the Env tag it may remove, and its units' state folder (infra/live/<env>)."
  type        = string
  default     = "prod"

  validation {
    condition     = can(regex("^[a-z0-9-]+$", var.teardown_env)) && var.teardown_env != "global"
    error_message = "teardown_env is an environment's name, and never global (ADR 0037)."
  }
}

variable "teardown_name" {
  description = "The name the environment's resources are called by (infra/live/<env>'s name input, e.g. rarebit-prod): the teardown role may remove only the IAM roles, policies and instance profiles named <name>-..., and Karpenter's instance profiles for the cluster of that name; in EKS, only that cluster and its node groups, add-ons, access entries and Pod Identity associations."
  type        = string
  default     = "rarebit-prod"

  validation {
    condition     = can(regex("^[a-z0-9]+(-[a-z0-9]+)*$", var.teardown_name)) && endswith(var.teardown_name, "-${var.teardown_env}")
    error_message = "teardown_name is the environment's name, <project>-<teardown_env> (e.g. rarebit-prod): lowercase letters, digits and dashes, no wildcard or slash."
  }
}

variable "main_repositories" {
  description = "Names of the ECR repositories for main images (rarebit/<service>): the main role may push to these."
  type        = list(string)

  validation {
    condition     = length(var.main_repositories) > 0
    error_message = "Name at least one main repository: an empty list makes a policy without a resource, which AWS refuses at apply."
  }
}

variable "pr_repositories" {
  description = "Names of the ECR repositories for PR images (rarebit/pr/<service>): the pr role may push to and delete from these."
  type        = list(string)

  validation {
    condition     = length(var.pr_repositories) > 0
    error_message = "Name at least one PR repository: an empty list makes a policy without a resource, which AWS refuses at apply."
  }

  validation {
    condition     = length(setintersection(var.pr_repositories, var.main_repositories)) == 0
    error_message = "A repository is either main or PR, never both: the pr role would get push and delete on a main repository."
  }
}

variable "private_state_prefixes" {
  description = "Unit paths (state keys under the bucket, e.g. _global/cost-alerts) whose state holds personal data: the tf_plan role may not read them."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for p in var.private_state_prefixes : can(regex("^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$", p))])
    error_message = "A unit path, no leading or trailing slash and no wildcard, e.g. _global/cost-alerts."
  }
}

variable "state_bucket" {
  description = "The Terraform state bucket: the tf_plan role may read its objects (each unit's state, except those in private_state_prefixes), and only those of public_content_buckets besides."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.state_bucket))
    error_message = "Use an S3 bucket name: 3-63 characters, lowercase letters, digits, dots and hyphens."
  }
}

variable "public_content_buckets" {
  description = "Buckets whose files anyone can read once served (the standby page's, ADR 0161): the tf_plan role may read their objects too, which a plan refreshes."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for b in var.public_content_buckets : can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", b)) && b != var.state_bucket])
    error_message = "Use S3 bucket names (no wildcard), never the state bucket's."
  }
}

variable "teardown_domain" {
  description = "The domain players open (ADR 0125): the teardown role may delete its A records, the record env.sh up writes to the load balancer, once the load balancer is gone (ADR 0161). Empty: no Route 53 rights."
  type        = string
  default     = ""

  validation {
    condition     = var.teardown_domain == "" || can(regex("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$", var.teardown_domain))
    error_message = "teardown_domain is a lowercase name like example.com (Route 53's normalized form: no trailing dot, no wildcard), or empty."
  }
}
