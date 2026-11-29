# Cloud SQL for PostgreSQL 17 (n8n 2.x warns on 16).
# Access: only through the Cloud SQL connector (IAM-authorised, TLS). The instance has a public IP
# for the connector, but no authorised networks and TRUSTED_CLIENT_CERTIFICATE_REQUIRED, so a direct
# TCP connection from anywhere is refused.
resource "google_sql_database_instance" "n8n" {
  name                = "${var.name}-pg"
  database_version    = "POSTGRES_17"
  region              = var.region
  deletion_protection = var.db_deletion_protection

  settings {
    edition                     = "ENTERPRISE"
    tier                        = var.db_tier
    availability_type           = var.db_availability_type
    disk_type                   = "PD_SSD"
    disk_size                   = 20
    disk_autoresize             = true
    deletion_protection_enabled = var.db_deletion_protection
    user_labels                 = local.labels

    ip_configuration {
      ipv4_enabled = true
      ssl_mode     = "TRUSTED_CLIENT_CERTIFICATE_REQUIRED"
      # no authorized_networks — by design
    }

    backup_configuration {
      enabled                        = true
      point_in_time_recovery_enabled = true
      start_time                     = "03:00"
      transaction_log_retention_days = 7
      backup_retention_settings {
        retained_backups = 30
      }
    }

    maintenance_window {
      day          = 7 # Sunday
      hour         = 4
      update_track = "stable"
    }

    insights_config {
      query_insights_enabled  = true
      record_application_tags = false
      record_client_address   = false
    }

    database_flags {
      name  = "log_connections"
      value = "on"
    }
    database_flags {
      name  = "log_disconnections"
      value = "on"
    }
    database_flags {
      name  = "log_min_duration_statement"
      value = "5000" # log statements slower than 5 s
    }
  }

  depends_on = [google_project_service.apis]
}

resource "google_sql_database" "n8n" {
  name     = "n8n"
  instance = google_sql_database_instance.n8n.name
}

# Created without a password on purpose: bootstrap-secrets.sh sets it from Secret Manager with
# `gcloud sql users set-password`, so the password never enters Terraform state.
resource "google_sql_user" "n8n" {
  name     = "n8n"
  instance = google_sql_database_instance.n8n.name
}
