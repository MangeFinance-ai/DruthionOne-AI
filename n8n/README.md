# Druthion n8n (self-hosted, GCP)

Self-hosted [n8n](https://n8n.io) workflow automation on Cloud Run, behind a Google HTTPS load
balancer with IAP and Cloud Armor, on Cloud SQL Postgres, with Managed Prometheus metrics,
structured logs and alerting. Pinned to **n8n 2.49.8**.

```
                     ┌──────────── Global HTTPS LB (TLS 1.2+, managed cert, HTTP→HTTPS) ────────────┐
 browser ──────────▶ │  /* (editor, /rest, /webhook-test, /form)  → Cloud Armor → IAP (Google SSO) │
 3rd-party webhook ─▶ │  /webhook/*, /webhook-waiting/*, /healthz  → Cloud Armor (throttle)         │
                     │  /metrics                                  → 404 at the edge               │
                     └───────────────────────────────┬──────────────────────────────────────────────┘
                                                     ▼   ingress: internal + LB only
            ┌──────────────── Cloud Run instance (exactly 1, CPU always on) ────────────────┐
            │  n8n :5678 ──127.0.0.1:5679──▶ runners (Code-node sandbox, no n8n secrets)     │
            │      └── /metrics ◀── collector (Managed Prometheus sidecar)                   │
            └──────┬───────────────────────────────────────────────────────────────────────┘
                   │ /cloudsql unix socket (IAM-authorised connector, TLS)
                   ▼
             Cloud SQL Postgres 17 (no authorised networks, PITR, 30 backups)
   Secrets: Secret Manager (per-secret IAM)   Logs: Cloud Logging → dedicated bucket (365 d)
```

| Path | Purpose |
|---|---|
| `Dockerfile` | n8n image with **all hardened defaults** (logging, metrics, SSRF, sandbox, cookies, retention) |
| `Dockerfile.runners` | task-runner sidecar (Code node JS/Python), same version |
| `docker-compose.yml` | local run with Postgres + runners — **test data only** |
| `.env.example` | the three local secrets |
| `terraform/` | everything in GCP (see table below) |
| `deploy/deploy.sh` | one-command deploy / upgrade |
| `deploy/bootstrap-secrets.sh` | writes secret values out of band (never in Terraform state) |
| `deploy/cloudbuild.yaml` | builds and pushes both images |
| `deploy/rungmp-config.yaml` | Prometheus scrape config for the sidecar |

## Run locally
```sh
cd n8n && cp .env.example .env     # fill the three values with: openssl rand -hex 32
docker compose up --build
open http://localhost:5678         # first visit creates the local owner
curl -s localhost:5678/metrics | head
```

## Deploy to GCP
Prerequisites: `gcloud` authenticated with owner/editor on the project, `terraform >= 1.6`, `docker`,
and a Google Workspace / Cloud Identity org (IAP's Google-managed OAuth client only admits org identities).

```sh
cd n8n/terraform
cp terraform.tfvars.example terraform.tfvars   # domain, iap_members, owner_email, alert_email
cp backend.hcl.example backend.hcl             # GCS state bucket (create it once, see the file)
cd ../.. && git add -A n8n && git commit ...   # deploy.sh tags images with the commit SHA
n8n/deploy/deploy.sh
```
The script prompts once for the **n8n owner password** (only its bcrypt hash is stored).
Then create a DNS **A record** `domain → lb_ip`. The managed certificate goes ACTIVE once DNS resolves
(up to ~60 min); until then HTTPS fails.

**After the first deploy**
1. Back up the encryption key outside GCP (the script prints the command). Lose it and every stored
   credential is unrecoverable, even from a database backup.
2. Open `https://<domain>`, sign in with Google (IAP), then with the owner email/password, and turn on
   **MFA** for the owner (Settings → Personal).
3. Invite users (Settings → Users). They also need to be in `iap_members`.
4. Confirm the uptime check and the email notification channel in Cloud Monitoring.

**Upgrading n8n:** bump `N8N_VERSION` in *both* Dockerfiles, `docker compose up --build` locally,
read the release notes for breaking changes, commit, run `deploy.sh`. Cloud SQL takes the backup;
n8n runs DB migrations on start (the startup probe allows ~5 min).

## Security model

### Authentication (two layers)
| Layer | What | Enforced by |
|---|---|---|
| 1. IAP | Google sign-in for everything except public webhooks; only `iap_members`; Workspace 2-Step Verification applies | load balancer |
| 2. n8n login | email + password (min 14 chars), 12 h sessions, MFA available | n8n |
| Owner | created from Secret Manager (`N8N_INSTANCE_OWNER_*`), so nobody can claim it on the setup screen (verified: `/rest/owner/setup` → 400) | n8n |
| Webhooks | public by design. **Every production Webhook node must set Authentication = Header Auth / Basic / JWT**; Cloud Armor throttles per IP | you + Cloud Armor |

> Enforcing MFA for *all* users (`N8N_MFA_ENFORCED_ENABLED`) needs an n8n Enterprise licence; on the
> Community edition the flag is ignored. IAP plus Workspace 2SV is the enforced second factor here.
> SSO (SAML/OIDC) inside n8n is also Enterprise.

### Network
- Cloud Run ingress `internal-and-cloud-load-balancing`: the `*.run.app` URL refuses internet traffic.
- TLS 1.2+ (`MODERN`), HTTP→HTTPS redirect, `Secure`/`SameSite=Lax` session cookies.
- Cloud Armor: `/metrics` denied at the edge, per-IP rate limit (editor: ban 10 min; webhooks:
  throttle), Adaptive Protection, optional office/VPN IP allow-list (`editor_allowed_ip_ranges`).
  OWASP rules run in **preview** (log only) because the editor posts code-like JSON. Tune them from the
  LB logs, then set `preview = false`.
- Cloud SQL: reachable only through the IAM-authorised connector (`TRUSTED_CLIENT_CERTIFICATE_REQUIRED`,
  no authorised networks).

### What workflows can do (set in the `Dockerfile`, verified locally)
- **SSRF protection on**: HTTP Request & co. cannot reach private ranges, `169.254.169.254` /
  `metadata.google.internal` (which would leak the service-account token) or `100.64/10`.
- **Code nodes run in the `runners` sidecar**: no `process`, no `fetch`; the runner gets only an
  allow-list of env vars, never the encryption key or DB password.
- `$env` access blocked; file nodes confined to `~/.n8n-files`; *Execute Command* and *Local File
  Trigger* disabled; community / unverified npm packages disabled.
- Public REST API and Swagger off. Enable deliberately (`N8N_PUBLIC_API_DISABLED=false`) if you need it;
  it stays behind IAP.
- Telemetry, version checks and personalisation are off.

### Secrets and identity
- Values live only in Secret Manager. `bootstrap-secrets.sh` writes them, never overwrites them, and
  keeps them out of Terraform state. The runtime SA can read exactly these secrets.
- Dedicated runtime service account: `cloudsql.client`, `logging.logWriter`, `monitoring.metricWriter`,
  Artifact Registry read. No default compute SA, no Editor.
- Images are built from pinned versions, scanned on push (Artifact Analysis), and tagged with the git SHA.

### Data
- Execution data (which contains payloads) is pruned after **14 days** (`EXECUTIONS_DATA_MAX_AGE=336`).
- Cloud SQL: daily backups (30 kept), 7-day point-in-time recovery, deletion protection.

## Metrics
n8n exposes Prometheus metrics. The collector sidecar sends them to **Managed Service for Prometheus**
(query them in Metrics Explorer → PromQL). Useful series:

| Metric | Meaning |
|---|---|
| `n8n_workflow_failed_total` / `_success_total` / `_started_total` | executions, label `workflow_id` |
| `n8n_workflow_execution_duration_seconds` | histogram, labels `status`, `mode`, `workflow_id` |
| `n8n_webhook_request_duration_seconds` | per webhook path & status code |
| `n8n_node_started_total` / `_finished_total` | per node type |
| `n8n_audit_user_login_failed_total` / `_success_total` | n8n logins |
| `n8n_ssrf_blocked_checks_total` | blocked outbound requests |
| `n8n_db_pool_*`, `n8n_process_*`, `n8n_nodejs_*` | runtime health |

**Alerts** (email to `alert_email`): workflow failures, repeated failed logins, SSRF blocks, metrics
absent (instance or collector down), memory near limit, Cloud Run 5xx, Cloud SQL disk/CPU, error-log
spike, and an external uptime check on `/healthz`.

## Logging
- n8n logs JSON to stdout: Logs Explorer →
  `resource.labels.service_name="druthion-n8n" jsonPayload.level="error"`.
  (n8n writes `level`, not `severity`, so the Severity column shows *Default*; filter on `jsonPayload.level`.)
- LB request logs at 100 %, including Cloud Armor decisions.
- Data Access audit logs: **IAP** (who opened the editor) and **Secret Manager** (who read a secret).
- All of the above are copied to the `druthion-n8n` log bucket with 365-day retention.
- n8n's own audit-event streaming is Enterprise. Run `n8n audit` (Settings → Security audit) periodically.

## Building workflows
- Use **credentials** for every secret (encrypted with the encryption key). Never paste keys into
  node parameters or Code nodes.
- Production webhook URL: `https://<domain>/webhook/<path>`. Test URLs (`/webhook-test/…`) are
  behind IAP and only work while the editor is listening.
- Add an **Error Trigger** workflow (e.g. post to Slack) for failures you want routed to a person,
  on top of the metric alert.
- Calling internal Druthion services (e.g. the LiteLLM gateway, internal ingress) needs Direct VPC
  egress on this service. It is not configured yet.

## Limits and known caveats
- **One instance only** (regular mode). A second instance would double-fire schedules. To scale out,
  switch to queue mode (Memorystore Redis + worker services).
- During a deploy, old and new revisions overlap for a few seconds.
- Forms (`/form/*`) are behind IAP, so they work for internal users only. To publish external forms,
  route `/form/*` and n8n's static assets to the public backend.
- `N8N_PROXY_HOPS=2` assumes the Google LB → Cloud Run hop pattern. If n8n's login rate limiting ever
  treats all users as one IP, revisit it.
- `google_project_iam_audit_config` is authoritative per service for the project. If audit config for
  IAP / Secret Manager is managed elsewhere, merge it there.
- Not live-verified on GCP: the Terraform passes `terraform validate` (google provider 7.46), and the
  image/settings were verified with `docker compose`. Expect to adjust details on the first `apply`.
