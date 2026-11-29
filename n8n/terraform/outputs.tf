output "lb_ip" {
  description = "Create a DNS A record: <domain> -> this IP. The managed certificate provisions after DNS resolves (up to ~60 min)."
  value       = google_compute_global_address.n8n.address
}

output "url" {
  value = local.base_url
}

output "webhook_base_url" {
  value = "${local.base_url}webhook/"
}

output "cloud_run_service" {
  value = google_cloud_run_v2_service.n8n.name
}

output "sql_connection_name" {
  value = google_sql_database_instance.n8n.connection_name
}

output "artifact_registry" {
  value = local.registry
}

output "runtime_service_account" {
  value = google_service_account.n8n.email
}

output "log_bucket" {
  value = google_logging_project_bucket_config.n8n.id
}
