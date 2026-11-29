# Global external HTTPS load balancer in front of Cloud Run.
#
#   https://DOMAIN/webhook/*          ─┐  public (no IAP)   Cloud Armor: per-IP throttle, WAF (preview)
#   https://DOMAIN/webhook-waiting/*   │                    Each workflow's Webhook node must use auth
#   https://DOMAIN/healthz            ─┘                    (header / basic / JWT) — see README.
#
#   everything else (editor, /rest, /webhook-test, /form, /metrics…)
#                                      →  IAP (Google sign-in, iap_members only) + Cloud Armor
#                                         /metrics is denied at the edge entirely.
#
# TLS: Google-managed certificate, TLS 1.2+ (MODERN profile), HTTP → HTTPS redirect.

resource "google_compute_global_address" "n8n" {
  name       = "${var.name}-ip"
  depends_on = [google_project_service.apis]
}

resource "google_compute_managed_ssl_certificate" "n8n" {
  name = "${var.name}-cert"
  managed {
    domains = [var.domain]
  }
}

resource "google_compute_ssl_policy" "n8n" {
  name            = "${var.name}-tls"
  profile         = "MODERN"
  min_tls_version = "TLS_1_2"
}

resource "google_compute_region_network_endpoint_group" "n8n" {
  name                  = "${var.name}-neg"
  region                = var.region
  network_endpoint_type = "SERVERLESS"
  cloud_run {
    service = google_cloud_run_v2_service.n8n.name
  }
}

# ---------------------------------------------------------------- backend: editor (IAP)
resource "google_compute_backend_service" "editor" {
  name                  = "${var.name}-editor"
  load_balancing_scheme = "EXTERNAL_MANAGED"
  protocol              = "HTTPS"
  security_policy       = google_compute_security_policy.editor.id

  backend {
    group = google_compute_region_network_endpoint_group.n8n.id
  }

  # Google-managed OAuth client: only identities in your Google Workspace / Cloud Identity org.
  iap {
    enabled = true
  }

  log_config {
    enable      = true
    sample_rate = 1.0
  }
}

resource "google_iap_web_backend_service_iam_binding" "editor" {
  web_backend_service = google_compute_backend_service.editor.name
  role                = "roles/iap.httpsResourceAccessor"
  members             = var.iap_members
}

# ---------------------------------------------------------------- backend: public webhooks
resource "google_compute_backend_service" "webhooks" {
  name                  = "${var.name}-webhooks"
  load_balancing_scheme = "EXTERNAL_MANAGED"
  protocol              = "HTTPS"
  security_policy       = google_compute_security_policy.webhooks.id

  backend {
    group = google_compute_region_network_endpoint_group.n8n.id
  }

  log_config {
    enable      = true
    sample_rate = 1.0
  }
}

# ---------------------------------------------------------------- routing
resource "google_compute_url_map" "https" {
  name            = "${var.name}-https"
  default_service = google_compute_backend_service.editor.id

  host_rule {
    hosts        = [var.domain]
    path_matcher = "n8n"
  }

  path_matcher {
    name            = "n8n"
    default_service = google_compute_backend_service.editor.id

    path_rule {
      paths   = ["/webhook/*", "/webhook-waiting/*", "/healthz"]
      service = google_compute_backend_service.webhooks.id
    }
  }
}

resource "google_compute_target_https_proxy" "n8n" {
  name             = "${var.name}-https"
  url_map          = google_compute_url_map.https.id
  ssl_certificates = [google_compute_managed_ssl_certificate.n8n.id]
  ssl_policy       = google_compute_ssl_policy.n8n.id
}

resource "google_compute_global_forwarding_rule" "https" {
  name                  = "${var.name}-https"
  load_balancing_scheme = "EXTERNAL_MANAGED"
  ip_address            = google_compute_global_address.n8n.id
  port_range            = "443"
  target                = google_compute_target_https_proxy.n8n.id
}

# HTTP only ever redirects to HTTPS.
resource "google_compute_url_map" "http_redirect" {
  name = "${var.name}-http-redirect"
  default_url_redirect {
    https_redirect         = true
    redirect_response_code = "MOVED_PERMANENTLY_DEFAULT"
    strip_query            = false
  }
}

resource "google_compute_target_http_proxy" "n8n" {
  name    = "${var.name}-http"
  url_map = google_compute_url_map.http_redirect.id
}

resource "google_compute_global_forwarding_rule" "http" {
  name                  = "${var.name}-http"
  load_balancing_scheme = "EXTERNAL_MANAGED"
  ip_address            = google_compute_global_address.n8n.id
  port_range            = "80"
  target                = google_compute_target_http_proxy.n8n.id
}
