terraform {
  required_version = ">= 1.6"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 6.20, < 8.0"
    }
  }

  # State holds resource metadata (no secret values: every secret is written out of band by
  # deploy/bootstrap-secrets.sh). Keep it in a versioned, access-restricted GCS bucket:
  #   terraform init -backend-config=backend.hcl     (see backend.hcl.example)
  backend "gcs" {}
}

provider "google" {
  project = var.project_id
  region  = var.region
}
