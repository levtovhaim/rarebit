output "name_servers" {
  description = "The example zone's name servers."
  value       = module.dns.name_servers
}
