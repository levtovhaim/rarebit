variable "cluster_name" {
  description = "A running EKS cluster whose API you can reach (infra/modules/eks/examples/basic)."
  type        = string
}

variable "backup_bucket" {
  description = "A bucket for Postgres's backups (infra/modules/backup-bucket/examples/basic)."
  type        = string
}
