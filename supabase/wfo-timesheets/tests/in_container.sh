#!/usr/bin/env bash
# Runs INSIDE the throwaway container started by run_local_tests.sh.
set -euo pipefail
initdb -D /tmp/d -A trust >/dev/null
pg_ctl -D /tmp/d -o "-k /tmp -c listen_addresses=" -l /tmp/log -w start >/dev/null
P() { psql -X -q -v ON_ERROR_STOP=1 -h /tmp -U postgres -d "${DB:-postgres}" "$@"; }
S=/ts
P -f $S/tests/00_fixture.sql
P -c "create table public.legacy_snapshot as select * from wfo.wfo_timesheet"

echo "== 99 read-only verify works BEFORE 01"
P -f $S/99_verify_readonly.sql >/dev/null && echo "PASS 99 runs before"

echo "== 01 refuses while admin.privilege has no APPROVE, and changes nothing"
if P -f $S/01_wfo_project_timesheet.sql 2>/tmp/e1; then echo "FAIL: 01 ran without APPROVE"; exit 1; fi
grep -q "no APPROVE code" /tmp/e1 && echo "PASS 01 refused without APPROVE"
[ "$(P -tAc "select to_regclass('wfo.wfo_timesheet_entry') is null and not exists (select 1 from information_schema.columns where table_name='wfo_timesheet' and column_name='revision_number')")" = t ] && echo "PASS nothing changed"

echo "== 00 stops on drifted vocabulary and changes nothing"
P -c "create database drift_case template postgres" -c "create database drift_off template postgres"
DB=drift_case P -c "insert into admin.privilege (privilege_code, privilege_name) values ('Approve','x')"
if DB=drift_case P -f $S/00_prerequisite_approve_privilege.sql 2>/tmp/d1; then echo "FAIL: 00 ran over a mis-cased APPROVE"; exit 1; fi
grep -q "different spelling" /tmp/d1 && echo "PASS 00 refused mis-cased APPROVE"
DB=drift_off P -c "insert into admin.privilege (privilege_code, privilege_name, status) values ('APPROVE','x', false)"
if DB=drift_off P -f $S/00_prerequisite_approve_privilege.sql 2>/tmp/d2; then echo "FAIL: 00 ran over an inactive APPROVE"; exit 1; fi
grep -q "inactive" /tmp/d2 && echo "PASS 00 refused inactive APPROVE"
[ "$(DB=drift_case P -tAc "select count(*) from admin.privilege")" = 6 ] && echo "PASS refused runs inserted nothing"

echo "== 00 inserts only APPROVE, grants it to nobody, and a second run changes nothing"
snap() { P -tAc "select md5(string_agg(t::text, '|' order by privilege_id)) from admin.privilege t where privilege_code <> 'APPROVE'"; }
full_before=$(snap)
P -f $S/00_prerequisite_approve_privilege.sql
[ "$(P -tAc "select count(*) from admin.privilege")" = 6 ] && [ "$(P -tAc "select count(*) from admin.privilege where privilege_code='APPROVE' and status")" = 1 ] && echo "PASS 00 added exactly one active APPROVE row"
[ "$(snap)" = "$full_before" ] && echo "PASS existing vocabulary rows (incl. FULL_ACCESS) unchanged"
[ "$(P -tAc "select count(*) from admin.role_interface_privilege")" = 0 ] && echo "PASS APPROVE granted to no role"
after_first=$(P -tAc "select md5(string_agg(t::text, '|' order by privilege_id)) from admin.privilege t")
P -f $S/00_prerequisite_approve_privilege.sql
[ "$(P -tAc "select md5(string_agg(t::text, '|' order by privilege_id)) from admin.privilege t")" = "$after_first" ] && echo "PASS second run of 00 changed nothing"
P -f $S/01_wfo_project_timesheet.sql && echo "PASS 01 applied"
if P -f $S/01_wfo_project_timesheet.sql 2>/tmp/e2; then echo "FAIL: 01 reran"; exit 1; fi
grep -q "already applied" /tmp/e2 && echo "PASS 01 rerun refused"

echo "== 99 read-only verify AFTER 01"
P -f $S/99_verify_readonly.sql > /tmp/after.txt && echo "PASS 99 runs after"
grep -A2 entries_outside_week /tmp/after.txt

echo "== guarded rollback on a copy that has no data, then re-apply"
P -c "create database fresh template postgres"
DB=fresh P -f $S/rollbacks/ROLLBACK.sql && echo "PASS rollback ran on empty copy"
[ "$(DB=fresh P -tAc "select to_regclass('wfo.wfo_timesheet_entry') is null and (select count(*) from pg_policies where tablename='wfo_timesheet')=6 and has_table_privilege('authenticated','wfo.wfo_timesheet','INSERT')")" = t ] && echo "PASS rollback restored pre-01 policies and grants"
[ "$(DB=fresh P -tAc "select count(*) from wfo.wfo_timesheet")" = 2 ] && echo "PASS rollback kept legacy rows"
DB=fresh P -f $S/01_wfo_project_timesheet.sql && echo "PASS re-apply after rollback"

echo "== assertions"
P -f $S/tests/10_assertions.sql > /tmp/assert.txt 2>&1 || { grep -E "PASS|FAIL|ERROR" /tmp/assert.txt; echo "ASSERTIONS FAILED"; exit 1; }
grep -E "PASS|ALL TIMESHEET" /tmp/assert.txt | sed 's/^psql:[^ ]* NOTICE:  //'
grep -q "ALL TIMESHEET ASSERTIONS PASSED" /tmp/assert.txt

echo "== INTERNAL / project-less row regression (local equivalent of proposed nullable-column change)"
P -c "ALTER TABLE wfo.wfo_timesheet_entry ALTER COLUMN project_id DROP NOT NULL"
P -f $S/tests/20_internal_rows_regression.sql > /tmp/internal.txt 2>&1 || { cat /tmp/internal.txt; echo "INTERNAL ROW REGRESSION FAILED"; exit 1; }
grep -q "ROLLBACK" /tmp/internal.txt && echo "PASS INTERNAL-only, mixed, edit/resave, and failed-save preservation"

echo "== rollback refuses once data exists"
if P -f $S/rollbacks/ROLLBACK.sql 2>/tmp/e3; then echo "FAIL: rollback ran over data"; exit 1; fi
grep -qE "Entries exist|History rows exist" /tmp/e3 && echo "PASS rollback refused with data"
