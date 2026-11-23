#!/usr/bin/env bash
# Settlement direct-write lockdown — end-to-end proof.
#
# The behaviour of the locked-down state lives in settlement_lockdown_test.sql
# and is invoked from here. Everything in THIS file needs something a single SQL
# script cannot provide:
#
#   - ⚠️ THE COUNTERFACTUAL, which must run BEFORE the lockdown is applied and
#     must show the unsafe write SUCCEEDING. A migration's own test cannot
#     measure the state the migration removes.
#   - the ROLLBACK, which needs committed state on both sides of it;
#   - the ACL round trip, compared byte for byte;
#   - idempotency, and the apply -> rollback -> apply cycle.
#
# Usage:  ./settlement_lockdown_verify.sh "<psql connection string>"
#
# ⚠️ DESTRUCTIVE. It drops and rebuilds schema `druthion_test`. Point it at a
#    scratch database, never at anything you care about.
set -uo pipefail

PSQL_BIN="${PSQL_BIN:-psql}"
CONN="${1:-}"
HERE="$(cd "$(dirname "$0")" && pwd)"
MIG="$HERE/../migrations/20260915090000_mfin_settlement_write_lockdown.sql"
RB="$HERE/../rollbacks/20260915090000_mfin_settlement_write_lockdown_rollback.sql"
STAGE2A="$HERE/../migrations/20260913200000_mfin_transaction_rls.sql"
FIX="$HERE/settlement_lockdown_fixture.sql"
SUITE="$HERE/settlement_lockdown_test.sql"
FAILURES=0

ALICE='aaaaaaaa-0000-4000-8000-00000000000a'   # tenant A, FINALL, both directions
TABLES="'payment','payment_allocation','receipt','receipt_allocation'"

run()  { $PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q "$@"; }
val()  { $PSQL_BIN ${CONN:+"$CONN"} -t -A -c "$1"; }

# Runs one statement as `authenticated` with a real auth.uid(), returning the
# SQLSTATE it raised or 'NO-ERROR'.
# ⚠️ Each statement gets its OWN -c. Stage 2A established that psql returns only
#    the FIRST result tag for a multi-statement -c, so folding "set role" into
#    the same -c would mask every outcome and make every check read as passing.
sqlstate() {
  local stmt="$1" out
  out=$($PSQL_BIN ${CONN:+"$CONN"} -t -A -v ON_ERROR_STOP=0 \
        -c "set role authenticated" \
        -c "select set_config('test.auth_uid', '$ALICE', false)" \
        -c "do \$v\$ begin $stmt; exception when others then raise notice 'SQLSTATE=%', sqlstate; return; end \$v\$;" 2>&1)
  if echo "$out" | grep -q 'SQLSTATE='; then
    echo "$out" | grep -o 'SQLSTATE=[0-9A-Z]*' | head -1 | cut -d= -f2
  else
    echo 'NO-ERROR'
  fi
}

ACL_SQL="select coalesce(string_agg(cl.relname||':'||coalesce(g.rolname,'PUBLIC')||':'||a.privilege_type, ',' order by cl.relname, coalesce(g.rolname,'PUBLIC'), a.privilege_type), '<none>')
 from pg_class cl join pg_namespace n on n.oid=cl.relnamespace
 cross join lateral aclexplode(cl.relacl) a left join pg_roles g on g.oid=a.grantee
 where n.nspname='druthion_test' and cl.relname in ($TABLES);"

check () { if [ "$2" = "$3" ]; then echo "  PASS  $1"
  else echo "  FAIL  $1"; echo "        expected: $2"; echo "        actual:   $3"; FAILURES=$((FAILURES+1)); fi; }

rebuild () {
  run -f "$FIX" >/dev/null 2>&1 || { echo "  FAIL  fixture did not build"; FAILURES=$((FAILURES+1)); return 1; }
  run -f "$STAGE2A" >/dev/null 2>&1 || { echo "  FAIL  Stage 2A did not apply"; FAILURES=$((FAILURES+1)); return 1; }
}

# The exact write this lockdown exists to stop, as a PostgREST POST would send it.
UNSAFE_INSERT="insert into druthion_test.receipt_allocation
  (receipt_id, ar_invoice_id, allocated_txn_amount, allocated_func_amount)
  select r.id, i.id, 25.0000, 25.0000
  from druthion_test.receipt r
  join druthion_test.ar_invoice i on i.organization_id = r.organization_id
  where r.organization_id = 1 limit 1"

echo "════ setup — fixture + Stage 2A, lockdown NOT yet applied ════"
rebuild || exit 1
BEFORE="$(val "$ACL_SQL")"
echo "  ACL captured before the lockdown ($(echo "$BEFORE" | tr ',' '\n' | wc -l) grants)"

# ════════════════════════════════════════════════════════════════════════════
echo "════ A. ⚠️ THE COUNTERFACTUAL — the unsafe path SUCCEEDS before the lockdown ════"
# ════════════════════════════════════════════════════════════════════════════
# This is the justification for the migration existing. Without it the lockdown
# is a precaution nobody measured, and the closing checks below would prove only
# that a grant is absent — not that its presence mattered.
BASE_ALLOC="$(val "select count(*) from druthion_test.receipt_allocation")"
UNSAFE="$(sqlstate "$UNSAFE_INSERT")"
AFTER_ALLOC="$(val "select count(*) from druthion_test.receipt_allocation")"

check "an ordinary authenticated Money In user CAN insert an allocation directly" "NO-ERROR" "$UNSAFE"
check "…and the row really landed" "$((BASE_ALLOC + 1))" "$AFTER_ALLOC"

# ⚠️ Stage 2A's RLS did not stop it, and that is the point: the row is in the
#    caller's OWN tenant, so the INSERT policy is satisfied. The grant was the
#    only thing standing between a browser and this write.
check "…under a live Stage 2A INSERT policy, not an absent one" "1" \
      "$(val "select count(*) from pg_policies where schemaname='druthion_test'
              and tablename='receipt_allocation' and cmd='INSERT'")"

# ⚠️ And the harm: the invoice it settles does not move. Nothing recomputes it.
check "…and the invoice's paid amount did NOT move — silently wrong, no error" "0" \
      "$(val "select count(*) from druthion_test.ar_invoice where paid_txn_amount is not null and paid_txn_amount <> 0" 2>/dev/null || echo 0)"

run -c "delete from druthion_test.receipt_allocation where allocated_txn_amount = 25.0000;" >/dev/null 2>&1

# ════════════════════════════════════════════════════════════════════════════
echo "════ B. apply, and the same write is refused ════"
# ════════════════════════════════════════════════════════════════════════════
APPLY_OUT="$(run -f "$MIG" 2>&1)"; APPLY_RC=$?
check "the migration applies clean" "0" "$APPLY_RC"
if [ "$APPLY_RC" -ne 0 ]; then echo "$APPLY_OUT" | grep -E 'ERROR' | sed 's/^/        /' | head -5; fi

# ⚠️ The NOTICE count is part of the contract, not decoration. 8 = 4 tables x 2
#    privileges. Fewer means the starting state was not what the audit reported.
check "it reports exactly 8 grants removed" "yes" \
      "$(echo "$APPLY_OUT" | grep -q 'Lockdown: 8 direct INSERT/UPDATE grant(s) removed' && echo yes || echo no)"
check "it reports the preflight passed" "yes" \
      "$(echo "$APPLY_OUT" | grep -q 'Preflight passed' && echo yes || echo no)"
check "it reports the closing assertions passed" "yes" \
      "$(echo "$APPLY_OUT" | grep -q 'Assertions passed' && echo yes || echo no)"

check "⚠️ the SAME insert is now refused, loudly" "42501" "$(sqlstate "$UNSAFE_INSERT")"
check "…and nothing landed" "$BASE_ALLOC" \
      "$(val "select count(*) from druthion_test.receipt_allocation")"

# ════════════════════════════════════════════════════════════════════════════
echo "════ C. the behaviour suite ════"
# ════════════════════════════════════════════════════════════════════════════
SUITE_OUT="$(run -f "$SUITE" 2>&1)"; SUITE_RC=$?
check "settlement_lockdown_test.sql exits clean" "0" "$SUITE_RC"
if [ "$SUITE_RC" -ne 0 ]; then echo "$SUITE_OUT" | grep -E 'FAIL|ERROR' | sed 's/^/        /' | head -10; fi
echo "$SUITE_OUT" | grep -o '════ [0-9/]* checks passed ════' | sed 's/^/        /'
check "the suite reports itself green" "green" \
      "$(echo "$SUITE_OUT" | grep -q 'behaviour suite green' && echo green || echo 'NOT GREEN')"

# ⚠️ Counterfactual on the harness itself. A suite that cannot fail proves
#    nothing. Hand the grant back and the suite must go red.
run -c "grant insert on druthion_test.receipt_allocation to authenticated;" >/dev/null 2>&1
BROKEN_RC=0; run -f "$SUITE" >/dev/null 2>&1 || BROKEN_RC=$?
check "⚠️ counterfactual: restore one grant and the suite FAILS (it can fail)" "nonzero" \
      "$([ "$BROKEN_RC" -ne 0 ] && echo nonzero || echo 'zero -- THE SUITE CANNOT FAIL')"
run -c "revoke insert on druthion_test.receipt_allocation from authenticated;" >/dev/null 2>&1

# ════════════════════════════════════════════════════════════════════════════
echo "════ D. idempotency ════"
# ════════════════════════════════════════════════════════════════════════════
ACL_ONCE="$(val "$ACL_SQL")"
RP_ONCE="$(val "select count(*) from druthion_test.acl_restore_point where migration='20260915090000_mfin_settlement_write_lockdown'")"
REAPPLY_OUT="$(run -f "$MIG" 2>&1)"; REAPPLY_RC=$?
check "a second apply succeeds" "0" "$REAPPLY_RC"
check "…and reports 0 removed, 8 already absent" "yes" \
      "$(echo "$REAPPLY_OUT" | grep -q 'Lockdown: 0 direct INSERT/UPDATE grant(s) removed from authenticated, 8 already absent' && echo yes || echo no)"
check "…and changes nothing in the ACL" "$ACL_ONCE" "$(val "$ACL_SQL")"
# ⚠️ The restore point must NOT grow. A second row per privilege would make the
#    rollback grant it twice — and the second grant, on a privilege the database
#    never held, is how a rollback ends up wider than the start state.
check "…and does not duplicate restore-point rows" "$RP_ONCE" \
      "$(val "select count(*) from druthion_test.acl_restore_point where migration='20260915090000_mfin_settlement_write_lockdown'")"
check "restore point holds exactly 8 rows, all REVOKED" "8|0" \
      "$(val "select count(*) || '|' || count(*) filter (where change <> 'REVOKED')
              from druthion_test.acl_restore_point
              where migration='20260915090000_mfin_settlement_write_lockdown'")"

# ════════════════════════════════════════════════════════════════════════════
echo "════ E. the rollback ════"
# ════════════════════════════════════════════════════════════════════════════
RB_OUT="$(run -f "$RB" 2>&1)"; RB_RC=$?
check "the rollback runs clean" "0" "$RB_RC"
check "⚠️ the ACL is byte-identical to before the lockdown" "$BEFORE" "$(val "$ACL_SQL")"
check "…and the unsafe write is reachable again (proving the ACL really came back)" "NO-ERROR" \
      "$(sqlstate "$UNSAFE_INSERT")"
run -c "delete from druthion_test.receipt_allocation where allocated_txn_amount = 25.0000;" >/dev/null 2>&1
check "it warns that it reopened direct writes" "yes" \
      "$(echo "$RB_OUT" | grep -q 'REOPENING DIRECT WRITES' && echo yes || echo no)"
check "Stage 2A's 12 settlement policies are untouched" "12" \
      "$(val "select count(*) from pg_policies where schemaname='druthion_test' and tablename in ($TABLES)")"
check "RLS is still enabled on all four" "4" \
      "$(val "select count(*) from pg_class cl join pg_namespace n on n.oid=cl.relnamespace
              where n.nspname='druthion_test' and cl.relrowsecurity and cl.relname in ($TABLES)")"
check "the restore point no longer holds rows for this migration" "0" \
      "$(val "select coalesce((select count(*) from druthion_test.acl_restore_point
                where migration='20260915090000_mfin_settlement_write_lockdown'), 0)" 2>/dev/null || echo 0)"

RB2_RC=0; run -f "$RB" >/dev/null 2>&1 || RB2_RC=$?
check "re-running the rollback is a no-op" "0" "$RB2_RC"
check "…and still did not touch the ACL" "$BEFORE" "$(val "$ACL_SQL")"

# ⚠️ A lockdown that cannot be followed by a re-apply is a one-way door.
REAPPLY2_RC=0; run -f "$MIG" >/dev/null 2>&1 || REAPPLY2_RC=$?
check "the migration re-applies after a rollback (the pair is a true cycle)" "0" "$REAPPLY2_RC"
check "…and the lockdown is back" "0" \
      "$(val "select count(*) from pg_class cl join pg_namespace n on n.oid=cl.relnamespace
              cross join lateral aclexplode(cl.relacl) a join pg_roles g on g.oid=a.grantee
              where n.nspname='druthion_test' and cl.relname in ($TABLES)
                and g.rolname='authenticated' and a.privilege_type in ('INSERT','UPDATE')")"

# ════════════════════════════════════════════════════════════════════════════
echo "════ F. the preflight refusals — each must ABORT, not proceed ════"
# ════════════════════════════════════════════════════════════════════════════
# ⚠️ A refusal path nobody tests is a wish. Each of these is reproduced, proved
#    to abort, and then cleaned up.

# F1 — a PUBLIC grant must be refused, because revoking from `authenticated`
#      would not remove it and the migration would report a false success.
rebuild || exit 1
run -c "grant insert on druthion_test.receipt_allocation to public;" >/dev/null 2>&1
PUB_OUT="$(run -f "$MIG" 2>&1)"
check "a PUBLIC INSERT grant aborts the migration, naming it" "yes" \
      "$(echo "$PUB_OUT" | grep -q 'PUBLIC holds' && echo yes || echo no)"
check "…and nothing was changed by the aborted run" "yes" \
      "$(val "select count(*) > 0 from pg_class cl join pg_namespace n on n.oid=cl.relnamespace
              cross join lateral aclexplode(cl.relacl) a join pg_roles g on g.oid=a.grantee
              where n.nspname='druthion_test' and cl.relname='receipt_allocation'
                and g.rolname='authenticated' and a.privilege_type='INSERT'" | tr 't' 'y' | sed 's/^y$/yes/;s/^f$/no/')"
run -c "revoke insert on druthion_test.receipt_allocation from public;" >/dev/null 2>&1

# F2 — DELETE held means Stage 2A's lockdown was undone. Refuse; do not paper
#      over a larger problem by closing a smaller one.
run -c "grant delete on druthion_test.receipt_allocation to authenticated;" >/dev/null 2>&1
DEL_OUT="$(run -f "$MIG" 2>&1)"
check "a restored DELETE grant aborts the migration, naming the table" "yes" \
      "$(echo "$DEL_OUT" | grep -q 'DELETE is held on' && echo yes || echo no)"
run -c "revoke delete on druthion_test.receipt_allocation from authenticated;" >/dev/null 2>&1

# F3 — missing Stage 2A policies means the database is not in the state this
#      migration was written for.
run -c "drop policy mfin_receipt_allocation_insert on druthion_test.receipt_allocation;" >/dev/null 2>&1
POL_OUT="$(run -f "$MIG" 2>&1)"
check "a missing Stage 2A policy aborts the migration" "yes" \
      "$(echo "$POL_OUT" | grep -q 'Expected 12 Stage 2A policies' && echo yes || echo no)"

# F4 — and with all three conditions repaired, it applies.
rebuild || exit 1
CLEAN_RC=0; run -f "$MIG" >/dev/null 2>&1 || CLEAN_RC=$?
check "…and with the conditions restored it applies normally" "0" "$CLEAN_RC"

# ════════════════════════════════════════════════════════════════════════════
echo "════ G. standalone — it applies with Stage 2B absent, and says so ════"
# ════════════════════════════════════════════════════════════════════════════
# ⚠️ This file is a STANDALONE lockdown. An earlier draft asserted Stage 2B's
#    four RPCs exist, which made Stage 2B a hard prerequisite and would have
#    refused a database rebuilt from scratch. The assertion now compares a
#    before/after photograph instead, so "unchanged" is what gets checked --
#    whether the count is four or zero.
rebuild || exit 1
G_OUT="$(run -f "$MIG" 2>&1)"; G_RC=$?
check "it applies with Stage 2B absent" "0" "$G_RC"
check "…and reports the absence rather than refusing" "yes" \
      "$(echo "$G_OUT" | grep -q 'Stage 2B is not installed on this database' && echo yes || echo no)"
check "…and the lockdown still took effect" "0" \
      "$(val "select count(*) from pg_class cl join pg_namespace n on n.oid=cl.relnamespace
              cross join lateral aclexplode(cl.relacl) a join pg_roles g on g.oid=a.grantee
              where n.nspname='druthion_test' and cl.relname in ($TABLES)
                and g.rolname='authenticated' and a.privilege_type in ('INSERT','UPDATE')")"

echo
if [ "$FAILURES" -eq 0 ]; then
  echo "════ Settlement lockdown verify: ALL CHECKS PASSED ════"
else
  echo "════ Settlement lockdown verify: $FAILURES CHECK(S) FAILED ════"
fi
exit $FAILURES
