#!/usr/bin/env bash
# Project billing classification relaxation — end-to-end proof.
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
# Usage:  ./project_billing_type_nullable_verify.sh "<psql connection string>"
#
# ⚠️ DESTRUCTIVE. It drops and rebuilds schema `druthion_test`. Point it at a
#    scratch database, never at anything you care about.
set -uo pipefail

PSQL_BIN="${PSQL_BIN:-psql}"
CONN="${1:-}"
HERE="$(cd "$(dirname "$0")" && pwd)"
MIG="$HERE/../migrations/20260918100000_mfin_project_billing_type_nullable.sql"
RB="$HERE/../rollbacks/20260918100000_mfin_project_billing_type_nullable_rollback.sql"
FIX="$HERE/project_billing_type_nullable_fixture.sql"
FAILURES=0

ENTITY='44444444-4444-4444-8444-444444444444'
CUSTOMER='11111111-1111-4111-8111-111111111111'
TERM='77777777-7777-4777-8777-777777777777'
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

NULLABLE_SQL="select coalesce(string_agg(column_name||'='||is_nullable, ',' order by column_name), '<none>')
 from information_schema.columns
 where table_schema='druthion_test' and table_name='project'
   and column_name in ('billing_type_code','organization_id','legal_entity_id','customer_id',
                       'project_code','project_name','payment_term_id','billing_currency_code',
                       'created_by','updated_by','status');"

# ⚠️ THE EXACT PAYLOAD THE GATEWAY SENDS — every column the form owns, the
#    session's organization, the two audit UUIDs, and NO billing_type_code.
PROJECT_INSERT="insert into druthion_test.project
  (organization_id, legal_entity_id, customer_id, project_code, project_name,
   payment_term_id, billing_currency_code, status, created_by, updated_by)
 values (1, '$ENTITY', '$CUSTOMER', 'APOLLO', 'Apollo Rollout',
         '$TERM', 'USD', 'ACTIVE', '$ACTOR', '$ACTOR')"

echo
echo "=============================================================="
echo " Project billing classification relaxation"
echo "=============================================================="

# ---------------------------------------------------------------------------
echo
echo "-- 1. COUNTERFACTUAL: before the migration, the create fails ------------"
rebuild || exit 1
check "the gateway's project payload is refused with 23502" "23502" "$(sqlstate "$PROJECT_INSERT")"
check "billing_type_code starts NOT NULL" "NO" \
      "$(val "select is_nullable from information_schema.columns where table_schema='druthion_test' and table_name='project' and column_name='billing_type_code';")"
BEFORE_NULLABLE="$(val "$NULLABLE_SQL")"

# ---------------------------------------------------------------------------
echo
echo "-- 2. APPLY -----------------------------------------------------------"
if run -f "$MIG" >/dev/null 2>&1; then echo "  PASS  migration applied"
else echo "  FAIL  migration did not apply"; FAILURES=$((FAILURES+1)); fi

check "billing_type_code is nullable; the other nine are untouched" \
      "billing_currency_code=NO,billing_type_code=YES,created_by=NO,customer_id=NO,legal_entity_id=NO,organization_id=NO,payment_term_id=NO,project_code=NO,project_name=NO,status=NO,updated_by=NO" \
      "$(val "$NULLABLE_SQL")"

check "the same payload now succeeds" "NO-ERROR" "$(sqlstate "$PROJECT_INSERT")"

# ⚠️ The row that just landed is the real subject: what did the database store?
check "the stored row has billing_type_code NULL and every chosen id preserved" \
      "NULL|$ENTITY|$CUSTOMER|$TERM|USD|APOLLO|ACTIVE|$ACTOR|$ACTOR" \
      "$(val "select coalesce(billing_type_code,'NULL')||'|'||legal_entity_id||'|'||customer_id||'|'||payment_term_id||'|'||billing_currency_code||'|'||project_code||'|'||status||'|'||created_by||'|'||updated_by
              from druthion_test.project where project_code='APOLLO';")"

# ⚠️ The other nine are still REAL constraints. Relaxing one must not have
#    relaxed the table.
for col in legal_entity_id customer_id payment_term_id billing_currency_code created_by updated_by; do
  check "a NULL $col is still refused" "23502" \
        "$(sqlstate "insert into druthion_test.project
            (organization_id, legal_entity_id, customer_id, project_code, project_name,
             payment_term_id, billing_currency_code, status, created_by, updated_by)
           values (1, $( [ "$col" = legal_entity_id ] && echo NULL || echo "'$ENTITY'" ),
                      $( [ "$col" = customer_id ] && echo NULL || echo "'$CUSTOMER'" ),
                      'X-$col', 'X',
                      $( [ "$col" = payment_term_id ] && echo NULL || echo "'$TERM'" ),
                      $( [ "$col" = billing_currency_code ] && echo NULL || echo "'USD'" ),
                      'ACTIVE',
                      $( [ "$col" = created_by ] && echo NULL || echo "'$ACTOR'" ),
                      $( [ "$col" = updated_by ] && echo NULL || echo "'$ACTOR'" ))")"
done

check "a blank project_code is still refused by the NOT NULL" "23502" \
      "$(sqlstate "insert into druthion_test.project
          (organization_id, legal_entity_id, customer_id, project_code, project_name,
           payment_term_id, billing_currency_code, status, created_by, updated_by)
         values (1, '$ENTITY', '$CUSTOMER', NULL, 'X', '$TERM', 'USD', 'ACTIVE', '$ACTOR', '$ACTOR')")"

check "the column is documented, not silently emptied" "1" \
      "$(val "select count(*) from pg_description d
              join pg_class c on c.oid = d.objoid
              join pg_namespace n on n.oid = c.relnamespace
              join pg_attribute a on a.attrelid = c.oid and a.attnum = d.objsubid
              where n.nspname='druthion_test' and c.relname='project'
                and a.attname='billing_type_code' and d.description ilike '%RESERVED%';")"

check "no CHECK constraint was invented for billing_type_code" "0" \
      "$(val "select count(*) from pg_constraint con
              join pg_class t on t.oid=con.conrelid join pg_namespace n on n.oid=t.relnamespace
              where n.nspname='druthion_test' and t.relname='project' and con.contype='c'
                and pg_get_constraintdef(con.oid) ilike '%billing_type_code%';")"

check "no DEFAULT was added" "" \
      "$(val "select coalesce(column_default,'') from information_schema.columns
              where table_schema='druthion_test' and table_name='project' and column_name='billing_type_code';")"

# ---------------------------------------------------------------------------
echo
echo "-- 3. IDEMPOTENCY -----------------------------------------------------"
if run -f "$MIG" >/dev/null 2>&1; then echo "  PASS  re-applying is a no-op"
else echo "  FAIL  re-applying failed"; FAILURES=$((FAILURES+1)); fi

# ---------------------------------------------------------------------------
echo
echo "-- 4. ⚠️ THE ROLLBACK REFUSES OVER NULL ROWS ---------------------------"
# One project with a NULL billing type exists right now — the one created above,
# which is exactly what production will contain the moment anybody uses the form.
# Give it an invoice line, so the refusal can report the real cost of deleting.
run -c "insert into druthion_test.ar_invoice_line (project_id, line_amount)
        select id, 100 from druthion_test.project where project_code='APOLLO'" >/dev/null 2>&1

RB_OUT="$($PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q -f "$RB" 2>&1)"
RB_RC=$?
check "the rollback exits non-zero rather than proceeding" "1" "$([ $RB_RC -ne 0 ] && echo 1 || echo 0)"
contains "it says REFUSED and counts the rows" "REFUSED: 1 project row(s) of 1" "$RB_OUT"
contains "it says why inventing a value is wrong" "INVENT the billing vocabulary" "$RB_OUT"
contains "it counts the invoice lines that reference the affected projects" "1 ar_invoice_line row(s)" "$RB_OUT"

# ⚠️ AND IT CHANGED NOTHING ON THE WAY OUT.
check "the refusal left the column nullable" "YES" \
      "$(val "select is_nullable from information_schema.columns where table_schema='druthion_test' and table_name='project' and column_name='billing_type_code';")"
check "the refusal deleted nothing" "1" "$(val "select count(*) from druthion_test.project;")"
check "the refusal invented nothing" "0" \
      "$(val "select count(*) from druthion_test.project where billing_type_code is not null;")"

# ---------------------------------------------------------------------------
echo
echo "-- 5. THE ROLLBACK SUCCEEDS WHEN THERE IS NOTHING TO INVENT -------------"
run -c "delete from druthion_test.ar_invoice_line" >/dev/null 2>&1
run -c "delete from druthion_test.project" >/dev/null 2>&1
if run -f "$RB" >/dev/null 2>&1; then echo "  PASS  rollback applied over an empty table"
else echo "  FAIL  rollback did not apply"; FAILURES=$((FAILURES+1)); fi

check "the column/nullability map is back exactly where it started" "$BEFORE_NULLABLE" "$(val "$NULLABLE_SQL")"
check "the create fails with 23502 again — the rollback really reverses it" "23502" "$(sqlstate "$PROJECT_INSERT")"
check "the comment was removed" "0" \
      "$(val "select count(*) from pg_description d
              join pg_class c on c.oid = d.objoid
              join pg_namespace n on n.oid = c.relnamespace
              join pg_attribute a on a.attrelid = c.oid and a.attnum = d.objsubid
              where n.nspname='druthion_test' and c.relname='project' and a.attname='billing_type_code';")"

echo
echo "-- 6. ROLLBACK IDEMPOTENCY AND THE FULL CYCLE ---------------------------"
if run -f "$RB" >/dev/null 2>&1; then echo "  PASS  re-running the rollback is a no-op"
else echo "  FAIL  re-running the rollback failed"; FAILURES=$((FAILURES+1)); fi
if run -f "$MIG" >/dev/null 2>&1; then echo "  PASS  apply -> rollback -> apply works"
else echo "  FAIL  re-apply after rollback failed"; FAILURES=$((FAILURES+1)); fi
check "and the create works again" "NO-ERROR" "$(sqlstate "$PROJECT_INSERT")"

# ---------------------------------------------------------------------------
echo
echo "-- 7. ⚠️ THE MIGRATION REFUSES IF A VOCABULARY HAS APPEARED -------------"
# Its whole premise is "the column demands a value while defining none". If a
# CHECK exists, the premise is false and dropping NOT NULL is the wrong answer.
rebuild || exit 1
run -c "alter table druthion_test.project add constraint chk_bt check (billing_type_code in ('FIXED','T_AND_M'))" >/dev/null 2>&1
MIG_OUT="$($PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q -f "$MIG" 2>&1)"
MIG_RC=$?
check "the migration exits non-zero" "1" "$([ $MIG_RC -ne 0 ] && echo 1 || echo 0)"
contains "it says a billing vocabulary now exists" "billing vocabulary has been defined" "$MIG_OUT"
check "and it changed nothing" "NO" \
      "$(val "select is_nullable from information_schema.columns where table_schema='druthion_test' and table_name='project' and column_name='billing_type_code';")"

echo
echo "-- 8. ⚠️ AND IF ANOTHER REQUIRED COLUMN HAS BEEN RELAXED ELSEWHERE ------"
rebuild || exit 1
run -c "alter table druthion_test.project alter column customer_id drop not null" >/dev/null 2>&1
MIG2_OUT="$($PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q -f "$MIG" 2>&1)"
MIG2_RC=$?
check "the migration exits non-zero" "1" "$([ $MIG2_RC -ne 0 ] && echo 1 || echo 0)"
contains "it names the column the form still treats as required" "customer_id" "$MIG2_OUT"

echo
echo "=============================================================="
if [ "$FAILURES" -eq 0 ]; then echo " ALL CHECKS PASSED"; else echo " $FAILURES CHECK(S) FAILED"; fi
echo "=============================================================="
exit $([ "$FAILURES" -eq 0 ] && echo 0 || echo 1)
