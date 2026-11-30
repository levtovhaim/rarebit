output "postgres_generation" {
  description = "The backup generation this cluster's Postgres writes to (ADR 0073)."
  value       = local.generation
}

output "postgres_restored_from" {
  description = "The generation this cluster's Postgres restores from when it's created, or null for a new, empty one."
  value       = local.restore_from
}

output "parameters" {
  description = "The SSM parameters made for the cluster, by name (values are never in state)."
  value       = [for p in aws_ssm_parameter.this : p.name]
}
