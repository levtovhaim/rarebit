variable "cluster_name" {
  description = "The EKS cluster to bootstrap (infra/modules/eks)."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,30}$", var.cluster_name))
    error_message = "cluster_name is 3-31 lowercase letters, digits and dashes."
  }
}

variable "env" {
  description = "The environment's name: the cluster Secret's rarebit/env label, which picks deploy/envs/<env>/ (ADR 0051)."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?$", var.env))
    error_message = "env is a folder name under deploy/envs: lowercase letters, digits and dashes."
  }
}

variable "revision" {
  description = "The git branch Argo CD deploys: main for prod; another branch only to try a change before it merges (docs/runbooks/eks.md)."
  type        = string
  default     = "main"

  validation {
    condition     = can(regex("^[A-Za-z0-9._/-]+$", var.revision)) && !startswith(var.revision, "-")
    error_message = "revision is a branch name."
  }
}

variable "image_registry" {
  description = "Where the cluster pulls our images from, without a login: a registry and its owner, e.g. ghcr.io/levtovhaim for ghcr.io/levtovhaim/rarebit/<service> (ADR 0185). The shared chart accepts only the registries it names (deploy/charts/service)."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9.-]+[.][a-z]+(/[a-z0-9-]+)*$", var.image_registry))
    error_message = "image_registry is a registry's host, with its owner if it has one: no scheme, no trailing slash."
  }
}

variable "argocd_chart" {
  description = "The Argo CD chart: its Helm repository, name and exact version (deploy/argocd/chart.yaml, the same one kind installs)."
  type = object({
    repository = string
    name       = string
    version    = string
  })

  validation {
    condition     = can(regex("^https://", var.argocd_chart.repository)) && can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", var.argocd_chart.version))
    error_message = "argocd_chart comes from an https repository, at an exact version."
  }
}

variable "argocd_values" {
  description = "Argo CD's values, as YAML (deploy/argocd/values.yaml)."
  type        = string
}

variable "root_manifests" {
  description = "The root project and Application, as YAML documents (deploy/argocd/root.yaml). Its Application's targetRevision is set to revision."
  type        = string

  validation {
    condition = length([
      for d in split("\n---\n", var.root_manifests) : 1
      if trimspace(replace(d, "/(?m)^#.*$/", "")) != "" && try(yamldecode(d).kind == "Application", false)
    ]) == 1
    error_message = "root_manifests holds exactly one Application, the root."
  }
}

variable "backup_bucket" {
  description = "The bucket Postgres's backups go to (infra/modules/backup-bucket)."
  type        = string
}

variable "backup_prefix" {
  description = "This environment's folder in the backup bucket, e.g. prod (the Postgres role may use only this one, infra/modules/eks)."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9-]+$", var.backup_prefix))
    error_message = "backup_prefix is one folder name."
  }
}

variable "restore_from" {
  description = "Which backup generation a new Postgres cluster restores from: empty for the newest with a base backup, none to start empty, or a generation's name (pg-<14 digits>) to choose one (docs/runbooks/eks.md). Used only when the cluster is created."
  type        = string
  default     = ""

  validation {
    condition     = var.restore_from == "" || var.restore_from == "none" || can(regex("^pg-[0-9]{14}$", var.restore_from))
    error_message = "restore_from is empty, none, or a generation's name like pg-20261130153000."
  }
}

variable "parameter_path" {
  description = "This environment's path in SSM Parameter Store, e.g. /rarebit/prod (External Secrets' role reads only under it, infra/modules/eks)."
  type        = string

  validation {
    condition     = can(regex("^(/[a-z0-9-]+)+$", var.parameter_path))
    error_message = "parameter_path starts with a slash and has no trailing one, like /rarebit/prod."
  }
}

variable "generated_secrets" {
  description = "The parameters to create under parameter_path, each a random 32-character password (deploy/platform/external-secrets-config reads them)."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for s in var.generated_secrets : can(regex("^[a-z0-9-]+$", s))])
    error_message = "Each name is lowercase letters, digits and dashes."
  }
}

variable "domain" {
  description = "The domain players open the game at (ADR 0125), from infra/live/_global/shared.hcl. Written on the cluster Secret as rarebit/domain, which the services' Ingresses take as their host, once its certificate (the _global/dns unit's) is issued. Empty: no domain, and the game is on the load balancer's own address over HTTP."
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
