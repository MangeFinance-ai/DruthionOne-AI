#!/usr/bin/env bash
# Fiscal lifecycle column relaxation — end-to-end proof.
#
# Everything here needs something a single SQL script cannot provide:
#
#   - ⚠️ THE COUNTERFACTUAL, which must run BEFORE the migration and must show
#     the create FAILING with 23502. A migration's own test cannot measure the
#     state the migration removes.
#   - the ROLLBACK, which needs committed state on both sides of it;
#   - ⚠️ THE ROLLBACK'S REFUSAL over a NULL row, which needs a row to exist in
#     one transaction and the rollback to run in another;
#   - idempotency, and the apply -> rollback -> apply cycle.
#
# Usage:  ./fiscal_status_code_nullable_verify.sh "<psql connection string>"
#
# ⚠️ DESTRUCTIVE. It drops and rebuilds schema `druthion_test`. Point it at a
#    scratch database, never at anything you care about.
set -uo pipefail

PSQL_BIN="${PSQL_BIN:-psql}"
CONN="${1:-}"
HERE="$(cd "$(dirname "$0")" && pwd)"
MIG="$HERE/../migrations/20260917100000_mfin_fiscal_status_code_nullable.sql"
RB="$HERE/../rollbacks/20260917100000_mfin_fiscal_status_code_nullable_rollback.sql"
FIX="$HERE/fiscal_status_code_nullable_fixture.sql"
FAILURES=0

CAL='11111111-1111-4111-8111-111111111111'
ACTOR='00000000-0000-4000-8000-0000000000aa'

run()  { $PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q "$@"; }
val()  { $PSQL_BIN ${CONN:+"$CONN"} -t -A -c "$1"; }

# Runs one statement and returns the SQLSTATE it raised, or 'NO-ERROR'.
# ⚠️ The statement gets its OWN -c: psql returns only the FIRST result tag for a
#    multi-statement -c, so folding setup into the same -c would mask the
#    outcome and make every check read as passing.
sqlstate() {
  local stmt="$1" out
  out=$($PSQL_BIN ${CONN:+"$CONN"} -t -A -v ON_ERROR_STOP=0 \
        -c "do \$v\$ begin $stmt; exception when others then raise notice 'SQLSTATE=%', sqlstate; return; end \$v\$;" 2>&1)
  if echo "$out" | grep -q 'SQLSTATE='; then
    echo "$out" | grep -o 'SQLSTATE=[0-9A-Z]*' | head -1 | cut -d= -f2
  else
    echo 'NO-ERROR'
  fi
}

check () { if [ "$2" = "$3" ]; then echo "  PASS  $1"
  else echo "  FAIL  $1"; echo "        expected: $2"; echo "        actual:   $3"; FAILURES=$((FAILURES+1)); fi; }

contains () { if echo "$3" | grep -qi -- "$2"; then echo "  PASS  $1"
  else echo "  FAIL  $1"; echo "        expected to contain: $2"; echo "        actual:   $3"; FAILURES=$((FAILURES+1)); fi; }

rebuild () {
  run -f "$FIX" >/dev/null 2>&1 || { echo "  FAIL  fixture did not build"; FAILURES=$((FAILURES+1)); return 1; }
}

NULLABLE_SQL="select coalesce(string_agg(table_name||'.'||column_name||'='||is_nullable, ',' order by table_name, column_name), '<none>')
 from information_schema.columns
 where table_schema='druthion_test'
   and table_name in ('fiscal_year','accounting_period')
   and column_name in ('status','status_code','opened_at','closed_at');"

# The exact payload the frontend gateway sends after this change: every NOT NULL
# column the form owns, `status` as the row flag, the audit UUIDs — and NO
# status_code, opened_at or closed_at.
YEAR_INSERT="insert into druthion_test.fiscal_year
  (fiscal_calendar_id, fiscal_year_name, start_date, end_date, status, created_by, updated_by)
 values ('$CAL', 'FY 2026-27', '2026-04-01', '2027-03-31', 'ACTIVE', '$ACTOR', '$ACTOR')"

echo
echo "=============================================================="
echo " Fiscal lifecycle column relaxation"
echo "=============================================================="

# ---------------------------------------------------------------------------
echo
echo "-- 1. COUNTERFACTUAL: before the migration, the create fails ------------"
rebuild || exit 1
check "the gateway's fiscal_year payload is refused with 23502" \
      "23502" "$(sqlstate "$YEAR_INSERT")"
check "status_code starts NOT NULL on both tables" \
      "accounting_period.status_code=NO,fiscal_year.status_code=NO" \
      "$(val "select coalesce(string_agg(table_name||'.'||column_name||'='||is_nullable, ',' order by table_name), '<none>')
              from information_schema.columns where table_schema='druthion_test'
                and table_name in ('fiscal_year','accounting_period') and column_name='status_code';")"

BEFORE_NULLABLE="$(val "$NULLABLE_SQL")"

# ---------------------------------------------------------------------------
echo
echo "-- 2. APPLY -----------------------------------------------------------"
if run -f "$MIG" >/dev/null 2>&1; then echo "  PASS  migration applied"
else echo "  FAIL  migration did not apply"; FAILURES=$((FAILURES+1)); fi

check "both status_code columns are now nullable; status/opened_at/closed_at unmoved" \
      "accounting_period.closed_at=YES,accounting_period.opened_at=YES,accounting_period.status=NO,accounting_period.status_code=YES,fiscal_year.closed_at=YES,fiscal_year.opened_at=YES,fiscal_year.status=NO,fiscal_year.status_code=YES" \
      "$(val "$NULLABLE_SQL")"

check "the same payload now succeeds" "NO-ERROR" "$(sqlstate "$YEAR_INSERT")"

# ⚠️ The row that just landed is the real subject: what did the database store?
check "the stored row has status_code NULL, status ACTIVE, opened_at and closed_at NULL" \
      "NULL|ACTIVE|NULL|NULL" \
      "$(val "select coalesce(status_code,'NULL')||'|'||status||'|'||coalesce(opened_at::text,'NULL')||'|'||coalesce(closed_at::text,'NULL')
              from druthion_test.fiscal_year where fiscal_year_name='FY 2026-27';")"

# An accounting_period under that year, the same way.
FY_ID="$(val "select id from druthion_test.fiscal_year where fiscal_year_name='FY 2026-27' limit 1;")"
PERIOD_INSERT="insert into druthion_test.accounting_period
  (fiscal_year_id, period_number, period_name, start_date, end_date, status, created_by, updated_by)
 values ('$FY_ID', 1, 'FY26 P01', '2026-04-01', '2026-04-30', 'ACTIVE', '$ACTOR', '$ACTOR')"
check "an accounting_period create succeeds too" "NO-ERROR" "$(sqlstate "$PERIOD_INSERT")"
check "its stored row is the same shape" \
      "NULL|ACTIVE|NULL|NULL" \
      "$(val "select coalesce(status_code,'NULL')||'|'||status||'|'||coalesce(opened_at::text,'NULL')||'|'||coalesce(closed_at::text,'NULL')
              from druthion_test.accounting_period where period_name='FY26 P01';")"

# ⚠️ The generic status is still a real constraint. Relaxing the lifecycle
#    column must not have relaxed the activation flag with it.
check "a NULL generic status is still refused" "23502" \
      "$(sqlstate "insert into druthion_test.fiscal_year
        (fiscal_calendar_id, fiscal_year_name, start_date, end_date, status, created_by, updated_by)
        values ('$CAL', 'FY-NULLSTATUS', '2026-04-01', '2027-03-31', NULL, '$ACTOR', '$ACTOR')")"

check "the audit columns are still required" "23502" \
      "$(sqlstate "insert into druthion_test.fiscal_year
        (fiscal_calendar_id, fiscal_year_name, start_date, end_date, status, updated_by)
        values ('$CAL', 'FY-NOACTOR', '2026-04-01', '2027-03-31', 'ACTIVE', '$ACTOR')")"

check "the columns are documented, not silently emptied" "2" \
      "$(val "select count(*) from pg_description d
              join pg_class c on c.oid = d.objoid
              join pg_namespace n on n.oid = c.relnamespace
              join pg_attribute a on a.attrelid = c.oid and a.attnum = d.objsubid
              where n.nspname='druthion_test' and c.relname in ('fiscal_year','accounting_period')
                and a.attname='status_code' and d.description ilike '%RESERVED%';")"

check "no CHECK constraint was invented" "0" \
      "$(val "select count(*) from pg_constraint con
              join pg_class t on t.oid=con.conrelid join pg_namespace n on n.oid=t.relnamespace
              where n.nspname='druthion_test' and t.relname in ('fiscal_year','accounting_period')
                and con.contype='c';")"

# ---------------------------------------------------------------------------
echo
echo "-- 3. IDEMPOTENCY -----------------------------------------------------"
if run -f "$MIG" >/dev/null 2>&1; then echo "  PASS  re-applying is a no-op"
else echo "  FAIL  re-applying failed"; FAILURES=$((FAILURES+1)); fi
check "state unchanged after re-apply" "accounting_period.closed_at=YES,accounting_period.opened_at=YES,accounting_period.status=NO,accounting_period.status_code=YES,fiscal_year.closed_at=YES,fiscal_year.opened_at=YES,fiscal_year.status=NO,fiscal_year.status_code=YES" \
      "$(val "$NULLABLE_SQL")"

# ---------------------------------------------------------------------------
echo
echo "-- 4. ⚠️ THE ROLLBACK REFUSES OVER NULL ROWS ---------------------------"
# Two rows with status_code NULL exist right now — the ones created above. This
# is exactly the situation the rollback must refuse, and it is the situation
# that will exist in production the moment anybody creates a fiscal year.
RB_OUT="$($PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q -f "$RB" 2>&1)"
RB_RC=$?
check "the rollback exits non-zero rather than proceeding" "1" "$([ $RB_RC -ne 0 ] && echo 1 || echo 0)"
contains "it says REFUSED and counts the rows" "REFUSED: 1 fiscal_year row(s) of 1 and 1 accounting_period row(s) of 1" "$RB_OUT"
contains "it says why inventing a value is wrong" "INVENT the lifecycle vocabulary" "$RB_OUT"
contains "it says why deleting the rows is wrong" "destroy financial records" "$RB_OUT"

# ⚠️ AND IT CHANGED NOTHING ON THE WAY OUT. A refusal that half-applied would
#    leave one table altered and the other not.
check "the refusal left both columns nullable" "accounting_period.status_code=YES,fiscal_year.status_code=YES" \
      "$(val "select coalesce(string_agg(table_name||'.'||column_name||'='||is_nullable, ',' order by table_name), '<none>')
              from information_schema.columns where table_schema='druthion_test'
                and table_name in ('fiscal_year','accounting_period') and column_name='status_code';")"
check "the refusal deleted nothing" "1/1" \
      "$(val "select (select count(*) from druthion_test.fiscal_year)||'/'||(select count(*) from druthion_test.accounting_period);")"
check "the refusal invented nothing" "0" \
      "$(val "select count(*) from druthion_test.fiscal_year where status_code is not null;")"

# ---------------------------------------------------------------------------
echo
echo "-- 5. THE ROLLBACK SUCCEEDS WHEN THERE IS NOTHING TO INVENT -------------"
run -c "delete from druthion_test.accounting_period" >/dev/null 2>&1
run -c "delete from druthion_test.fiscal_year" >/dev/null 2>&1
if run -f "$RB" >/dev/null 2>&1; then echo "  PASS  rollback applied over empty tables"
else echo "  FAIL  rollback did not apply"; FAILURES=$((FAILURES+1)); fi

check "the column/nullability map is back exactly where it started" "$BEFORE_NULLABLE" "$(val "$NULLABLE_SQL")"
check "the create fails with 23502 again — the rollback really reverses it" "23502" "$(sqlstate "$YEAR_INSERT")"
check "the status_code comments were removed" "0" \
      "$(val "select count(*) from pg_description d
              join pg_class c on c.oid = d.objoid
              join pg_namespace n on n.oid = c.relnamespace
              join pg_attribute a on a.attrelid = c.oid and a.attnum = d.objsubid
              where n.nspname='druthion_test' and c.relname in ('fiscal_year','accounting_period')
                and a.attname='status_code';")"
# ⚠️ The opened_at/closed_at comments describe columns neither file altered, so
#    the rollback must leave them alone rather than taking them as collateral.
check "the opened_at / closed_at comments survive the rollback" "4" \
      "$(val "select count(*) from pg_description d
              join pg_class c on c.oid = d.objoid
              join pg_namespace n on n.oid = c.relnamespace
              join pg_attribute a on a.attrelid = c.oid and a.attnum = d.objsubid
              where n.nspname='druthion_test' and c.relname in ('fiscal_year','accounting_period')
                and a.attname in ('opened_at','closed_at');")"

echo
echo "-- 6. ROLLBACK IDEMPOTENCY AND THE FULL CYCLE ---------------------------"
if run -f "$RB" >/dev/null 2>&1; then echo "  PASS  re-running the rollback is a no-op"
else echo "  FAIL  re-running the rollback failed"; FAILURES=$((FAILURES+1)); fi
if run -f "$MIG" >/dev/null 2>&1; then echo "  PASS  apply -> rollback -> apply works"
else echo "  FAIL  re-apply after rollback failed"; FAILURES=$((FAILURES+1)); fi
check "and the create works again" "NO-ERROR" "$(sqlstate "$YEAR_INSERT")"

# ---------------------------------------------------------------------------
echo
echo "-- 7. ⚠️ THE MIGRATION REFUSES IF A VOCABULARY HAS APPEARED -------------"
# Its whole premise is "the column demands a value while defining none". If a
# CHECK exists, the premise is false and dropping NOT NULL is the wrong answer.
rebuild || exit 1
run -c "alter table druthion_test.fiscal_year add constraint chk_fy_status_code check (status_code in ('OPEN','CLOSED'))" >/dev/null 2>&1
MIG_OUT="$($PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q -f "$MIG" 2>&1)"
MIG_RC=$?
check "the migration exits non-zero" "1" "$([ $MIG_RC -ne 0 ] && echo 1 || echo 0)"
contains "it names the CHECK and says the premise no longer holds" "lifecycle vocabulary has been defined" "$MIG_OUT"
check "and it changed nothing" "accounting_period.status_code=NO,fiscal_year.status_code=NO" \
      "$(val "select coalesce(string_agg(table_name||'.'||column_name||'='||is_nullable, ',' order by table_name), '<none>')
              from information_schema.columns where table_schema='druthion_test'
                and table_name in ('fiscal_year','accounting_period') and column_name='status_code';")"

echo
echo "=============================================================="
if [ "$FAILURES" -eq 0 ]; then echo " ALL CHECKS PASSED"; else echo " $FAILURES CHECK(S) FAILED"; fi
echo "=============================================================="
exit $([ "$FAILURES" -eq 0 ] && echo 0 || echo 1)
