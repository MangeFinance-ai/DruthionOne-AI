#!/usr/bin/env bash
# Stage 2A — end-to-end proof of all sixteen required properties.
#
# Tests 1-12 and 16 are behaviour and live in mfin_transaction_rls_test.sql.
# Tests 13-15 need REAL COMMITTED STATE on both sides of a rollback, so they
# live here. So does the PART 3 data gate, which must be proved to ABORT — and a
# migration that aborts cannot be tested from inside itself.
#
# Usage:  ./mfin_transaction_rls_verify.sh "<psql connection string>"
set -uo pipefail

PSQL_BIN="${PSQL_BIN:-psql}"
CONN="${1:-}"
HERE="$(cd "$(dirname "$0")" && pwd)"
MIG="$HERE/../migrations/20260913200000_mfin_transaction_rls.sql"
RB="$HERE/../rollbacks/20260913200000_mfin_transaction_rls_rollback.sql"
FAILURES=0

run() { $PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q "$@"; }
val() { $PSQL_BIN ${CONN:+"$CONN"} -t -A -c "$1"; }

TABLES="'ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line','payment','payment_allocation','receipt','receipt_allocation'"

# The full ACL over the eight, every privilege and grantee, as one string.
ACL_SQL="select coalesce(string_agg(c.relname||':'||coalesce(g.rolname,'PUBLIC')||':'||a.privilege_type, ',' order by c.relname, coalesce(g.rolname,'PUBLIC'), a.privilege_type), '<none>')
 from pg_class c join pg_namespace n on n.oid=c.relnamespace
 cross join lateral aclexplode(c.relacl) a left join pg_roles g on g.oid=a.grantee
 where n.nspname='druthion_test' and c.relname in ($TABLES);"

check () { if [ "$2" = "$3" ]; then echo "  PASS  $1"
  else echo "  FAIL  $1"; echo "        expected: $2"; echo "        actual:   $3"; FAILURES=$((FAILURES+1)); fi; }

echo "════ setup ════"
run -f "$HERE/mfin_transaction_rls_fixture.sql" >/dev/null || exit 1
BEFORE="$(val "$ACL_SQL")"

echo "════ ⚠️ PART 3 data gate — the migration must ABORT on a cross-tenant allocation ════"
# ⚠️ Proved BEFORE the clean apply, and rolled back afterwards. A migration that
#    silently hid pre-existing inconsistent financial data would pass every other
#    test in this file, which is exactly why this one exists.
run -c "insert into druthion_test.payment_allocation (payment_id, ap_invoice_id, allocated_txn_amount)
        select p.id, i.id, 1 from druthion_test.payment p, druthion_test.ap_invoice i
        where p.organization_id=1 and i.organization_id=2;" >/dev/null
GATE_OUT="$($PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q -f "$MIG" 2>&1)"
if echo "$GATE_OUT" | grep -q "ABORTED:.*payment_allocation row(s) join a payment and an AP invoice in DIFFERENT organizations"; then
  echo "  PASS  refuses a cross-tenant payment_allocation, and names the offending ids"
  echo "$GATE_OUT" | grep -o "Offending ids: [0-9a-f-]*" | head -1 | sed 's/^/        /'
else
  echo "  FAIL  the data gate did not abort on a cross-tenant payment_allocation"; FAILURES=$((FAILURES+1))
fi
check "nothing was created by the aborted run" "0" \
      "$(val "select count(*) from pg_policies where schemaname='druthion_test' and tablename in ($TABLES);")"
run -c "delete from druthion_test.payment_allocation pa using druthion_test.payment p, druthion_test.ap_invoice i
        where pa.payment_id=p.id and pa.ap_invoice_id=i.id and p.organization_id<>i.organization_id;" >/dev/null

# The receipt mirror.
run -c "insert into druthion_test.receipt_allocation (receipt_id, ar_invoice_id, allocated_txn_amount)
        select r.id, i.id, 1 from druthion_test.receipt r, druthion_test.ar_invoice i
        where r.organization_id=1 and i.organization_id=2;" >/dev/null
# ⚠️ Captured to a variable BEFORE grepping, exactly as the payment gate above
#    does. `psql -f "$MIG" | grep -q` under `set -o pipefail` returns PSQL's exit
#    status, not grep's — and psql exits non-zero precisely when the gate fires,
#    so the pipeline form reports FAIL on the run that PASSES.
GATE_OUT="$($PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q -f "$MIG" 2>&1)"
if echo "$GATE_OUT" | grep -q "ABORTED:.*receipt_allocation row(s) join a receipt and an AR invoice in DIFFERENT organizations"; then
  echo "  PASS  refuses a cross-tenant receipt_allocation, and names the offending ids"
  echo "$GATE_OUT" | grep -o "Offending ids: [0-9a-f-]*" | head -1 | sed 's/^/        /'
else
  echo "  FAIL  the data gate did not abort on a cross-tenant receipt_allocation"; FAILURES=$((FAILURES+1))
fi
run -c "delete from druthion_test.receipt_allocation ra using druthion_test.receipt r, druthion_test.ar_invoice i
        where ra.receipt_id=r.id and ra.ar_invoice_id=i.id and r.organization_id<>i.organization_id;" >/dev/null

echo "════ forward ════"
run -f "$MIG" >/dev/null || exit 1
AFTER="$(val "$ACL_SQL")"
check "24 policies created over the 8 tables" "24" \
      "$(val "select count(*) from pg_policies where schemaname='druthion_test' and tablename in ($TABLES);")"

echo "════ properties 1-12, 16 (behaviour) ════"
$PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q -f "$HERE/mfin_transaction_rls_test.sql" 2>&1 \
  | sed -n 's/^\(psql:[^ ]* \)\?NOTICE:  \(PASS\|FAIL\)/  \2/p'
[ "${PIPESTATUS[0]}" -eq 0 ] || { echo "  FAIL  the behaviour suite raised"; FAILURES=$((FAILURES+1)); }

echo "════ 13. DELETE raises 42501 for authenticated on all 8 ════"
for T in ar_invoice ar_invoice_line ap_invoice ap_invoice_line payment payment_allocation receipt receipt_allocation; do
  OUT="$(val "do \$\$
    declare v int; begin
      set local role authenticated;
      set local test.auth_uid = 'aaaaaaaa-0000-4000-8000-00000000000a';
      begin
        delete from druthion_test.$T;
        get diagnostics v = ROW_COUNT;
        reset role;
        raise notice '%', case when v>0 then 'DELETED' else 'ZERO' end;
      exception when insufficient_privilege then reset role; raise notice 'RAISED';
      end;
    end \$\$;" 2>&1 | grep -oE 'RAISED|ZERO|DELETED' | head -1)"
  # ⚠️ 'ZERO' is the failure this decision exists to prevent: a delete refused by
  #    a missing POLICY succeeds silently, and a client reads that as success.
  check "$T delete RAISES (not silent zero rows)" "RAISED" "$OUT"
done

echo "════ 14. service_role DELETE survives, and still works ════"
check "service_role holds DELETE on all 8" "8" \
      "$(val "select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace
              cross join lateral aclexplode(c.relacl) a join pg_roles g on g.oid=a.grantee
              where n.nspname='druthion_test' and a.privilege_type='DELETE' and g.rolname='service_role'
                and c.relname in ($TABLES);")"
check "authenticated holds DELETE on none" "0" \
      "$(val "select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace
              cross join lateral aclexplode(c.relacl) a join pg_roles g on g.oid=a.grantee
              where n.nspname='druthion_test' and a.privilege_type='DELETE' and g.rolname='authenticated'
                and c.relname in ($TABLES);")"
check "service_role can actually still delete" "DELETED" \
      "$(val "do \$\$ declare v int; begin
                set local role service_role;
                delete from druthion_test.payment_allocation;
                get diagnostics v = ROW_COUNT; reset role;
                raise notice '%', case when v>0 then 'DELETED' else 'ZERO' end;
              end \$\$;" 2>&1 | grep -oE 'DELETED|ZERO' | head -1)"

echo "════ idempotency ════"
run -f "$MIG" >/dev/null || exit 1
check "second apply leaves 24 policies" "24" \
      "$(val "select count(*) from pg_policies where schemaname='druthion_test' and tablename in ($TABLES);")"
check "second apply leaves the ACL unchanged" "$AFTER" "$(val "$ACL_SQL")"
check "restore point still holds exactly the 8 DELETE revocations" "8" \
      "$(val "select count(*) from druthion_test.acl_restore_point where change='REVOKED' and privilege='DELETE';")"
# ⚠️ The fixture already granted select/insert/update to authenticated, so this
#    migration ADDED none of them. Recording one anyway would make the rollback
#    revoke a grant that pre-dated the migration — the exact defect this table
#    was introduced to fix.
check "nothing recorded as GRANTED — those three already existed" "0" \
      "$(val "select count(*) from druthion_test.acl_restore_point where change='GRANTED';")"

echo "════ 15. rollback restores the exact previous ACLs ════"
run -f "$RB" >/dev/null || exit 1
check "ACL restored byte for byte" "$BEFORE" "$(val "$ACL_SQL")"
check "all 24 policies dropped" "0" \
      "$(val "select count(*) from pg_policies where schemaname='druthion_test' and tablename in ($TABLES);")"
check "restore point dropped" "" \
      "$(val "select to_regclass('druthion_test.acl_restore_point')::text;")"
check "RLS still ENABLED on all 8 (a rollback must not open a table)" "8" \
      "$(val "select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace
              where n.nspname='druthion_test' and c.relrowsecurity and c.relname in ($TABLES);")"
check "Stage 1 customer/vendor policies untouched" "8" \
      "$(val "select count(*) from pg_policies where schemaname='druthion_test' and tablename in ('customer','vendor');")"
check "resolver functions dropped" "0" \
      "$(val "select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
              where n.nspname='druthion_test' and p.proname in
              ('fn_mfin_org_of_ar_invoice','fn_mfin_org_of_ap_invoice',
               'fn_mfin_org_of_payment_allocation','fn_mfin_org_of_receipt_allocation');")"

echo "════ rollback is idempotent ════"
run -f "$RB" >/dev/null || exit 1
check "ACL still the prior state after a second rollback" "$BEFORE" "$(val "$ACL_SQL")"

# ⚠️ THE COUNTERFACTUAL THAT MAKES TEST 15 MEAN ANYTHING.
# "Restores the prior state" is trivially satisfied by a rollback that grants
# DELETE to authenticated on all eight unconditionally — correct above, where
# authenticated started with all eight. It is WRONG where authenticated never had
# it: there, that rollback leaves the database MORE OPEN than it started.
echo "════ counterfactual — a database where authenticated NEVER had DELETE ════"
run -c "revoke delete on all tables in schema druthion_test from authenticated;" >/dev/null
NAKED="$(val "$ACL_SQL")"
run -f "$MIG" >/dev/null || exit 1
check "nothing recorded when there was nothing to revoke" "0" \
      "$(val "select coalesce((select count(*) from druthion_test.acl_restore_point),0);")"
run -f "$RB" >/dev/null || exit 1
check "rollback granted NOTHING back — no widening" "$NAKED" "$(val "$ACL_SQL")"

# ⚠️ THE MIRROR COUNTERFACTUAL, and the one the first version of this file
# failed. Above, `authenticated` ALREADY held select/insert/update, so the
# migration added nothing and a rollback that revokes them unconditionally
# corrupts the ACL. Here it holds NONE of them, so the migration really does add
# them and the rollback really must take them back. One rollback has to be
# correct in both worlds, which is only possible if it reads what was recorded
# rather than assuming.
echo "════ counterfactual — a database where authenticated had NONE of the four ════"
run -c "revoke select, insert, update, delete on all tables in schema druthion_test from authenticated;" >/dev/null
EMPTY="$(val "$ACL_SQL")"
run -f "$MIG" >/dev/null || exit 1
check "24 privileges recorded as GRANTED (8 tables x select/insert/update)" "24" \
      "$(val "select count(*) from druthion_test.acl_restore_point where change='GRANTED';")"
check "nothing recorded as REVOKED — there was no DELETE to remove" "0" \
      "$(val "select count(*) from druthion_test.acl_restore_point where change='REVOKED';")"
check "authenticated can now read (the migration did grant)" "3" \
      "$(val "select count(*) from information_schema.role_table_grants
              where table_schema='druthion_test' and table_name='ar_invoice' and grantee='authenticated';")"
run -f "$RB" >/dev/null || exit 1
check "rollback withdrew exactly those 24 — back to none" "$EMPTY" "$(val "$ACL_SQL")"

echo "════ preflight refusals ════"
run -c "grant delete on druthion_test.ar_invoice to public;" >/dev/null
if run -f "$MIG" >/dev/null 2>&1; then
  echo "  FAIL  a PUBLIC DELETE grant did not stop the migration"; FAILURES=$((FAILURES+1))
else echo "  PASS  refuses when DELETE is granted to PUBLIC"; fi
run -c "revoke delete on druthion_test.ar_invoice from public;" >/dev/null

run -c "grant delete on druthion_test.receipt to anon;" >/dev/null
if run -f "$MIG" >/dev/null 2>&1; then
  echo "  FAIL  an anon DELETE grant did not stop the migration"; FAILURES=$((FAILURES+1))
else echo "  PASS  refuses when DELETE is granted to anon"; fi
run -c "revoke delete on druthion_test.receipt from anon;" >/dev/null

echo
if [ "$FAILURES" -eq 0 ]; then echo "════ ALL SIXTEEN PROPERTIES HOLD ════"; else echo "════ $FAILURES FAILURE(S) ════"; fi
exit "$FAILURES"
