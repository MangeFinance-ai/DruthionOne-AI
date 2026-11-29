# n8n on Cloud Run: three containers sharing one instance (and localhost):
#   n8n        – ingress container, editor + webhooks + task broker (127.0.0.1:5679)
#   runners    – Code-node sandbox; holds only the runners token, never n8n's secrets
#   collector  – Google Cloud Managed Service for Prometheus sidecar, scrapes 127.0.0.1:5678/metrics
#
# ⚠️ EXACTLY ONE INSTANCE. n8n in "regular" mode runs schedules and polling triggers in-process;
#    a second instance would fire every schedule twice. Scaling out means queue mode (Redis + workers).
locals {
  secret_env = {
    N8N_ENCRYPTION_KEY               = google_secret_manager_secret.n8n["encryption_key"].secret_id
    N8N_USER_MANAGEMENT_JWT_SECRET   = google_secret_manager_secret.n8n["jwt_secret"].secret_id
    N8N_RUNNERS_AUTH_TOKEN           = google_secret_manager_secret.n8n["runners_auth_token"].secret_id
    DB_POSTGRESDB_PASSWORD           = google_secret_manager_secret.n8n["db_password"].secret_id
    N8N_INSTANCE_OWNER_PASSWORD_HASH = google_secret_manager_secret.n8n["owner_password_hash"].secret_id
  }

  # Hardened defaults (logging, metrics, SSRF, sandboxing, cookies…) are baked into the image —
  # see n8n/Dockerfile. These are the deployment-specific values only.
  plain_env = {
    N8N_HOST            = var.domain
    N8N_PROTOCOL        = "https"
    N8N_EDITOR_BASE_URL = local.base_url
    N8N_WEBHOOK_URL     = local.base_url
    GENERIC_TIMEZONE    = var.timezone
    # Client -> Google LB -> Cloud Run: the LB appends "<client-ip>,<lb-ip>" to X-Forwarded-For.
    # 2 hops makes req.ip the real client (used by n8n's login rate limiting) and ignores any
    # X-Forwarded-For value the client sent itself.
    N8N_PROXY_HOPS = "2"

    DB_POSTGRESDB_HOST     = "/cloudsql/${google_sql_database_instance.n8n.connection_name}"
    DB_POSTGRESDB_PORT     = "5432"
    DB_POSTGRESDB_DATABASE = google_sql_database.n8n.name
    DB_POSTGRESDB_USER     = google_sql_user.n8n.name

    # Owner account is provisioned from env, so nobody can claim it on the setup screen.
    N8N_INSTANCE_OWNER_MANAGED_BY_ENV = "true"
    N8N_INSTANCE_OWNER_EMAIL          = var.owner_email
  }
}

resource "google_cloud_run_v2_service" "n8n" {
  name                = var.name
  location            = var.region
  labels              = local.labels
  deletion_protection = true

  # Reachable only through the HTTPS load balancer (IAP + Cloud Armor); the *.run.app URL refuses
  # internet traffic. Invoker IAM is off because the LB forwards unauthenticated webhook calls;
  # IAP (editor) and n8n's own auth (webhook credentials) do the authentication instead.
  ingress              = "INGRESS_TRAFFIC_INTERNAL_LOAD_BALANCER"
  invoker_iam_disabled = true

  template {
    service_account                  = google_service_account.n8n.email
    execution_environment            = "EXECUTION_ENVIRONMENT_GEN2"
    timeout                          = "3600s"
    max_instance_request_concurrency = 80
    labels                           = local.labels

    scaling {
      min_instance_count = 1
      max_instance_count = 1
    }

    volumes {
      name = "cloudsql"
      cloud_sql_instance {
        instances = [google_sql_database_instance.n8n.connection_name]
      }
    }

    volumes {
      name = "gmp-config"
      secret {
        secret = google_secret_manager_secret.gmp_config.secret_id
        items {
          version = "latest"
          path    = "config.yaml"
        }
      }
    }

    # ---------------------------------------------------------------- n8n (ingress)
    containers {
      name  = "n8n"
      image = local.n8n_image

      ports {
        name           = "http1"
        container_port = 5678
      }

      resources {
        limits = {
          cpu    = "1"
          memory = "2Gi"
        }
        cpu_idle          = false # CPU always allocated: schedules and timers run between requests
        startup_cpu_boost = true
      }

      dynamic "env" {
        for_each = local.plain_env
        content {
          name  = env.key
          value = env.value
        }
      }

      dynamic "env" {
        for_each = local.secret_env
        content {
          name = env.key
          value_source {
            secret_key_ref {
              secret  = env.value
              version = "latest"
            }
          }
        }
      }

      volume_mounts {
        name       = "cloudsql"
        mount_path = "/cloudsql"
      }

      # First start runs DB migrations; allow up to ~5 minutes.
      startup_probe {
        initial_delay_seconds = 10
        period_seconds        = 10
        timeout_seconds       = 5
        failure_threshold     = 30
        http_get {
          path = "/healthz"
          port = 5678
        }
      }

      liveness_probe {
        period_seconds    = 30
        timeout_seconds   = 5
        failure_threshold = 3
        http_get {
          path = "/healthz"
          port = 5678
        }
      }
    }

    # ---------------------------------------------------------------- runners (Code-node sandbox)
    containers {
      name       = "runners"
      image      = local.runners_image
      depends_on = ["n8n"]

      resources {
        limits = {
          cpu    = "0.5"
          memory = "512Mi"
        }
        cpu_idle = false
      }

      env {
        name = "N8N_RUNNERS_AUTH_TOKEN"
        value_source {
          secret_key_ref {
            secret  = google_secret_manager_secret.n8n["runners_auth_token"].secret_id
            version = "latest"
          }
        }
      }

      liveness_probe {
        period_seconds    = 30
        timeout_seconds   = 5
        failure_threshold = 3
        http_get {
          path = "/healthz"
          port = 5680
        }
      }
    }

    # ---------------------------------------------------------------- Managed Prometheus collector
    containers {
      name       = "collector"
      image      = "us-docker.pkg.dev/cloud-ops-agents-artifacts/cloud-run-gmp-sidecar/cloud-run-gmp-sidecar:1.9.7"
      depends_on = ["n8n"]

      resources {
        limits = {
          cpu    = "0.5"
          memory = "512Mi"
        }
        cpu_idle = false
      }

      volume_mounts {
        name       = "gmp-config"
        mount_path = "/etc/rungmp"
      }
    }
  }

  traffic {
    type    = "TRAFFIC_TARGET_ALLOCATION_TYPE_LATEST"
    percent = 100
  }

  depends_on = [
    google_project_iam_member.n8n_runtime,
    google_secret_manager_secret_iam_member.n8n,
    google_secret_manager_secret_iam_member.gmp_config,
    google_secret_manager_secret_version.gmp_config,
    google_artifact_registry_repository_iam_member.n8n_pull,
  ]
}
