# Cloud Armor (WAF + rate limiting) at the load balancer edge.
#
# The OWASP preconfigured rules run in PREVIEW (log only): n8n's editor posts workflow JSON that
# contains code and SQL, so enforcing them blindly breaks saving workflows. Review the
# `enforcedSecurityPolicy` / `previewSecurityPolicy` fields in the LB logs, add exclusions, then
# flip `preview = false` per rule.
locals {
  waf_rules = {
    1000 = "evaluatePreconfiguredWaf('sqli-v33-stable', {'sensitivity': 1})"
    1001 = "evaluatePreconfiguredWaf('xss-v33-stable', {'sensitivity': 1})"
    1002 = "evaluatePreconfiguredWaf('lfi-v33-stable', {'sensitivity': 1})"
    1003 = "evaluatePreconfiguredWaf('rce-v33-stable', {'sensitivity': 1})"
    1004 = "evaluatePreconfiguredWaf('scannerdetection-v33-stable', {'sensitivity': 1})"
    1005 = "evaluatePreconfiguredWaf('protocolattack-v33-stable', {'sensitivity': 1})"
  }
}

# ---------------------------------------------------------------- editor
resource "google_compute_security_policy" "editor" {
  name        = "${var.name}-editor"
  description = "n8n editor: deny /metrics, optional IP allow-list, per-IP rate ban, WAF (preview)"

  adaptive_protection_config {
    layer_7_ddos_defense_config {
      enable = true
    }
  }

  # The Prometheus endpoint is scraped inside the instance by the sidecar; never serve it publicly.
  rule {
    action      = "deny(404)"
    priority    = 100
    description = "Never expose /metrics"
    match {
      expr {
        expression = "request.path.startsWith('/metrics')"
      }
    }
  }

  dynamic "rule" {
    for_each = length(var.editor_allowed_ip_ranges) > 0 ? [1] : []
    content {
      action      = "deny(403)"
      priority    = 200
      description = "Editor only from allowed IP ranges"
      match {
        expr {
          expression = "!(${join(" || ", [for r in var.editor_allowed_ip_ranges : "inIpRange(origin.ip, '${r}')"])})"
        }
      }
    }
  }

  rule {
    action      = "rate_based_ban"
    priority    = 500
    description = "Per-IP rate limit with 10-minute ban"
    match {
      versioned_expr = "SRC_IPS_V1"
      config {
        src_ip_ranges = ["*"]
      }
    }
    rate_limit_options {
      conform_action   = "allow"
      exceed_action    = "deny(429)"
      enforce_on_key   = "IP"
      ban_duration_sec = 600
      rate_limit_threshold {
        count        = var.editor_rate_limit_per_minute
        interval_sec = 60
      }
    }
  }

  dynamic "rule" {
    for_each = local.waf_rules
    content {
      action   = "deny(403)"
      priority = rule.key
      preview  = true
      match {
        expr {
          expression = rule.value
        }
      }
    }
  }

  rule {
    action      = "allow"
    priority    = 2147483647
    description = "Default allow (IAP authenticates after Cloud Armor)"
    match {
      versioned_expr = "SRC_IPS_V1"
      config {
        src_ip_ranges = ["*"]
      }
    }
  }
}

# ---------------------------------------------------------------- public webhooks
resource "google_compute_security_policy" "webhooks" {
  name        = "${var.name}-webhooks"
  description = "n8n public webhooks: per-IP throttle, WAF (preview)"

  adaptive_protection_config {
    layer_7_ddos_defense_config {
      enable = true
    }
  }

  rule {
    action      = "throttle"
    priority    = 500
    description = "Per-IP webhook throttle"
    match {
      versioned_expr = "SRC_IPS_V1"
      config {
        src_ip_ranges = ["*"]
      }
    }
    rate_limit_options {
      conform_action = "allow"
      exceed_action  = "deny(429)"
      enforce_on_key = "IP"
      rate_limit_threshold {
        count        = var.webhook_rate_limit_per_minute
        interval_sec = 60
      }
    }
  }

  dynamic "rule" {
    for_each = local.waf_rules
    content {
      action   = "deny(403)"
      priority = rule.key
      preview  = true
      match {
        expr {
          expression = rule.value
        }
      }
    }
  }

  rule {
    action   = "allow"
    priority = 2147483647
    match {
      versioned_expr = "SRC_IPS_V1"
      config {
        src_ip_ranges = ["*"]
      }
    }
  }
}
