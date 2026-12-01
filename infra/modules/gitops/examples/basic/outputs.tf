output "postgres_generation" {
  description = "The backup generation the example cluster's Postgres would write to."
  value       = module.gitops.postgres_generation
}
