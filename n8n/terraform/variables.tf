variable "project_id" {
  description = "GCP project to deploy into."
  type        = string
}

variable "region" {
  description = "Region for Cloud Run, Cloud SQL and Artifact Registry."
  type        = string
  default     = "us-central1"
}

variable "name" {
  description = "Prefix for every resource name."
  type        = string
  default     = "druthion-n8n"
}

variable "domain" {
  description = "Public hostname for n8n, e.g. n8n.druthion.com. Point an A record at the `lb_ip` output."
  type        = string
}

variable "image_tag" {
  description = "Tag of the n8n and runners images in Artifact Registry (deploy.sh passes the git SHA)."
  type        = string
}

variable "iap_members" {
  description = "Who may open the n8n editor through IAP, e.g. [\"group:n8n-users@druthion.com\"]. Prefer a group."
  type        = list(string)

  validation {
    condition     = length(var.iap_members) > 0 && alltrue([for m in var.iap_members : !contains(["allUsers", "allAuthenticatedUsers"], m)])
    error_message = "iap_members must be a non-empty list of specific users/groups/domains (never allUsers or allAuthenticatedUsers)."
  }
}

variable "owner_email" {
  description = "Email of the n8n instance owner (created from env at start-up; the password hash comes from Secret Manager)."
  type        = string
}

variable "alert_email" {
  description = "Where Cloud Monitoring sends alerts."
  type        = string
}

variable "timezone" {
  description = "Default timezone for schedule triggers."
  type        = string
  default     = "UTC"
}

# --- Database ---
variable "db_tier" {
  description = "Cloud SQL machine type."
  type        = string
  default     = "db-custom-1-3840"
}

variable "db_availability_type" {
  description = "ZONAL or REGIONAL (HA failover replica, roughly double the cost)."
  type        = string
  default     = "ZONAL"
}

variable "db_deletion_protection" {
  description = "Block `terraform destroy` / replacement of the database."
  type        = bool
  default     = true
}

# --- Edge protection ---
variable "webhook_rate_limit_per_minute" {
  description = "Per-client-IP requests/minute allowed on public webhook paths before Cloud Armor returns 429."
  type        = number
  default     = 300
}

variable "editor_rate_limit_per_minute" {
  description = "Per-client-IP requests/minute on the editor before a 10-minute ban."
  type        = number
  default     = 1200
}

variable "editor_allowed_ip_ranges" {
  description = "Optional CIDR allow-list for the editor (office/VPN). Empty = any IP (IAP still required)."
  type        = list(string)
  default     = []
}

# --- Logging ---
variable "log_retention_days" {
  description = "Retention of the dedicated n8n log bucket (app, load balancer, IAP and Secret Manager audit logs)."
  type        = number
  default     = 365
}
