#!/usr/bin/env bash
# Stage 2B — end-to-end proof of the invoice write contract.
#
# The behaviour of the four RPCs lives in invoice_write_contract_test.sql and is
# invoked from here. Everything in THIS file needs something a single SQL script
# cannot provide:
#
#   - the LOCKDOWN must be measured from a real `authenticated` session against
#     COMMITTED grants, not from inside the transaction that changed them;
#   - CONCURRENCY needs genuinely parallel backends;
#   - GAPLESSNESS needs a transaction that actually aborts;
#   - the ROLLBACK needs committed state on both sides of it;
#   - the COUNTERFACTUALS need the migration's own functions replaced, which a
#     test running inside the suite must not do to the database the suite uses.
#
# Usage:  ./invoice_write_contract_verify.sh "<psql connection string>"
#
# ⚠️ DESTRUCTIVE. It drops and rebuilds schema `druthion_test`. Point it at a
#    scratch database, never at anything you care about.
set -uo pipefail

PSQL_BIN="${PSQL_BIN:-psql}"
CONN="${1:-}"
HERE="$(cd "$(dirname "$0")" && pwd)"
MIG="$HERE/../migrations/20260914100000_mfin_invoice_write_contract.sql"
RB="$HERE/../rollbacks/20260914100000_mfin_invoice_write_contract_rollback.sql"
# ⚠️ THE INVOICE WRITE CONTRACT IS NOW TWO MIGRATIONS. 20260919100000 fixes the
#    line inserts that omitted created_at/created_by/updated_at/updated_by --
#    the defect this fixture could not express until it grew those columns. The
#    pair is applied and rolled back together everywhere below, because the
#    behaviour suite tests the contract, not one file of it.
MIG_AUDIT="$HERE/../migrations/20260919100000_mfin_invoice_line_audit_stamping.sql"
RB_AUDIT="$HERE/../rollbacks/20260919100000_mfin_invoice_line_audit_stamping_rollback.sql"
FIX="$HERE/invoice_write_contract_fixture.sql"
SUITE="$HERE/invoice_write_contract_test.sql"
FAILURES=0

run()  { $PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q "$@"; }
val()  { $PSQL_BIN ${CONN:+"$CONN"} -t -A -c "$1"; }
# Runs one statement as `authenticated` with a given auth.uid() and returns
# either the SQLSTATE of the error it raised, or 'NO-ERROR'.
# ⚠️ Each statement gets its OWN -c. Stage 2A established that psql returns only
#    the FIRST result tag for a multi-statement -c, so "set role" would mask
#    every subsequent outcome and every check would read as passing.
sqlstate() {
  local uid="$1" stmt="$2" out
  out=$($PSQL_BIN ${CONN:+"$CONN"} -t -A -v ON_ERROR_STOP=0 \
        -c "set role authenticated" \
        -c "select set_config('test.auth_uid', '$uid', false)" \
        -c "do \$v\$ begin $stmt; exception when others then raise notice 'SQLSTATE=%', sqlstate; return; end \$v\$;" 2>&1)
  if echo "$out" | grep -q 'SQLSTATE='; then
    echo "$out" | grep -o 'SQLSTATE=[0-9A-Z]*' | head -1 | cut -d= -f2
  else
    echo 'NO-ERROR'
  fi
}

ALICE='aaaaaaaa-0000-4000-8000-00000000000a'
TABLES="'ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line'"

# The full ACL over the four invoice tables, every privilege and grantee.
ACL_SQL="select coalesce(string_agg(c.relname||':'||coalesce(g.rolname,'PUBLIC')||':'||a.privilege_type, ',' order by c.relname, coalesce(g.rolname,'PUBLIC'), a.privilege_type), '<none>')
 from pg_class c join pg_namespace n on n.oid=c.relnamespace
 cross join lateral aclexplode(c.relacl) a left join pg_roles g on g.oid=a.grantee
 where n.nspname='druthion_test' and c.relname in ($TABLES);"

check () { if [ "$2" = "$3" ]; then echo "  PASS  $1"
  else echo "  FAIL  $1"; echo "        expected: $2"; echo "        actual:   $3"; FAILURES=$((FAILURES+1)); fi; }

# ⚠️ Setup for a counterfactual must never fail QUIETLY. A `create or replace`
#    that did not take -- PostgreSQL refuses to rename an existing function's
#    parameters, which is easy to trip -- leaves the REAL function in place, and
#    the counterfactual then "does not reproduce the defect" for a reason that
#    has nothing to do with the defect. Every such step goes through here.
must_run () {
  local label="$1"; shift
  local out; out=$($PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q "$@" 2>&1)
  if [ $? -ne 0 ]; then
    echo "  FAIL  counterfactual SETUP failed ($label) -- the probe below proves nothing"
    echo "$out" | sed 's/^/        /' | head -5
    FAILURES=$((FAILURES+1)); return 1
  fi
  return 0
}

rebuild () {
  run -f "$FIX" >/dev/null 2>&1 || { echo "  FAIL  fixture did not build"; FAILURES=$((FAILURES+1)); return 1; }
  run -f "$MIG" >/dev/null 2>&1 || { echo "  FAIL  migration did not apply"; FAILURES=$((FAILURES+1)); return 1; }
  run -f "$MIG_AUDIT" >/dev/null 2>&1 || { echo "  FAIL  audit-stamping migration did not apply"; FAILURES=$((FAILURES+1)); return 1; }
}

# One AR invoice for Alpha, created through the RPC, as a single -c statement.
AR_CREATE="select druthion_test.fn_mfin_create_ar_invoice(
  '{\"legalEntityId\":\"00000000-0000-4000-8000-000000000001\",
    \"customerId\":\"00000000-0000-4000-8000-000000000091\",
    \"accountingBookId\":\"00000000-0000-4000-8000-000000000041\",
    \"accountingPeriodId\":\"00000000-0000-4000-8000-000000000031\",
    \"paymentTermId\":\"00000000-0000-4000-8000-000000000051\",
    \"invoiceDate\":\"2026-01-15\",\"dueDate\":\"2026-02-14\"}'::jsonb,
  '[{\"description\":\"Work\",\"quantity\":1,\"unitPrice\":100,\"taxAmount\":0,
     \"projectId\":\"00000000-0000-4000-8000-000000000061\",
     \"revenueAccountId\":\"00000000-0000-4000-8000-000000000081\"}]'::jsonb)"

echo "════ setup ════"
run -f "$FIX" >/dev/null || exit 1
BEFORE="$(val "$ACL_SQL")"
echo "  ACL before: $BEFORE"
run -f "$MIG" >/dev/null || { echo "  FAIL  the migration did not apply"; exit 1; }
run -f "$MIG_AUDIT" >/dev/null || { echo "  FAIL  the audit-stamping migration did not apply"; exit 1; }
echo "  both migrations applied"

# ════════════════════════════════════════════════════════════════════════════
echo "════ A. the behaviour suite ════"
# ════════════════════════════════════════════════════════════════════════════
SUITE_OUT="$(run -f "$SUITE" 2>&1)"; SUITE_RC=$?
SUITE_LINE="$(echo "$SUITE_OUT" | grep -o 'checks passed' | head -1)"
check "invoice_write_contract_test.sql exits clean" "0" "$SUITE_RC"
if [ "$SUITE_RC" -ne 0 ]; then echo "$SUITE_OUT" | grep -E 'FAIL|ERROR' | sed 's/^/        /' | head -20; fi
echo "$SUITE_OUT" | grep -o '════ [0-9/]* checks passed ════' | sed 's/^/        /'
check "the suite reports itself green" "green" \
      "$(echo "$SUITE_OUT" | grep -q 'behaviour suite green' && echo green || echo 'NOT GREEN')"

# ⚠️ Counterfactual on the harness itself. A suite that cannot fail proves
#    nothing, and the tally block is the only thing standing between a silently
#    skipped check and a clean report.
rebuild || exit 1
# ⚠️ The parameter NAMES must match the original exactly. PostgreSQL refuses to
#    rename them through `create or replace`, and a refusal here would leave the
#    real function running and make the probe below report a false pass.
if must_run "neuter fn_mfin_assert_payload_keys" \
     -c "create or replace function druthion_test.fn_mfin_assert_payload_keys(
           p_payload jsonb, p_allowed text[], p_what text)
         returns void language plpgsql immutable as \$f\$ begin return; end \$f\$;"; then
  BROKEN_RC=0; run -f "$SUITE" >/dev/null 2>&1 || BROKEN_RC=$?
  check "⚠️ counterfactual: with key-checking neutered the suite FAILS (it can fail)" "nonzero" \
        "$([ "$BROKEN_RC" -ne 0 ] && echo nonzero || echo 'zero -- THE SUITE CANNOT FAIL')"
fi

# ════════════════════════════════════════════════════════════════════════════
echo "════ B. the lockdown, measured from a real authenticated session ════"
# ════════════════════════════════════════════════════════════════════════════
rebuild || exit 1
run -c "$AR_CREATE" -c "set role authenticated" >/dev/null 2>&1
# Create one invoice to own the rows the UPDATE probes aim at.
$PSQL_BIN ${CONN:+"$CONN"} -q -c "select set_config('test.auth_uid','$ALICE',false)" -c "set role authenticated" -c "$AR_CREATE" >/dev/null 2>&1
SEED_ID="$(val "select id from druthion_test.ar_invoice limit 1")"
check "a seed invoice exists for the UPDATE probes" "1" \
      "$(val "select count(*) from druthion_test.ar_invoice")"

# ⚠️ 42501 is insufficient_privilege -- the LOUD refusal. Stage 2A measured that
#    an UPDATE with the grant but no policy returns 0 rows SILENTLY, which a
#    client cannot tell from "nothing matched". Removing the grant is what makes
#    the refusal reach the browser as an error.
check "direct INSERT on ar_invoice is refused, loudly" "42501" \
  "$(sqlstate "$ALICE" "insert into druthion_test.ar_invoice (organization_id, legal_entity_id) values (1, '00000000-0000-4000-8000-000000000001')")"
check "direct INSERT on ar_invoice_line is refused, loudly" "42501" \
  "$(sqlstate "$ALICE" "insert into druthion_test.ar_invoice_line (ar_invoice_id, line_number) values ('$SEED_ID', 99)")"
check "direct INSERT on ap_invoice is refused, loudly" "42501" \
  "$(sqlstate "$ALICE" "insert into druthion_test.ap_invoice (organization_id, legal_entity_id) values (1, '00000000-0000-4000-8000-000000000001')")"
check "direct INSERT on ap_invoice_line is refused, loudly" "42501" \
  "$(sqlstate "$ALICE" "insert into druthion_test.ap_invoice_line (ap_invoice_id, line_number) values ('$SEED_ID', 99)")"
check "direct UPDATE on ar_invoice is refused, loudly" "42501" \
  "$(sqlstate "$ALICE" "update druthion_test.ar_invoice set total_txn_amount = 1")"
check "direct UPDATE on ar_invoice_line is refused, loudly" "42501" \
  "$(sqlstate "$ALICE" "update druthion_test.ar_invoice_line set line_amount = 1")"
check "direct UPDATE on ap_invoice is refused, loudly" "42501" \
  "$(sqlstate "$ALICE" "update druthion_test.ap_invoice set total_txn_amount = 1")"
check "direct UPDATE on ap_invoice_line is refused, loudly" "42501" \
  "$(sqlstate "$ALICE" "update druthion_test.ap_invoice_line set line_amount = 1")"

# ⚠️ Reads must be untouched. A lockdown that also broke SELECT would pass every
#    check above and take the whole product down.
check "SELECT still reaches authenticated, RLS-gated" "NO-ERROR" \
  "$(sqlstate "$ALICE" "perform 1 from druthion_test.ar_invoice")"
check "…and it actually returns Alpha's row, not an empty set" "1" \
  "$($PSQL_BIN ${CONN:+"$CONN"} -t -A -c "select set_config('test.auth_uid','$ALICE',false)" -c "set role authenticated" -c "select count(*) from druthion_test.ar_invoice" | tail -1)"
check "the four SELECT grants survive" "4" \
  "$(val "select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace
          cross join lateral aclexplode(c.relacl) a join pg_roles g on g.oid=a.grantee
          where n.nspname='druthion_test' and c.relname in ($TABLES)
            and g.rolname='authenticated' and a.privilege_type='SELECT'")"
check "zero direct INSERT/UPDATE grants remain for authenticated" "0" \
  "$(val "select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace
          cross join lateral aclexplode(c.relacl) a join pg_roles g on g.oid=a.grantee
          where n.nspname='druthion_test' and c.relname in ($TABLES)
            and g.rolname='authenticated' and a.privilege_type in ('INSERT','UPDATE')")"
# ⚠️ The backend must keep working. Revoking from `authenticated` and calling it
#    done would be a different, and much worse, migration.
check "service_role's INSERT/UPDATE is untouched" "8" \
  "$(val "select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace
          cross join lateral aclexplode(c.relacl) a join pg_roles g on g.oid=a.grantee
          where n.nspname='druthion_test' and c.relname in ($TABLES)
            and g.rolname='service_role' and a.privilege_type in ('INSERT','UPDATE')")"
check "the RPC still works with the grants gone" "NO-ERROR" \
  "$(sqlstate "$ALICE" "perform druthion_test.fn_mfin_create_ar_invoice(
      '{\"legalEntityId\":\"00000000-0000-4000-8000-000000000001\",
        \"customerId\":\"00000000-0000-4000-8000-000000000091\",
        \"accountingBookId\":\"00000000-0000-4000-8000-000000000041\",
        \"accountingPeriodId\":\"00000000-0000-4000-8000-000000000031\",
        \"paymentTermId\":\"00000000-0000-4000-8000-000000000051\",
        \"invoiceDate\":\"2026-01-15\",\"dueDate\":\"2026-02-14\"}'::jsonb,
      '[{\"description\":\"Work\",\"quantity\":1,\"unitPrice\":100,\"taxAmount\":0,
         \"projectId\":\"00000000-0000-4000-8000-000000000061\",
         \"revenueAccountId\":\"00000000-0000-4000-8000-000000000081\"}]'::jsonb)")"

# ════════════════════════════════════════════════════════════════════════════
echo "════ C. concurrency — eight real backends racing for a number ════"
# ════════════════════════════════════════════════════════════════════════════
rebuild || exit 1
for i in $(seq 1 8); do
  ( $PSQL_BIN ${CONN:+"$CONN"} -q \
      -c "select set_config('test.auth_uid','$ALICE',false)" \
      -c "set role authenticated" \
      -c "$AR_CREATE" >/dev/null 2>&1 ) &
done
wait
check "eight concurrent creates produced eight invoices" "8" \
      "$(val "select count(*) from druthion_test.ar_invoice")"
check "…each with a DISTINCT number" "8" \
      "$(val "select count(distinct invoice_number) from druthion_test.ar_invoice")"
# ⚠️ Contiguous, not merely distinct. Distinctness alone would also hold if the
#    sequence skipped -- and a skipped invoice number is a question an auditor
#    asks about.
check "…and contiguous: 1001..1008, no gaps" "8" \
      "$(val "select count(*) from druthion_test.ar_invoice
              where invoice_number in ('INV-2026-001001','INV-2026-001002','INV-2026-001003','INV-2026-001004',
                                       'INV-2026-001005','INV-2026-001006','INV-2026-001007','INV-2026-001008')")"

# ── The primitive, raced on its own ─────────────────────────────────────────
# ⚠️ The invoice-level race above CANNOT distinguish a sound primitive from a
#    broken one, because the unique index would refuse a duplicate number and
#    the surviving row count would still look tidy. So the primitive is raced
#    directly, and the numbers it ISSUES are collected and counted.
ISSUE_ONE="insert into druthion_test.issued_probe(n)
  select druthion_test.fn_mfin_issue_document_number(
    ds.organization_id, ds.legal_entity_id, ds.document_type_code, ds.fiscal_year_id)
  from druthion_test.document_sequence ds
  where ds.organization_id = 1 and ds.document_type_code = 'AR_INVOICE'"

race_the_primitive () {   # $1 = how many backends
  run -c "drop table if exists druthion_test.issued_probe" -c "create table druthion_test.issued_probe(n text)" \
      -c "update druthion_test.document_sequence set next_number = 1001 where document_type_code='AR_INVOICE'" >/dev/null
  for _ in $(seq 1 "$1"); do
    ( $PSQL_BIN ${CONN:+"$CONN"} -q -c "$ISSUE_ONE" >/dev/null 2>&1 ) &
  done
  wait
}

race_the_primitive 8
check "the atomic primitive: 8 racing backends, 8 numbers issued" "8" \
      "$(val "select count(*) from druthion_test.issued_probe")"
check "…all 8 DISTINCT" "8" \
      "$(val "select count(distinct n) from druthion_test.issued_probe")"

# ⚠️ THE COUNTERFACTUAL. Replace the one atomic statement with the obvious
#    read-then-write and race the identical eight. If this does NOT collide, the
#    check above proves nothing about the shape of the real function.
#    Parameter names copied verbatim -- see must_run.
if must_run "naive read-then-write numbering" \
     -c "create or replace function druthion_test.fn_mfin_issue_document_number(
           p_organization_id bigint, p_legal_entity_id uuid, p_document_type_code text, p_fiscal_year_id uuid)
         returns text language plpgsql volatile security definer
         set search_path = druthion_test, pg_temp as \$f\$
         declare v_seq_id uuid; v_prefix text; v_pad int; v_n int; v_start date;
         begin
           select ds.id, ds.prefix, ds.padding_length, ds.next_number into v_seq_id, v_prefix, v_pad, v_n
           from druthion_test.document_sequence ds
           where ds.organization_id = p_organization_id and ds.legal_entity_id = p_legal_entity_id
             and ds.document_type_code = p_document_type_code and ds.fiscal_year_id = p_fiscal_year_id;
           perform pg_sleep(0.3);                      -- the window every reviewer's eye slides over
           update druthion_test.document_sequence set next_number = v_n + 1 where id = v_seq_id;
           select fy.start_date into v_start from druthion_test.fiscal_year fy where fy.id = p_fiscal_year_id;
           return btrim(v_prefix) || '-' || to_char(v_start,'YYYY') || '-' || lpad(v_n::text, v_pad, '0');
         end \$f\$;"; then
  race_the_primitive 8
  NAIVE_TOTAL="$(val "select count(*) from druthion_test.issued_probe")"
  NAIVE_DISTINCT="$(val "select count(distinct n) from druthion_test.issued_probe")"
  if [ "$NAIVE_DISTINCT" -lt "$NAIVE_TOTAL" ]; then
    echo "  PASS  ⚠️ counterfactual: read-then-write issued $NAIVE_TOTAL numbers, only $NAIVE_DISTINCT distinct"
  else
    echo "  FAIL  ⚠️ counterfactual did not collide ($NAIVE_TOTAL issued, $NAIVE_DISTINCT distinct)."
    echo "        Either the race did not happen or the atomic form is not what makes the difference."
    FAILURES=$((FAILURES+1))
  fi

  # ⚠️ And the second line of defence, measured: with the broken primitive the
  #    unique index turns a duplicate number into a REFUSED invoice rather than
  #    two invoices sharing one number. Belt and braces, both proven to hold.
  run -c "delete from druthion_test.ar_invoice_line" -c "delete from druthion_test.ar_invoice" \
      -c "update druthion_test.document_sequence set next_number = 1001 where document_type_code='AR_INVOICE'" >/dev/null
  for _ in $(seq 1 6); do
    ( $PSQL_BIN ${CONN:+"$CONN"} -q -c "select set_config('test.auth_uid','$ALICE',false)" \
        -c "set role authenticated" -c "$AR_CREATE" >/dev/null 2>&1 ) &
  done
  wait
  DUP_TOTAL="$(val "select count(*) from druthion_test.ar_invoice")"
  DUP_DISTINCT="$(val "select count(distinct invoice_number) from druthion_test.ar_invoice")"
  check "…and the unique index still refused every duplicate it produced ($DUP_TOTAL invoice(s) survived of 6)" \
        "$DUP_TOTAL" "$DUP_DISTINCT"
fi

# ════════════════════════════════════════════════════════════════════════════
echo "════ D. gaplessness — a refused invoice must not consume a number ════"
# ════════════════════════════════════════════════════════════════════════════
rebuild || exit 1
BEFORE_N="$(val "select next_number from druthion_test.document_sequence where document_type_code='AR_INVOICE' and organization_id=1")"
# Beta's customer inside Alpha's payload: the tenant assert raises AFTER the
# number has already been issued in the same transaction.
BAD="$(sqlstate "$ALICE" "perform druthion_test.fn_mfin_create_ar_invoice(
      '{\"legalEntityId\":\"00000000-0000-4000-8000-000000000001\",
        \"customerId\":\"00000000-0000-4000-8000-000000000092\",
        \"accountingBookId\":\"00000000-0000-4000-8000-000000000041\",
        \"accountingPeriodId\":\"00000000-0000-4000-8000-000000000031\",
        \"paymentTermId\":\"00000000-0000-4000-8000-000000000051\",
        \"invoiceDate\":\"2026-01-15\",\"dueDate\":\"2026-02-14\"}'::jsonb,
      '[{\"description\":\"Work\",\"quantity\":1,\"unitPrice\":100,\"taxAmount\":0,
         \"projectId\":\"00000000-0000-4000-8000-000000000061\",
         \"revenueAccountId\":\"00000000-0000-4000-8000-000000000081\"}]'::jsonb)")"
check "the cross-tenant create was refused" "refused" "$([ "$BAD" != 'NO-ERROR' ] && echo refused || echo accepted)"
check "…and next_number is unchanged: no number was burned" "$BEFORE_N" \
      "$(val "select next_number from druthion_test.document_sequence where document_type_code='AR_INVOICE' and organization_id=1")"
$PSQL_BIN ${CONN:+"$CONN"} -q -c "select set_config('test.auth_uid','$ALICE',false)" -c "set role authenticated" -c "$AR_CREATE" >/dev/null 2>&1
check "…so the next GOOD invoice takes the number the failed one would have" "INV-2026-001001" \
      "$(val "select invoice_number from druthion_test.ar_invoice limit 1")"

# ⚠️ THE COUNTERFACTUAL for the tenant assert. Neuter it and the same payload is
#    ACCEPTED -- an Alpha invoice carrying Beta's customer, written straight
#    through Stage 2A's policies because RLS does not run inside a definer.
rebuild || exit 1
# ⚠️ Parameter names verbatim, and through must_run: a silent refusal here would
#    leave the real assert running and report "the defect does not reproduce".
must_run "neuter fn_mfin_assert_tenant_fk" \
  -c "create or replace function druthion_test.fn_mfin_assert_tenant_fk(
        p_organization_id bigint, p_entity text, p_id uuid)
      returns void language plpgsql stable security definer
      set search_path = druthion_test, pg_temp as \$f\$ begin return; end \$f\$;" || exit 1
NEUTERED="$(sqlstate "$ALICE" "perform druthion_test.fn_mfin_create_ar_invoice(
      '{\"legalEntityId\":\"00000000-0000-4000-8000-000000000001\",
        \"customerId\":\"00000000-0000-4000-8000-000000000092\",
        \"accountingBookId\":\"00000000-0000-4000-8000-000000000041\",
        \"accountingPeriodId\":\"00000000-0000-4000-8000-000000000031\",
        \"paymentTermId\":\"00000000-0000-4000-8000-000000000051\",
        \"invoiceDate\":\"2026-01-15\",\"dueDate\":\"2026-02-14\"}'::jsonb,
      '[{\"description\":\"Work\",\"quantity\":1,\"unitPrice\":100,\"taxAmount\":0,
         \"projectId\":\"00000000-0000-4000-8000-000000000061\",
         \"revenueAccountId\":\"00000000-0000-4000-8000-000000000081\"}]'::jsonb)")"
check "⚠️ counterfactual: without the assert, Beta's customer IS accepted" "NO-ERROR" "$NEUTERED"
check "…and the cross-tenant row really landed (RLS did not stop it)" "1" \
      "$(val "select count(*) from druthion_test.ar_invoice i join druthion_test.customer c on c.id=i.customer_id
              where i.organization_id <> c.organization_id")"

# ════════════════════════════════════════════════════════════════════════════
echo "════ E. idempotency — the migration re-applied over itself ════"
# ════════════════════════════════════════════════════════════════════════════
rebuild || exit 1
ACL_ONCE="$(val "$ACL_SQL")"
RP_ONCE="$(val "select count(*) from druthion_test.acl_restore_point where migration='20260914100000_mfin_invoice_write_contract'")"
REAPPLY_RC=0; { run -f "$MIG" && run -f "$MIG_AUDIT"; } >/dev/null 2>&1 || REAPPLY_RC=$?
check "a second apply succeeds" "0" "$REAPPLY_RC"
check "…and changes nothing in the ACL" "$ACL_ONCE" "$(val "$ACL_SQL")"
# ⚠️ The restore point must NOT grow. A second row per privilege would make the
#    rollback hand back a grant twice, and the second `grant` on a privilege the
#    database never held is how a rollback ends up wider than the start state.
check "…and does not duplicate restore-point rows" "$RP_ONCE" \
      "$(val "select count(*) from druthion_test.acl_restore_point where migration='20260914100000_mfin_invoice_write_contract'")"
check "…and the five unique indexes are still exactly five" "5" \
      "$(val "select count(*) from pg_indexes where schemaname='druthion_test'
              and indexname in ('ar_invoice_entity_number_uq','ap_invoice_entity_vendor_number_uq',
                                'ap_invoice_entity_internal_uq','ar_invoice_line_number_uq','ap_invoice_line_number_uq')")"

# ════════════════════════════════════════════════════════════════════════════
echo "════ F. the rollback ════"
# ════════════════════════════════════════════════════════════════════════════
rebuild || exit 1
# Create an AP invoice so line_purpose actually holds NULLs when the rollback
# tries to restore NOT NULL -- the interesting branch, not the easy one.
$PSQL_BIN ${CONN:+"$CONN"} -q -c "select set_config('test.auth_uid','$ALICE',false)" -c "set role authenticated" \
  -c "select druthion_test.fn_mfin_create_ap_invoice(
     '{\"legalEntityId\":\"00000000-0000-4000-8000-000000000001\",
       \"vendorId\":\"00000000-0000-4000-8000-0000000000a1\",
       \"accountingBookId\":\"00000000-0000-4000-8000-000000000041\",
       \"accountingPeriodId\":\"00000000-0000-4000-8000-000000000031\",
       \"paymentTermId\":\"00000000-0000-4000-8000-000000000051\",
       \"vendorInvoiceNumber\":\"V-900\",
       \"invoiceDate\":\"2026-01-15\",\"dueDate\":\"2026-02-14\"}'::jsonb,
     '[{\"description\":\"Supplies\",\"quantity\":1,\"unitPrice\":10,\"taxAmount\":0,
        \"projectId\":\"00000000-0000-4000-8000-000000000061\",
        \"expenseOrAssetAccountId\":\"00000000-0000-4000-8000-000000000081\"}]'::jsonb)" >/dev/null 2>&1
check "an AP line holding NULL line_purpose exists before the rollback" "1" \
      "$(val "select count(*) from druthion_test.ap_invoice_line where line_purpose is null")"

RB_OUT="$(run -f "$RB_AUDIT" 2>&1; run -f "$RB" 2>&1)"; RB_RC=$?
check "the rollback runs clean" "0" "$RB_RC"
check "the ACL is byte-identical to before the migration" "$BEFORE" "$(val "$ACL_SQL")"
check "all seven functions are gone" "0" \
      "$(val "select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
              where n.nspname='druthion_test' and p.proname in
              ('fn_mfin_create_ar_invoice','fn_mfin_create_ap_invoice','fn_mfin_update_ar_invoice',
               'fn_mfin_update_ap_invoice','fn_mfin_issue_document_number','fn_mfin_assert_tenant_fk',
               'fn_mfin_assert_payload_keys')")"
check "all five unique indexes are gone" "0" \
      "$(val "select count(*) from pg_indexes where schemaname='druthion_test'
              and indexname in ('ar_invoice_entity_number_uq','ap_invoice_entity_vendor_number_uq',
                                'ap_invoice_entity_internal_uq','ar_invoice_line_number_uq','ap_invoice_line_number_uq')")"
# ⚠️ The honest branch: NOT NULL cannot come back over rows the contract wrote,
#    so the column stays nullable and the operator is TOLD, loudly.
check "line_purpose left nullable, because restoring NOT NULL would need an invented value" "YES" \
      "$(val "select case when is_nullable='YES' then 'YES' else 'NO' end from information_schema.columns
              where table_schema='druthion_test' and table_name='ap_invoice_line' and column_name='line_purpose'")"
check "…and the rollback said so, naming the row count" "said" \
      "$(echo "$RB_OUT" | grep -q 'LEFT NULLABLE' && echo said || echo silent)"
check "Stage 2A's twelve policies are untouched" "12" \
      "$(val "select count(*) from pg_policies where schemaname='druthion_test' and tablename in ($TABLES)")"
check "RLS is still enabled on all four" "4" \
      "$(val "select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace
              where n.nspname='druthion_test' and c.relrowsecurity and c.relname in ($TABLES)")"
check "the Stage 1 helper survives — it belongs to an earlier migration" "1" \
      "$(val "select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
              where n.nspname='druthion_test' and p.proname='fn_has_interface_privilege_in_org'")"
check "the restore point is emptied" "0" \
      "$(val "select coalesce((select count(*) from druthion_test.acl_restore_point), 0)" 2>/dev/null || echo 0)"

RB2_RC=0; { run -f "$RB_AUDIT"; run -f "$RB"; } >/dev/null 2>&1 || RB2_RC=$?
check "re-running the rollback is a no-op" "0" "$RB2_RC"
check "…and still did not touch the ACL" "$BEFORE" "$(val "$ACL_SQL")"

# ⚠️ A rollback that cannot be followed by a re-apply is a one-way door. The
#    column is nullable now, so PART 3 must cope with its own previous work.
REAPPLY2_RC=0; { run -f "$MIG" && run -f "$MIG_AUDIT"; } >/dev/null 2>&1 || REAPPLY2_RC=$?
check "the migration re-applies after a rollback (the pair is a true cycle)" "0" "$REAPPLY2_RC"
check "…and the lockdown is back" "0" \
      "$(val "select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace
              cross join lateral aclexplode(c.relacl) a join pg_roles g on g.oid=a.grantee
              where n.nspname='druthion_test' and c.relname in ($TABLES)
                and g.rolname='authenticated' and a.privilege_type in ('INSERT','UPDATE')")"

echo
if [ "$FAILURES" -eq 0 ]; then
  echo "════ Stage 2B verify: ALL CHECKS PASSED ════"
else
  echo "════ Stage 2B verify: $FAILURES CHECK(S) FAILED ════"
fi
exit $FAILURES
