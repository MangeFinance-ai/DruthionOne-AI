locals {
  labels = {
    app        = "n8n"
    managed-by = "terraform"
  }

  registry      = "${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.n8n.repository_id}"
  n8n_image     = "${local.registry}/n8n:${var.image_tag}"
  runners_image = "${local.registry}/n8n-runners:${var.image_tag}"
  base_url      = "https://${var.domain}/"
}

data "google_project" "this" {}

# ---------------------------------------------------------------------------------------------
# APIs
# ---------------------------------------------------------------------------------------------
resource "google_project_service" "apis" {
  for_each = toset([
    "run.googleapis.com",
    "sqladmin.googleapis.com",
    "secretmanager.googleapis.com",
    "artifactregistry.googleapis.com",
    "containerscanning.googleapis.com", # vulnerability scanning of pushed images
    "cloudbuild.googleapis.com",
    "compute.googleapis.com",
    "iap.googleapis.com",
    "monitoring.googleapis.com",
    "logging.googleapis.com",
  ])
  service            = each.value
  disable_on_destroy = false
}

# ---------------------------------------------------------------------------------------------
# Runtime identity: one dedicated, least-privilege service account (never the default compute SA)
# ---------------------------------------------------------------------------------------------
resource "google_service_account" "n8n" {
  account_id   = "${var.name}-run"
  display_name = "n8n Cloud Run runtime"
  description  = "Runs the n8n service. Cloud SQL client, its own secrets, log + metric writer. Nothing else."
}

resource "google_project_iam_member" "n8n_runtime" {
  for_each = toset([
    "roles/cloudsql.client",
    "roles/logging.logWriter",
    "roles/monitoring.metricWriter",
  ])
  project = var.project_id
  role    = each.value
  member  = "serviceAccount:${google_service_account.n8n.email}"
}

# ---------------------------------------------------------------------------------------------
# Artifact Registry (images are scanned on push; old untagged images are cleaned up)
# ---------------------------------------------------------------------------------------------
resource "google_artifact_registry_repository" "n8n" {
  repository_id = var.name
  location      = var.region
  format        = "DOCKER"
  description   = "n8n and n8n-runners images"
  labels        = local.labels

  cleanup_policy_dry_run = false
  cleanup_policies {
    id     = "keep-recent"
    action = "KEEP"
    most_recent_versions {
      keep_count = 10
    }
  }
  cleanup_policies {
    id     = "delete-old"
    action = "DELETE"
    condition {
      older_than = "2592000s" # 30 days
    }
  }

  depends_on = [google_project_service.apis]
}

resource "google_artifact_registry_repository_iam_member" "n8n_pull" {
  repository = google_artifact_registry_repository.n8n.name
  location   = google_artifact_registry_repository.n8n.location
  role       = "roles/artifactregistry.reader"
  member     = "serviceAccount:${google_service_account.n8n.email}"
}
