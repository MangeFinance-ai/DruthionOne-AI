#!/usr/bin/env bash
# Disposable local regression for proposal 10. It starts its own private Postgres cluster and
# never uses Supabase project credentials or a network connection.
set -euo pipefail
if [ "$(id -u)" = 0 ]; then
  exec setpriv --reuid="${WFO012_TEST_UID:-1000}" --regid="${WFO012_TEST_UID:-1000}" --clear-groups env HOME=/tmp bash "$0" "$@"
fi
unset PGHOST PGPORT PGUSER PGPASSWORD PGDATABASE DATABASE_URL SUPABASE_DB_URL

HERE="$(cd "$(dirname "$0")" && pwd)"
ADOPTION="$(cd "$HERE/.." && pwd)"
ROOT="$(cd "$ADOPTION/../.." && pwd)"
WFO012="$ROOT/supabase/wfo012"
TMP="$(mktemp -d /tmp/wfo-doc-acl-pg.XXXX)"
SOCK="$TMP/sock"
mkdir -p "$SOCK"
initdb -D "$TMP/data" -U postgres -A trust >/dev/null
pg_ctl -D "$TMP/data" -o "-k $SOCK -c listen_addresses=''" -l "$TMP/log" -w start >/dev/null
trap 'pg_ctl -D "$TMP/data" -m immediate stop >/dev/null 2>&1; rm -rf "$TMP"' EXIT
P() { psql -X -q -v ON_ERROR_STOP=1 -h "$SOCK" -U postgres -d postgres "$@"; }

P -f "$WFO012/tests/00_fixture.sql"
P -f "$WFO012/01_wfo_document_type.sql"
P -f "$WFO012/02_wfo_employee_document_evidence.sql"
P -f "$WFO012/06_wfo_my_task_registration.sql"
P -c "create schema supabase_migrations; create table supabase_migrations.schema_migrations (version text primary key, name text not null); revoke insert on wfo.wfo_employee_document from authenticated"

P -f "$ADOPTION/10_wfo_employee_document_insert_acl_PROPOSED.sql"
P -tAc "select has_table_privilege('authenticated','wfo.wfo_employee_document','INSERT')" | grep -qx t
P -tAc "select has_table_privilege('anon','wfo.wfo_employee_document','INSERT')" | grep -qx f

# Reuse the full WFO-012 evidence suite: own-employee uploads succeed, cross-employee and missing
# WFO_MY_TASK grants fail, review fields cannot be forged, and tenant isolation remains intact.
P -f "$WFO012/tests/10_assertions.sql" 2>&1 | grep -E "PASS|FAIL|ALL ASSERTIONS|ERROR"

P -f "$ADOPTION/rollbacks/10_wfo_employee_document_insert_acl_PROPOSED_rollback.sql"
P -tAc "select has_table_privilege('authenticated','wfo.wfo_employee_document','INSERT')" | grep -qx f
echo "ALL PROPOSAL 10 ACL ASSERTIONS PASSED"
