# Logging
#   * n8n writes JSON to stdout (N8N_LOG_FORMAT=json) -> Cloud Logging jsonPayload.{level,message,metadata}.
#   * Load balancer request logs (incl. Cloud Armor decisions) at 100 % sampling (loadbalancer.tf).
#   * Data Access audit logs for IAP (who opened the editor) and Secret Manager (who read a secret).
#   * Everything above is copied to a dedicated log bucket with long retention.

# Error-level n8n log lines, as a metric (alerted on in monitoring.tf).
resource "google_logging_metric" "n8n_errors" {
  name   = "${var.name}-error-logs"
  filter = "resource.type=\"cloud_run_revision\" AND resource.labels.service_name=\"${var.name}\" AND jsonPayload.level=\"error\""
  metric_descriptor {
    metric_kind = "DELTA"
    value_type  = "INT64"
    unit        = "1"
  }
}

# ⚠️ Audit configs are authoritative per service for the whole project. If something else in this
#    project already manages audit config for these two services, merge it there instead.
resource "google_project_iam_audit_config" "iap" {
  project = var.project_id
  service = "iap.googleapis.com"
  audit_log_config {
    log_type = "DATA_READ"
  }
  audit_log_config {
    log_type = "ADMIN_READ"
  }
}

resource "google_project_iam_audit_config" "secretmanager" {
  project = var.project_id
  service = "secretmanager.googleapis.com"
  audit_log_config {
    log_type = "DATA_READ"
  }
  audit_log_config {
    log_type = "ADMIN_READ"
  }
}

resource "google_logging_project_bucket_config" "n8n" {
  project        = var.project_id
  location       = "global"
  bucket_id      = var.name
  retention_days = var.log_retention_days
  description    = "n8n application, load balancer, Cloud SQL, IAP and Secret Manager audit logs"
}

resource "google_logging_project_sink" "n8n" {
  name                   = "${var.name}-logs"
  destination            = "logging.googleapis.com/${google_logging_project_bucket_config.n8n.id}"
  unique_writer_identity = true
  filter = join(" OR ", [
    "(resource.type=\"cloud_run_revision\" AND resource.labels.service_name=\"${var.name}\")",
    "(resource.type=\"http_load_balancer\" AND resource.labels.backend_service_name=~\"^${var.name}-\")",
    "(resource.type=\"cloudsql_database\" AND resource.labels.database_id=\"${var.project_id}:${google_sql_database_instance.n8n.name}\")",
    "(protoPayload.serviceName=\"iap.googleapis.com\")",
    "(protoPayload.serviceName=\"secretmanager.googleapis.com\" AND protoPayload.resourceName:\"${var.name}-\")",
  ])
}
