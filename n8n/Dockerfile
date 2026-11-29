# Druthion n8n image. Build from the repo root:
#   docker build -t druthion-n8n -f n8n/Dockerfile n8n/
#
# ⚠️ PIN THE VERSION. N8N_VERSION must match the runners sidecar (Dockerfile.runners) exactly:
#    the task broker refuses runners from a different release. Bump both together, after reading
#    https://github.com/n8n-io/n8n/releases and testing locally with `docker compose up --build`.
ARG N8N_VERSION=2.49.8
FROM docker.n8n.io/n8nio/n8n:${N8N_VERSION}

# ---------------------------------------------------------------------------------------------
# Hardened defaults. They live in the image so local runs and Cloud Run behave the same; the
# deployment (Terraform / docker-compose) only adds host, database and secrets.
# Every name below was checked against this release's @n8n/config schema.
# ---------------------------------------------------------------------------------------------

# --- Logging: structured JSON on stdout -> Cloud Logging (jsonPayload.*) ---
ENV N8N_LOG_OUTPUT=console \
    N8N_LOG_FORMAT=json \
    N8N_LOG_LEVEL=info

# --- Metrics: Prometheus endpoint on /metrics (scraped by the GMP sidecar; never public) ---
ENV N8N_METRICS=true \
    N8N_METRICS_PREFIX=n8n_ \
    N8N_METRICS_INCLUDE_DEFAULT_METRICS=true \
    N8N_METRICS_INCLUDE_WORKFLOW_ID_LABEL=true \
    N8N_METRICS_INCLUDE_NODE_TYPE_LABEL=true \
    N8N_METRICS_INCLUDE_MESSAGE_EVENT_BUS_METRICS=true \
    N8N_METRICS_INCLUDE_API_ENDPOINTS=true \
    N8N_METRICS_INCLUDE_API_STATUS_CODE_LABEL=true \
    N8N_METRICS_INCLUDE_CACHE_METRICS=true \
    N8N_METRICS_INCLUDE_WORKFLOW_STATISTICS=true \
    N8N_METRICS_INCLUDE_WEBHOOK_METRICS=true \
    N8N_METRICS_INCLUDE_SSRF_METRICS=true \
    N8N_METRICS_INCLUDE_DB_POOL_METRICS=true

# --- Session & cookies ---
ENV N8N_SECURE_COOKIE=true \
    N8N_SAMESITE_COOKIE=lax \
    N8N_USER_MANAGEMENT_JWT_DURATION_HOURS=12 \
    N8N_PASSWORD_MIN_LENGTH=14 \
    N8N_MFA_ENABLED=true \
    N8N_SECURITY_POLICY_MANAGED_BY_ENV=true \
    N8N_MFA_ENFORCED_ENABLED=true

# --- Outbound requests from workflows (SSRF). Blocks private ranges and the GCP metadata server
#     (169.254.169.254 / metadata.google.internal), which would otherwise hand out the service
#     account's access token to any HTTP Request node. ---
#     The list is literal (n8n's built-ins as of 2.49 + 100.64.0.0/10) so it never changes under us.
ENV N8N_SSRF_PROTECTION_ENABLED=true \
    N8N_SSRF_BLOCKED_IP_RANGES=10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,127.0.0.0/8,::1/128,169.254.0.0/16,fe80::/10,fc00::/7,fd00::/8,0.0.0.0/8,192.0.0.0/24,192.0.2.0/24,198.18.0.0/15,198.51.100.0/24,203.0.113.0/24,100.64.0.0/10 \
    N8N_SSRF_BLOCKED_HOSTNAMES=metadata.google.internal,metadata

# --- What workflow code may touch ---
#   * Code nodes cannot read process.env (secrets live there).
#   * File nodes are confined to ~/.n8n-files and can never read n8n's own files.
#   * No shell, no local-file trigger, no npm community packages (arbitrary code).
ENV N8N_BLOCK_ENV_ACCESS_IN_NODE=true \
    N8N_RESTRICT_FILE_ACCESS_TO=/home/node/.n8n-files \
    N8N_BLOCK_FILE_ACCESS_TO_N8N_FILES=true \
    N8N_ENFORCE_SETTINGS_FILE_PERMISSIONS=true \
    N8N_GIT_NODE_DISABLE_BARE_REPOS=true \
    N8N_COMMUNITY_PACKAGES_ENABLED=false \
    N8N_UNVERIFIED_PACKAGES_ENABLED=false \
    N8N_COMPRESSION_NODE_MAX_DECOMPRESSED_SIZE_BYTES=268435456 \
    N8N_COMPRESSION_NODE_MAX_ZIP_ENTRIES=1000 \
    NODES_EXCLUDE='["n8n-nodes-base.executeCommand","n8n-nodes-base.localFileTrigger"]'

# --- Code nodes run in the separate runners container (Dockerfile.runners), not in this process ---
ENV N8N_RUNNERS_MODE=external \
    N8N_RUNNERS_BROKER_LISTEN_ADDRESS=127.0.0.1 \
    N8N_RUNNERS_BROKER_PORT=5679 \
    N8N_RUNNERS_TASK_TIMEOUT=300

# --- Reduce attack surface and outbound chatter ---
#   Public REST API is off; turn it on deliberately (and behind IAP) if a workflow-as-code tool needs it.
ENV N8N_PUBLIC_API_DISABLED=true \
    N8N_PUBLIC_API_SWAGGERUI_DISABLED=true \
    N8N_DIAGNOSTICS_ENABLED=false \
    N8N_VERSION_NOTIFICATIONS_ENABLED=false \
    N8N_PERSONALIZATION_ENABLED=false \
    N8N_HIRING_BANNER_ENABLED=false

# --- Data retention: execution data (which holds payloads) is pruned after 14 days ---
ENV EXECUTIONS_DATA_PRUNE=true \
    EXECUTIONS_DATA_MAX_AGE=336 \
    EXECUTIONS_DATA_PRUNE_MAX_COUNT=10000 \
    EXECUTIONS_TIMEOUT=3600 \
    EXECUTIONS_TIMEOUT_MAX=3600

# --- Runtime ---
#   Cloud Run gives 10 s between SIGTERM and SIGKILL.
ENV N8N_PORT=5678 \
    N8N_LISTEN_ADDRESS=0.0.0.0 \
    N8N_GRACEFUL_SHUTDOWN_TIMEOUT=8 \
    GENERIC_TIMEZONE=UTC \
    DB_TYPE=postgresdb

EXPOSE 5678
# The base image already runs as the unprivileged `node` user with tini as PID 1; keep it that way.
USER node
