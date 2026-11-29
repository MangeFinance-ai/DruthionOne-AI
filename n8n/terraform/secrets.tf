# Secret *containers* only. Values are written by deploy/bootstrap-secrets.sh so that they never
# appear in Terraform state or plan output. The runtime service account gets access to these
# secrets individually (no project-wide secretAccessor).
locals {
  secrets = {
    encryption_key      = "${var.name}-encryption-key"      # encrypts every stored credential — BACK IT UP
    jwt_secret          = "${var.name}-jwt-secret"          # signs editor sessions
    runners_auth_token  = "${var.name}-runners-auth-token"  # n8n <-> runners sidecar
    db_password         = "${var.name}-db-password"         # Cloud SQL user `n8n`
    owner_password_hash = "${var.name}-owner-password-hash" # bcrypt hash; the plaintext is never stored
  }
}

resource "google_secret_manager_secret" "n8n" {
  for_each  = local.secrets
  secret_id = each.value
  labels    = local.labels

  replication {
    auto {}
  }

  depends_on = [google_project_service.apis]
}

resource "google_secret_manager_secret_iam_member" "n8n" {
  for_each  = google_secret_manager_secret.n8n
  secret_id = each.value.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.n8n.email}"
}

# Prometheus scrape config for the Managed Prometheus sidecar. Not sensitive: Terraform owns it.
resource "google_secret_manager_secret" "gmp_config" {
  secret_id = "${var.name}-gmp-config"
  labels    = local.labels
  replication {
    auto {}
  }
  depends_on = [google_project_service.apis]
}

resource "google_secret_manager_secret_version" "gmp_config" {
  secret      = google_secret_manager_secret.gmp_config.id
  secret_data = file("${path.module}/../deploy/rungmp-config.yaml")
}

resource "google_secret_manager_secret_iam_member" "gmp_config" {
  secret_id = google_secret_manager_secret.gmp_config.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.n8n.email}"
}
