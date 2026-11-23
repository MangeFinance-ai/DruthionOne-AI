#!/usr/bin/env bash
# Stage 2C.1 settlement write contract — end-to-end proof.
#
# The behaviour of the applied state lives in settlement_write_contract_test.sql
# and is invoked from here. Everything in THIS file needs something a single SQL
# script cannot provide:
#
#   - ⚠️ THE REAL CONCURRENCY RACE, which needs TWO BACKENDS. One session holds
#     an open transaction while the other blocks on the same invoice row. A
#     sequential pair of calls in one session proves nothing about locking: the
#     second call would see the first one's own uncommitted rows and be refused
#     by ordinary arithmetic, with or without FOR UPDATE.
#   - ⚠️ THE COUNTERFACTUALS, which need the migration to be a DIFFERENT
#     migration. Each mutation below is applied to a freshly rebuilt database
#     and must make something go red. A suite that stays green against a broken
#     contract is not testing the contract.
#   - the ROLLBACK, which needs committed state on both sides of it;
#   - idempotency, and the apply -> rollback -> apply cycle;
#   - the PREFLIGHT refusals, which by definition happen instead of an apply.
#
# Usage:  ./settlement_write_contract_verify.sh "<psql connection string>"
#
# ⚠️ DESTRUCTIVE. It drops and rebuilds schema `druthion_test` many times over.
#    Point it at a scratch database, never at anything you care about.
set -uo pipefail

PSQL_BIN="${PSQL_BIN:-psql}"
CONN="${1:-}"
HERE="$(cd "$(dirname "$0")" && pwd)"
MIGDIR="$HERE/../migrations"
FIX="$HERE/settlement_write_contract_fixture.sql"
SUITE="$HERE/settlement_write_contract_test.sql"
MIG="$MIGDIR/20260916100000_mfin_settlement_write_contract.sql"
RB="$HERE/../rollbacks/20260916100000_mfin_settlement_write_contract_rollback.sql"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

CHAIN=(
  "$MIGDIR/20260913200000_mfin_transaction_rls.sql"
  "$MIGDIR/20260914100000_mfin_invoice_write_contract.sql"
  "$MIGDIR/20260915090000_mfin_settlement_write_lockdown.sql"
  "$MIGDIR/20260915100000_mfin_ar_settlement_interface_correction.sql"
)

SETTLEMENT="'payment','payment_allocation','receipt','receipt_allocation'"

run()  { $PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q -f "$1" >/dev/null 2>&1; }
runv() { $PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q -f "$1" 2>&1; }
val()  { $PSQL_BIN ${CONN:+"$CONN"} -t -A -c "$1" 2>/dev/null; }

check () { if [ "$2" = "$3" ]; then echo "  PASS  $1"
  else echo "  FAIL  $1"; echo "        expected: $2"; echo "        actual:   $3"; FAILURES=$((FAILURES+1)); fi; }

note () { echo "  PASS  $1"; }
bad  () { echo "  FAIL  $1"; FAILURES=$((FAILURES+1)); }

# Rebuilds the database to the state Stage 2C.1 is applied on top of.
# $1 (optional) — an alternative 2C.1 file to apply instead of the real one.
setup () {
  local final="${1:-$MIG}" f
  run "$FIX" || { echo "  FAIL  fixture did not apply"; exit 1; }
  for f in "${CHAIN[@]}"; do
    run "$f" || { echo "  FAIL  $f did not apply"; exit 1; }
  done
  run "$final"
}

# ============================================================================
# ⚠️ THE RACE FIXTURE: ONE INVOICE, TWO SEPARATE RECEIPTS.
#
#    Two allocations from the SAME receipt would contend on the receipt's own
#    FOR UPDATE and serialise for the wrong reason -- the test would pass even
#    if the invoice were never locked at all. Two different receipts share
#    exactly one row: the invoice. That is the lock under test.
# ============================================================================
race_setup () {
  $PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q >/dev/null 2>&1 <<'SQL'
drop table if exists public.race_ids;
create table public.race_ids (k text primary key, v uuid);
-- ⚠️ The probes below read these ids while signed in as `authenticated`, which
--    holds nothing on `public` by default. Without this grant the allocation
--    fails on the id lookup and the counterfactual reports "no over-allocation"
--    for a reason that has nothing to do with the contract.
grant usage on schema public to authenticated;
grant select on public.race_ids to authenticated;
do $$
declare
  ALICE constant text := 'aaaaaaaa-0000-4000-8000-00000000000a';
  LE1A  constant text := '00000000-0000-4000-8000-0000000001a1';
  P1A   constant text := '00000000-0000-4000-8000-0000000004a1';
  BK1A  constant text := '00000000-0000-4000-8000-0000000005a1';
  AC1A  constant text := '00000000-0000-4000-8000-0000000007a1';
  RV1A  constant text := '00000000-0000-4000-8000-0000000007a9';
  C1A   constant text := '00000000-0000-4000-8000-0000000008a1';
  PT1   constant text := '00000000-0000-4000-8000-00000000000a';
  PJ1   constant text := '00000000-0000-4000-8000-00000000000c';
  v_inv uuid; v_r1 uuid; v_r2 uuid;
begin
  perform set_config('role', 'authenticated', true);
  perform set_config('test.auth_uid', ALICE, true);

  v_inv := druthion_test.fn_mfin_create_ar_invoice(
    jsonb_build_object('legalEntityId',LE1A,'customerId',C1A,'accountingBookId',BK1A,
      'accountingPeriodId',P1A,'paymentTermId',PT1,'invoiceDate','2026-01-05',
      'dueDate','2026-02-04','transactionCurrencyCode','USD'),
    jsonb_build_array(jsonb_build_object('description','Race','quantity','1',
      'unitPrice','100.0000','projectId',PJ1,'revenueAccountId',RV1A)));

  v_r1 := druthion_test.fn_mfin_create_receipt(jsonb_build_object(
    'legalEntityId',LE1A,'customerId',C1A,'accountingBookId',BK1A,'accountingPeriodId',P1A,
    'receiptDate','2026-01-10','transactionCurrencyCode','USD','transactionAmount','100.0000',
    'paymentMethodCode','BANK_TRANSFER','bankOrCashAccountId',AC1A,'referenceNumber','R1'));
  v_r2 := druthion_test.fn_mfin_create_receipt(jsonb_build_object(
    'legalEntityId',LE1A,'customerId',C1A,'accountingBookId',BK1A,'accountingPeriodId',P1A,
    'receiptDate','2026-01-10','transactionCurrencyCode','USD','transactionAmount','100.0000',
    'paymentMethodCode','BANK_TRANSFER','bankOrCashAccountId',AC1A,'referenceNumber','R2'));

  perform set_config('role', 'none', true);
  insert into public.race_ids values ('inv', v_inv), ('r1', v_r1), ('r2', v_r2);
end $$;
SQL
}

# Runs the two-backend race. Echoes "<A-exit> <B-exit>".
race_run () {
  local inv r1 r2
  inv="$(val "select v from public.race_ids where k='inv'")"
  r1="$(val "select v from public.race_ids where k='r1'")"
  r2="$(val "select v from public.race_ids where k='r2'")"

  # Session A: allocate 80 and HOLD the transaction open for 4 seconds.
  $PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q >"$TMP/a.log" 2>&1 <<SQL &
set role authenticated;
select set_config('test.auth_uid','aaaaaaaa-0000-4000-8000-00000000000a',false);
begin;
select druthion_test.fn_mfin_allocate_receipt(
  jsonb_build_object('receiptId','$r1','arInvoiceId','$inv',
                     'allocationAmount','80.0000','allocationDate','2026-01-20'));
select pg_sleep(4);
commit;
SQL
  local apid=$!

  # Session B: start while A still holds the invoice, and allocate 80 too.
  sleep 1
  $PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q >"$TMP/b.log" 2>&1 <<SQL
set role authenticated;
select set_config('test.auth_uid','aaaaaaaa-0000-4000-8000-00000000000a',false);
begin;
select druthion_test.fn_mfin_allocate_receipt(
  jsonb_build_object('receiptId','$r2','arInvoiceId','$inv',
                     'allocationAmount','80.0000','allocationDate','2026-01-20'));
commit;
SQL
  local brc=$?
  wait $apid; local arc=$?
  echo "$arc $brc"
}

race_sum () { val "select coalesce(sum(allocated_txn_amount),0)::text from druthion_test.receipt_allocation ra join public.race_ids ri on ri.k='inv' and ri.v = ra.ar_invoice_id where ra.status='ACTIVE'"; }
race_total () { val "select total_txn_amount::text from druthion_test.ar_invoice i join public.race_ids ri on ri.k='inv' and ri.v = i.id"; }
race_paid () { val "select paid_txn_amount::text from druthion_test.ar_invoice i join public.race_ids ri on ri.k='inv' and ri.v = i.id"; }
race_outstanding () { val "select outstanding_txn_amount::text from druthion_test.ar_invoice i join public.race_ids ri on ri.k='inv' and ri.v = i.id"; }

echo "════ PHASE 1 — apply the chain and prove the applied state ════"
setup
check "the four RPCs exist" "4" \
  "$(val "select count(*) from unnest(array['fn_mfin_create_receipt(jsonb)','fn_mfin_create_payment(jsonb)','fn_mfin_allocate_receipt(jsonb)','fn_mfin_allocate_payment(jsonb)']) f where to_regprocedure('druthion_test.'||f) is not null;")"
check "accounting_book_id is NOT NULL on both parents" "2" \
  "$(val "select count(*) from information_schema.columns where table_schema='druthion_test' and column_name='accounting_book_id' and table_name in ('receipt','payment') and is_nullable='NO';")"
check "⚠️ the lockdown is still shut — no direct settlement write" "0" \
  "$(val "select count(*) from unnest(array['payment','payment_allocation','receipt','receipt_allocation']) t cross join unnest(array['INSERT','UPDATE','DELETE']) p where has_table_privilege('authenticated','druthion_test.'||quote_ident(t),p);")"
check "SELECT survived on all four" "4" \
  "$(val "select count(*) from unnest(array[$SETTLEMENT]) t where has_table_privilege('authenticated','druthion_test.'||quote_ident(t),'SELECT');")"
check "Stage 2A's 24 policies are intact" "24" \
  "$(val "select count(*) from pg_policies where schemaname='druthion_test' and tablename in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',$SETTLEMENT);")"
check "Stage 2C.0 is intact — 6 AR settlement policies name MFIN_MI_PAYMENT" "6" \
  "$(val "select count(*) from pg_policies where schemaname='druthion_test' and tablename in ('receipt','receipt_allocation') and (coalesce(qual,'')||' '||coalesce(with_check,'')) like '%MFIN_MI_PAYMENT%';")"

echo
echo "════ PHASE 2 — behaviour suite ════"
SUITE_OUT="$(runv "$SUITE")"; SUITE_RC=$?
echo "$SUITE_OUT" | grep -E "FAIL |════|green" | sed 's/^NOTICE:  //' | sed 's/^/  /'
if [ $SUITE_RC -ne 0 ]; then
  echo "$SUITE_OUT" | grep -E "ERROR" | sed 's/^/        /'
  bad "behaviour suite did not exit clean"
else
  note "behaviour suite exit 0"
fi

echo
echo "════ PHASE 3 — idempotency and the rollback round trip ════"
FN_ONCE="$(val "select string_agg(p.proname||':'||md5(p.prosrc), ',' order by p.proname) from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='druthion_test' and p.proname like 'fn_mfin_%';")"
run "$MIG" && note "a second apply succeeded" || bad "the second apply errored"
check "every function body is byte-identical after the second apply" "$FN_ONCE" \
  "$(val "select string_agg(p.proname||':'||md5(p.prosrc), ',' order by p.proname) from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='druthion_test' and p.proname like 'fn_mfin_%';")"

run "$RB" && note "the rollback applied against the empty settlement tables" || bad "the rollback errored"
check "rollback removed all four RPCs" "0" \
  "$(val "select count(*) from unnest(array['fn_mfin_create_receipt(jsonb)','fn_mfin_create_payment(jsonb)','fn_mfin_allocate_receipt(jsonb)','fn_mfin_allocate_payment(jsonb)']) f where to_regprocedure('druthion_test.'||f) is not null;")"
check "⚠️ rollback did NOT reopen direct writes" "0" \
  "$(val "select count(*) from unnest(array[$SETTLEMENT]) t cross join unnest(array['INSERT','UPDATE','DELETE']) p where has_table_privilege('authenticated','druthion_test.'||quote_ident(t),p);")"
check "rollback left Stage 2C.0's 6 policies alone" "6" \
  "$(val "select count(*) from pg_policies where schemaname='druthion_test' and tablename in ('receipt','receipt_allocation') and (coalesce(qual,'')||' '||coalesce(with_check,'')) like '%MFIN_MI_PAYMENT%';")"
check "rollback left Stage 2B's invoice RPC alone" "1" \
  "$(val "select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='druthion_test' and p.proname='fn_mfin_create_ar_invoice';")"
run "$MIG" && note "apply -> rollback -> apply lands on a working contract" || bad "the re-apply errored"

echo
echo "════ PHASE 4 — ⚠️ THE PREFLIGHT REFUSALS ════"
# 4a. Settlement data present.
race_setup
OUT="$(runv "$MIG")"
if echo "$OUT" | grep -q "holds 1 row(s)\|holds .* row(s)"; then
  note "2C.1 refuses to re-apply while settlement rows exist (NOT NULL + CHECKs cannot be added)"
else
  bad "2C.1 did not refuse against populated settlement tables"
fi
OUT="$(runv "$RB")"
if echo "$OUT" | grep -q "Settlement data exists"; then
  note "the rollback refuses while settlement rows exist (it would drop the book anchor)"
else
  bad "the rollback did not refuse against populated settlement tables"
fi

# 4b. Stage 2C.0 absent.
run "$FIX"; for f in "$MIGDIR/20260913200000_mfin_transaction_rls.sql" \
                     "$MIGDIR/20260914100000_mfin_invoice_write_contract.sql" \
                     "$MIGDIR/20260915090000_mfin_settlement_write_lockdown.sql"; do run "$f"; done
OUT="$(runv "$MIG")"
if echo "$OUT" | grep -q "Expected 6 receipt policies naming MFIN_MI_PAYMENT"; then
  note "⚠️ 2C.1 refuses without Stage 2C.0 — the RPC would authorize on a code RLS does not use"
else
  bad "2C.1 applied without Stage 2C.0; the RPC and the policies would disagree"
fi

echo
echo "════ PHASE 5 — ⚠️ THE REAL TWO-CONNECTION RACE (correct contract) ════"
echo "        invoice outstanding 100; two backends, two receipts, 80 each"
setup
race_setup
read -r ARC BRC <<<"$(race_run)"
SUM="$(race_sum)"; TOTAL="$(race_total)"; PAID="$(race_paid)"; OUT_AMT="$(race_outstanding)"
echo "        session A exit=$ARC   session B exit=$BRC   allocated=$SUM of $TOTAL"
if [ "$ARC" -eq 0 ] && [ "$BRC" -ne 0 ]; then
  note "exactly one session committed; the other was refused after it woke"
else
  bad "expected A to succeed and B to fail; got A=$ARC B=$BRC"
fi
if grep -q "more than this invoice has outstanding" "$TMP/b.log"; then
  note "⚠️ session B blocked, RE-READ on waking, and was refused on the fresh figure"
else
  bad "session B's refusal did not come from the invoice-outstanding rule"
  sed 's/^/        /' "$TMP/b.log" | head -5
fi
check "only the winning 80 was ever written -- the loser wrote nothing" "80.0000" "$SUM"
check "final paid <= total" "80.0000" "$PAID"
check "final outstanding >= 0" "20.0000" "$OUT_AMT"

echo
echo "════ PHASE 6 — ⚠️ COUNTERFACTUAL: remove FOR UPDATE ════"
echo "        the same race, against a contract that does not lock"
sed 's/ for update;/;/g' "$MIG" > "$TMP/no_lock.sql"
check "the mutation really removed the locks" "0" \
  "$(grep -c 'for update;' "$TMP/no_lock.sql" || true)"
setup "$TMP/no_lock.sql"
race_setup
read -r ARC BRC <<<"$(race_run)"
SUM="$(race_sum)"; TOTAL="$(race_total)"
echo "        session A exit=$ARC   session B exit=$BRC   allocated=$SUM of $TOTAL"
if [ "$ARC" -eq 0 ] && [ "$BRC" -eq 0 ] && [ "${SUM%.*}" -gt "${TOTAL%.*}" ]; then
  note "⚠️ BOTH sessions committed and the invoice is allocated $SUM against a total of $TOTAL"
  note "   -> FOR UPDATE is what prevents the stale read. It is load-bearing."
else
  bad "removing FOR UPDATE did not reproduce the over-allocation (A=$ARC B=$BRC sum=$SUM total=$TOTAL) -- this counterfactual proves nothing as written"
fi

echo
echo "════ PHASE 7 — ⚠️ COUNTERFACTUAL: remove the parent-remaining validation ════"
sed 's/if v_amount > v_remaining then/if false then/g' "$MIG" > "$TMP/no_parent.sql"
setup "$TMP/no_parent.sql"
OVER="$($PSQL_BIN ${CONN:+"$CONN"} -t -A 2>&1 <<'SQL'
do $$
declare
  ALICE constant text := 'aaaaaaaa-0000-4000-8000-00000000000a';
  LE1A  constant text := '00000000-0000-4000-8000-0000000001a1';
  P1A   constant text := '00000000-0000-4000-8000-0000000004a1';
  BK1A  constant text := '00000000-0000-4000-8000-0000000005a1';
  AC1A  constant text := '00000000-0000-4000-8000-0000000007a1';
  RV1A  constant text := '00000000-0000-4000-8000-0000000007a9';
  C1A   constant text := '00000000-0000-4000-8000-0000000008a1';
  PT1   constant text := '00000000-0000-4000-8000-00000000000a';
  PJ1   constant text := '00000000-0000-4000-8000-00000000000c';
  i1 uuid; i2 uuid; rc uuid; applied numeric;
begin
  perform set_config('role','authenticated',true);
  perform set_config('test.auth_uid',ALICE,true);
  i1 := druthion_test.fn_mfin_create_ar_invoice(
    jsonb_build_object('legalEntityId',LE1A,'customerId',C1A,'accountingBookId',BK1A,'accountingPeriodId',P1A,
      'paymentTermId',PT1,'invoiceDate','2026-01-05','dueDate','2026-02-04','transactionCurrencyCode','USD'),
    jsonb_build_array(jsonb_build_object('description','A','quantity','1','unitPrice','100.0000','projectId',PJ1,'revenueAccountId',RV1A)));
  i2 := druthion_test.fn_mfin_create_ar_invoice(
    jsonb_build_object('legalEntityId',LE1A,'customerId',C1A,'accountingBookId',BK1A,'accountingPeriodId',P1A,
      'paymentTermId',PT1,'invoiceDate','2026-01-05','dueDate','2026-02-04','transactionCurrencyCode','USD'),
    jsonb_build_array(jsonb_build_object('description','B','quantity','1','unitPrice','100.0000','projectId',PJ1,'revenueAccountId',RV1A)));
  -- a receipt of 10 applied twice at 10 -> 20 out of 10
  rc := druthion_test.fn_mfin_create_receipt(jsonb_build_object(
    'legalEntityId',LE1A,'customerId',C1A,'accountingBookId',BK1A,'accountingPeriodId',P1A,
    'receiptDate','2026-01-10','transactionCurrencyCode','USD','transactionAmount','10.0000',
    'paymentMethodCode','CASH','bankOrCashAccountId',AC1A,'referenceNumber','X'));
  perform druthion_test.fn_mfin_allocate_receipt(jsonb_build_object('receiptId',rc,'arInvoiceId',i1,'allocationAmount','10.0000','allocationDate','2026-01-20'));
  perform druthion_test.fn_mfin_allocate_receipt(jsonb_build_object('receiptId',rc,'arInvoiceId',i2,'allocationAmount','10.0000','allocationDate','2026-01-20'));
  perform set_config('role','none',true);
  select coalesce(sum(allocated_txn_amount),0) into applied from druthion_test.receipt_allocation where receipt_id = rc;
  raise notice 'PARENT_APPLIED=%', applied;
end $$;
SQL
)"
if echo "$OVER" | grep -q "PARENT_APPLIED=20.0000"; then
  note "⚠️ a receipt of 10 was applied twice for 20 -- the parent-remaining check is load-bearing"
else
  bad "removing the parent-remaining check did not over-apply the receipt"
  echo "$OVER" | sed 's/^/        /' | head -5
fi
SUITE_OUT="$(runv "$SUITE")"
if [ $? -ne 0 ]; then note "and the behaviour suite goes RED against it"
else bad "the behaviour suite stayed green with the parent-remaining check removed"; fi

echo
echo "════ PHASE 8 — ⚠️ COUNTERFACTUAL: remove the invoice-remaining validation ════"
# Stage one: the validation alone. The recompute's own guard should still fire,
# which is worth showing -- it is the second line of defence, not the first.
sed 's/if v_amount > v_outstanding then/if false then/g' "$MIG" > "$TMP/no_invoice.sql"
setup "$TMP/no_invoice.sql"
race_setup
OUT="$($PSQL_BIN ${CONN:+"$CONN"} -t -A -c "set role authenticated" \
        -c "select set_config('test.auth_uid','aaaaaaaa-0000-4000-8000-00000000000a',false)" \
        -c "select druthion_test.fn_mfin_allocate_receipt(jsonb_build_object('receiptId',(select v from public.race_ids where k='r1'),'arInvoiceId',(select v from public.race_ids where k='inv'),'allocationAmount','100.0000','allocationDate','2026-01-20'))" 2>&1)"
if echo "$OUT" | grep -q "over-allocated"; then
  note "the recompute's own invariant catches it -- a second net, and it names an INTERNAL error"
else
  note "note: allocation of 100 against 100 outstanding is legitimate; escalating"
fi
# Stage two: remove the recompute guard too, and show real over-allocation.
sed -e 's/if v_amount > v_outstanding then/if false then/g' \
    -e 's/if v_paid > v_total then/if false then/g' "$MIG" > "$TMP/no_invoice2.sql"
setup "$TMP/no_invoice2.sql"
race_setup
$PSQL_BIN ${CONN:+"$CONN"} -q -c "set role authenticated" \
  -c "select set_config('test.auth_uid','aaaaaaaa-0000-4000-8000-00000000000a',false)" \
  -c "select druthion_test.fn_mfin_allocate_receipt(jsonb_build_object('receiptId',(select v from public.race_ids where k='r1'),'arInvoiceId',(select v from public.race_ids where k='inv'),'allocationAmount','100.0000','allocationDate','2026-01-20'))" >/dev/null 2>&1
$PSQL_BIN ${CONN:+"$CONN"} -q -c "set role authenticated" \
  -c "select set_config('test.auth_uid','aaaaaaaa-0000-4000-8000-00000000000a',false)" \
  -c "select druthion_test.fn_mfin_allocate_receipt(jsonb_build_object('receiptId',(select v from public.race_ids where k='r2'),'arInvoiceId',(select v from public.race_ids where k='inv'),'allocationAmount','100.0000','allocationDate','2026-01-20'))" >/dev/null 2>&1
SUM="$(race_sum)"; TOTAL="$(race_total)"; OUT_AMT="$(race_outstanding)"
if [ "${SUM%.*}" -gt "${TOTAL%.*}" ]; then
  note "⚠️ the invoice is allocated $SUM against a total of $TOTAL, outstanding $OUT_AMT"
  note "   -> the invoice-remaining check is load-bearing, and the recompute guard backs it"
else
  bad "removing both invoice checks did not over-allocate (sum=$SUM total=$TOTAL)"
fi
runv "$SUITE" >/dev/null 2>&1
if [ $? -ne 0 ]; then note "and the behaviour suite goes RED against it"
else bad "the behaviour suite stayed green with the invoice checks removed"; fi

echo
echo "════ PHASE 9 — ⚠️ COUNTERFACTUAL: remove the balance recomputation ════"
sed 's/^  perform druthion_test.fn_mfin_recompute_ar_invoice_settlement(v_invoice_id);/  -- recompute deliberately removed/' "$MIG" > "$TMP/no_recompute.sql"
check "the mutation really removed the AR recompute call" "0" \
  "$(grep -c '^  perform druthion_test.fn_mfin_recompute_ar_invoice_settlement(v_invoice_id);' "$TMP/no_recompute.sql" || true)"
setup "$TMP/no_recompute.sql"
runv "$SUITE" >/dev/null 2>&1
if [ $? -ne 0 ]; then
  note "⚠️ the behaviour suite goes RED — the invoice balance is never written"
else
  bad "the suite stayed green without the recomputation; the balance tests prove nothing"
fi

echo
echo "════ PHASE 10 — ⚠️ COUNTERFACTUAL: revert the AR entitlement to MFIN_MI_RECEIPT ════"
setup
run "$HERE/../rollbacks/20260915100000_mfin_ar_settlement_interface_correction_rollback.sql"
check "the policies are back on MFIN_MI_RECEIPT" "6" \
  "$(val "select count(*) from pg_policies where schemaname='druthion_test' and tablename in ('receipt','receipt_allocation') and (coalesce(qual,'')||' '||coalesce(with_check,'')) like '%MFIN_MI_RECEIPT%';")"
runv "$SUITE" >/dev/null 2>&1
if [ $? -ne 0 ]; then
  note "⚠️ the behaviour suite goes RED — the RPC would authorize on a code RLS no longer uses"
else
  bad "the suite stayed green with the AR entitlement reverted; the 2C.0 regression is not covered"
fi

echo
echo "════ PHASE 11 — ⚠️ COUNTERFACTUAL: reopen the direct-write lockdown ════"
setup
$PSQL_BIN ${CONN:+"$CONN"} -q -c "grant insert, update, delete on druthion_test.receipt, druthion_test.receipt_allocation, druthion_test.payment, druthion_test.payment_allocation to authenticated;" >/dev/null 2>&1
check "the grants really came back" "12" \
  "$(val "select count(*) from unnest(array[$SETTLEMENT]) t cross join unnest(array['INSERT','UPDATE','DELETE']) p where has_table_privilege('authenticated','druthion_test.'||quote_ident(t),p);")"
runv "$SUITE" >/dev/null 2>&1
if [ $? -ne 0 ]; then
  note "⚠️ the security suite goes RED — every 42501 probe would otherwise pass silently"
else
  bad "the suite stayed green with direct writes reopened; the lockdown is not covered"
fi

echo
echo "════ leaving the database in the correct applied state ════"
setup
runv "$SUITE" >/dev/null 2>&1 && note "final state re-verified green" || bad "final state is not green"

echo
if [ "$FAILURES" -eq 0 ]; then
  echo "════ SETTLEMENT WRITE CONTRACT VERIFIED ════"
else
  echo "════ $FAILURES CHECK(S) FAILED ════"
fi
exit $(( FAILURES > 0 ? 1 : 0 ))
