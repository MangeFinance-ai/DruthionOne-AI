#!/usr/bin/env bash
# Runs WFO-012 01/02/06 against a THROWAWAY local Postgres cluster in /tmp. Never connects to Supabase:
# PG* variables are cleared and the cluster listens only on a private unix socket.
set -euo pipefail
# initdb refuses root; re-run as an unprivileged account in the sandbox.
if [ "$(id -u)" = 0 ]; then exec setpriv --reuid="${WFO012_TEST_UID:-1000}" --regid="${WFO012_TEST_UID:-1000}" --clear-groups env HOME=/tmp bash "$0" "$@"; fi
unset PGHOST PGPORT PGUSER PGPASSWORD PGDATABASE DATABASE_URL SUPABASE_DB_URL
HERE="$(cd "$(dirname "$0")" && pwd)"; SQL="$HERE/.."
D="$(mktemp -d /tmp/wfo012-pg.XXXX)"; SOCK="$D/sock"; mkdir -p "$SOCK"
initdb -D "$D/data" -U postgres -A trust >/dev/null
pg_ctl -D "$D/data" -o "-k $SOCK -c listen_addresses=''" -l "$D/log" -w start >/dev/null
trap 'pg_ctl -D "$D/data" -m immediate stop >/dev/null 2>&1; rm -rf "$D"' EXIT
P() { psql -X -q -v ON_ERROR_STOP=1 -h "$SOCK" -U postgres -d postgres "$@"; }

P -f "$HERE/00_fixture.sql"
P -f "$SQL/01_wfo_document_type.sql"

echo "== variant: legacy self_select (305000 shape) present but broad -> 02 must refuse"
P -c "create policy wfo_employee_document_self_select on wfo.wfo_employee_document for select using (true)"
if P -f "$SQL/02_wfo_employee_document_evidence.sql" 2>"$D/e1"; then echo "FAIL: 02 ran over drifted policy"; exit 1; fi
grep -q "Drift: wfo_employee_document_self_select" "$D/e1" && echo "PASS drifted legacy policy refused"
P -c "alter policy wfo_employee_document_self_select on wfo.wfo_employee_document using (exists (select 1 from wfo.wfo_employee e where e.app_user_id = admin.fn_caller_user_id()))"

echo "== apply 02 (305000-shaped own-row legacy policy present)"
P -f "$SQL/02_wfo_employee_document_evidence.sql"
P -tAc "select count(*) from pg_policies where policyname='wfo_employee_document_self_select'" | grep -qx 1 && echo "PASS legacy policy left in place"

echo "== rerun 02 must refuse and change nothing"
before=$(P -tAc "select md5(string_agg(policyname||coalesce(qual,''),',' order by policyname)) from pg_policies")
if P -f "$SQL/02_wfo_employee_document_evidence.sql" 2>"$D/e2"; then echo "FAIL: rerun succeeded"; exit 1; fi
grep -q "already applied" "$D/e2" && echo "PASS rerun refused"
after=$(P -tAc "select md5(string_agg(policyname||coalesce(qual,''),',' order by policyname)) from pg_policies")
[ "$before" = "$after" ] && echo "PASS rerun changed nothing"

echo "== 06 registration: incompatible existing row must be refused, not skipped"
P -c "insert into admin.application_interface (application_id, module_id, interface_code, interface_name, interface_type, route) values (5, 11, 'WFO_MY_TASK', 'x', 'PAGE', '/wfo/me/tasks')"
if P -f "$SQL/06_wfo_my_task_registration.sql" 2>"$D/e3"; then echo "FAIL: 06 accepted wrong module"; exit 1; fi
grep -q "incompatible metadata" "$D/e3" && echo "PASS incompatible WFO_MY_TASK refused"
P -c "delete from admin.application_interface where interface_code='WFO_MY_TASK'"
P -f "$SQL/06_wfo_my_task_registration.sql"
P -f "$SQL/06_wfo_my_task_registration.sql"   # idempotent when already correct
P -tAc "select count(*) from admin.application_interface where interface_code='WFO_MY_TASK'" | grep -qx 1 && echo "PASS 06 rerun did not duplicate"

echo "== assertions"
P -f "$HERE/10_assertions.sql" 2>&1 | grep -E "PASS|FAIL|ALL ASSERTIONS|ERROR"
