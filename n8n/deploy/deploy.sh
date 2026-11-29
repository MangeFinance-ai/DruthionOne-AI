#!/usr/bin/env bash
# One-command deploy / upgrade of n8n on GCP. Run from anywhere:
#   n8n/deploy/deploy.sh
# Reads n8n/terraform/terraform.tfvars and n8n/terraform/backend.hcl.
#
# Steps
#   1. terraform init
#   2. foundation apply (APIs, Artifact Registry, empty secrets, Cloud SQL) — first run only needs it,
#      re-running is a no-op
#   3. bootstrap-secrets.sh (secret values + DB password, never in Terraform state)
#   4. Cloud Build: n8n + runners images tagged with the git SHA
#   5. full terraform apply (Cloud Run, LB, IAP, Cloud Armor, monitoring, logging)
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
N8N_DIR="$(dirname "$HERE")"
TF_DIR="$N8N_DIR/terraform"

[ -f "$TF_DIR/terraform.tfvars" ] || { echo "Create $TF_DIR/terraform.tfvars from terraform.tfvars.example" >&2; exit 1; }
[ -f "$TF_DIR/backend.hcl" ]      || { echo "Create $TF_DIR/backend.hcl from backend.hcl.example" >&2; exit 1; }

tfvar() { sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"\(.*\)\".*/\1/p" "$TF_DIR/terraform.tfvars" | head -1; }
PROJECT="$(tfvar project_id)"
REGION="$(tfvar region)"; REGION="${REGION:-us-central1}"
NAME="$(tfvar name)";     NAME="${NAME:-druthion-n8n}"

# Image tag = git SHA of the deployed n8n/ folder. Refuse uncommitted changes so every running
# image maps to a commit (override with ALLOW_DIRTY=1 for experiments).
TAG="$(git -C "$N8N_DIR" rev-parse --short=12 HEAD)"
if ! git -C "$N8N_DIR" diff --quiet HEAD -- . ; then
  [ "${ALLOW_DIRTY:-0}" = 1 ] || { echo "n8n/ has uncommitted changes; commit first or set ALLOW_DIRTY=1" >&2; exit 1; }
  TAG="$TAG-dirty-$(date +%Y%m%d%H%M%S)"
fi
REGISTRY="$REGION-docker.pkg.dev/$PROJECT/$NAME"

echo "==> project=$PROJECT region=$REGION tag=$TAG"

cd "$TF_DIR"
terraform init -backend-config=backend.hcl -input=false

echo "==> [1/3] foundation: APIs, registry, secrets, database"
terraform apply -input=false -var "image_tag=$TAG" \
  -target=google_artifact_registry_repository.n8n \
  -target=google_secret_manager_secret.n8n \
  -target=google_sql_database.n8n \
  -target=google_sql_user.n8n

echo "==> [2/3] secret values"
"$HERE/bootstrap-secrets.sh" "$PROJECT" "$NAME"

echo "==> building images $REGISTRY/{n8n,n8n-runners}:$TAG"
gcloud builds submit "$N8N_DIR" --project "$PROJECT" --region "$REGION" \
  --config "$HERE/cloudbuild.yaml" \
  --substitutions "_REGISTRY=$REGISTRY,_TAG=$TAG"

echo "==> [3/3] full apply"
terraform apply -input=false -var "image_tag=$TAG"

echo
terraform output
echo "If this is the first deploy: point DNS for the domain at lb_ip; the certificate goes ACTIVE after DNS resolves."
