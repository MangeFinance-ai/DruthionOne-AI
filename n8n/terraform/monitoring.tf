# Metrics -> Google Cloud Managed Service for Prometheus (scraped by the collector sidecar).
# Metric names below were checked against n8n 2.49.8's /metrics output.
locals {
  sql_database_id = "${var.project_id}:${google_sql_database_instance.n8n.name}"

  prom_alerts = {
    workflow_failures = {
      name     = "n8n: workflow executions failing"
      query    = "sum(increase(n8n_workflow_failed_total[10m])) > 0"
      duration = "0s"
      doc      = "At least one production workflow execution failed in the last 10 minutes. Open n8n → Executions, filter by Error. `workflow_id` label identifies the workflow."
    }
    login_failures = {
      name     = "n8n: repeated failed logins"
      query    = "sum(increase(n8n_audit_user_login_failed_total[10m])) > 10"
      duration = "0s"
      doc      = "More than 10 failed n8n logins in 10 minutes behind IAP. Someone with IAP access is guessing passwords — check IAP audit logs for the identity."
    }
    ssrf_blocked = {
      name     = "n8n: SSRF protection blocked a request"
      query    = "sum(increase(n8n_ssrf_blocked_checks_total[10m])) > 0"
      duration = "0s"
      doc      = "A workflow tried to reach a private/metadata address and was blocked. Find the workflow in the logs; it is either misconfigured or abusive."
    }
    metrics_absent = {
      name     = "n8n: no metrics (n8n or collector down)"
      query    = "absent(n8n_version_info)"
      duration = "600s"
      doc      = "No n8n metrics for 10 minutes: the instance is down, crash-looping, or the collector sidecar is failing. Check Cloud Run revision logs."
    }
    memory_high = {
      name     = "n8n: memory near limit"
      query    = "max(n8n_process_resident_memory_bytes) > 1.7e9"
      duration = "600s"
      doc      = "n8n RSS above 1.7 GB of its 2 GiB limit for 10 minutes. Large payloads or a leak; raise the limit in cloudrun.tf or move big binaries out of workflows."
    }
    http_5xx = {
      name     = "n8n: Cloud Run 5xx responses"
      query    = "sum(rate(run_googleapis_com:request_count{monitored_resource=\"cloud_run_revision\",service_name=\"${var.name}\",response_code_class=\"5xx\"}[5m])) > 0.1"
      duration = "300s"
      doc      = "n8n is returning server errors. Webhook workflows that throw also return 500 — check Executions first, then revision logs."
    }
    db_disk = {
      name     = "n8n: Cloud SQL disk > 85%"
      query    = "max(cloudsql_googleapis_com:database_disk_utilization{monitored_resource=\"cloudsql_database\",database_id=\"${local.sql_database_id}\"}) > 0.85"
      duration = "600s"
      doc      = "Database disk is filling (auto-resize is on, but check execution-data pruning: EXECUTIONS_DATA_MAX_AGE in the Dockerfile)."
    }
    db_cpu = {
      name     = "n8n: Cloud SQL CPU > 85%"
      query    = "avg(cloudsql_googleapis_com:database_cpu_utilization{monitored_resource=\"cloudsql_database\",database_id=\"${local.sql_database_id}\"}) > 0.85"
      duration = "900s"
      doc      = "Database CPU sustained above 85%. Check Query Insights; consider a larger db_tier."
    }
    error_logs = {
      name     = "n8n: error log spike"
      query    = "sum(increase(logging_googleapis_com:user_${replace(google_logging_metric.n8n_errors.name, "-", "_")}[10m])) > 20"
      duration = "0s"
      doc      = "More than 20 error-level n8n log lines in 10 minutes. Logs Explorer: resource.labels.service_name=\"${var.name}\" jsonPayload.level=\"error\"."
    }
  }
}

resource "google_monitoring_notification_channel" "email" {
  display_name = "n8n alerts"
  type         = "email"
  labels = {
    email_address = var.alert_email
  }
  depends_on = [google_project_service.apis]
}

resource "google_monitoring_alert_policy" "prom" {
  for_each     = local.prom_alerts
  display_name = each.value.name
  combiner     = "OR"
  severity     = contains(["metrics_absent", "http_5xx", "ssrf_blocked"], each.key) ? "CRITICAL" : "WARNING"

  conditions {
    display_name = each.value.name
    condition_prometheus_query_language {
      query               = each.value.query
      duration            = each.value.duration
      evaluation_interval = "60s"
    }
  }

  documentation {
    content   = each.value.doc
    mime_type = "text/markdown"
  }

  notification_channels = [google_monitoring_notification_channel.email.id]
  alert_strategy {
    auto_close = "1800s"
  }
  user_labels = local.labels
}

# ---------------------------------------------------------------- uptime (from outside, through the LB)
resource "google_monitoring_uptime_check_config" "healthz" {
  display_name = "${var.name} /healthz"
  timeout      = "10s"
  period       = "60s"

  http_check {
    path         = "/healthz"
    port         = 443
    use_ssl      = true
    validate_ssl = true
    accepted_response_status_codes {
      status_class = "STATUS_CLASS_2XX"
    }
  }

  monitored_resource {
    type = "uptime_url"
    labels = {
      project_id = var.project_id
      host       = var.domain
    }
  }

  content_matchers {
    content = "\"status\":\"ok\""
    matcher = "CONTAINS_STRING"
  }
  depends_on = [google_project_service.apis]
}

resource "google_monitoring_alert_policy" "uptime" {
  display_name = "n8n: uptime check failing"
  combiner     = "OR"
  severity     = "CRITICAL"

  conditions {
    display_name = "/healthz failing from 2+ regions"
    condition_threshold {
      filter          = "metric.type=\"monitoring.googleapis.com/uptime_check/check_passed\" AND metric.label.check_id=\"${google_monitoring_uptime_check_config.healthz.uptime_check_id}\" AND resource.type=\"uptime_url\""
      comparison      = "COMPARISON_GT"
      threshold_value = 1
      duration        = "300s"
      aggregations {
        alignment_period     = "300s"
        per_series_aligner   = "ALIGN_NEXT_OLDER"
        cross_series_reducer = "REDUCE_COUNT_FALSE"
        group_by_fields      = ["resource.label.host"]
      }
      trigger {
        count = 1
      }
    }
  }

  documentation {
    content   = "https://${var.domain}/healthz is failing from multiple regions. Check the Cloud Run service, the load balancer certificate, and DNS."
    mime_type = "text/markdown"
  }
  notification_channels = [google_monitoring_notification_channel.email.id]
  user_labels           = local.labels
}
