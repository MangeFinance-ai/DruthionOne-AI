#!/usr/bin/env bash
# Writes n8n's secret VALUES into Secret Manager (Terraform only creates the empty secrets), and
# sets the Cloud SQL user's password from its secret. Safe to re-run: an existing secret value is
# never overwritten (rotating the encryption key would make every stored credential unreadable).
#
#   n8n/deploy/bootstrap-secrets.sh PROJECT_ID [NAME_PREFIX]
#
# Needs: gcloud (authenticated), openssl, docker (to bcrypt-hash the owner password with n8n's own library).
set -euo pipefail

PROJECT="${1:?usage: bootstrap-secrets.sh PROJECT_ID [NAME_PREFIX]}"
NAME="${2:-druthion-n8n}"
N8N_IMAGE="docker.n8n.io/n8nio/n8n:$(sed -n 's/^ARG N8N_VERSION=//p' "$(dirname "$0")/../Dockerfile")"

has_version() {
  [ -n "$(gcloud secrets versions list "$1" --project "$PROJECT" --filter='state=ENABLED' --limit 1 --format='value(name)' 2>/dev/null)" ]
}

put_secret() { # name, value on stdin
  gcloud secrets versions add "$1" --project "$PROJECT" --data-file=- >/dev/null
  echo "  + $1: new version written"
}

random_secret() {
  local s="$NAME-$1"
  if has_version "$s"; then echo "  = $s: already set, left unchanged"; return; fi
  openssl rand -hex 32 | tr -d '\n' | put_secret "$s"
}

echo "Secrets in project $PROJECT:"
random_secret encryption-key
random_secret jwt-secret
random_secret runners-auth-token
random_secret db-password

# --- Owner password: entered by the operator, only the bcrypt hash is stored ---
OWNER_SECRET="$NAME-owner-password-hash"
if has_version "$OWNER_SECRET"; then
  echo "  = $OWNER_SECRET: already set, left unchanged"
else
  echo
  echo "Choose the n8n OWNER password (min 14 chars). Store it in your password manager; it is not saved anywhere in plaintext."
  read -r -s -p "  password: " P1; echo
  read -r -s -p "  again:    " P2; echo
  [ "$P1" = "$P2" ] || { echo "passwords differ" >&2; exit 1; }
  [ "${#P1}" -ge 14 ] || { echo "password must be at least 14 characters" >&2; exit 1; }
  HASH=$(printf '%s' "$P1" | docker run --rm -i --entrypoint node "$N8N_IMAGE" -e '
    const b = require("/usr/local/lib/node_modules/n8n/node_modules/bcryptjs");
    let p = ""; process.stdin.on("data", d => p += d).on("end", () => process.stdout.write(b.hashSync(p, 12)));')
  unset P1 P2
  [[ "$HASH" =~ ^\$2[aby]\$[0-9]{2}\$[./A-Za-z0-9]{53}$ ]] || { echo "bcrypt hashing failed" >&2; exit 1; }
  printf '%s' "$HASH" | put_secret "$OWNER_SECRET"
fi

# --- Keep the Cloud SQL user's password in sync with its secret ---
echo
echo "Setting Cloud SQL user 'n8n' password from $NAME-db-password ..."
DB_PW=$(gcloud secrets versions access latest --secret "$NAME-db-password" --project "$PROJECT")
gcloud sql users set-password n8n --instance "$NAME-pg" --project "$PROJECT" --password "$DB_PW" >/dev/null
unset DB_PW
echo "  done"

cat <<EOF

⚠️  BACK UP THE ENCRYPTION KEY now, somewhere outside this GCP project (e.g. the company password manager):
    gcloud secrets versions access latest --secret $NAME-encryption-key --project $PROJECT
    Without it, a restored database is useless: every stored credential is encrypted with it.
EOF
