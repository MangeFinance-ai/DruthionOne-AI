#!/usr/bin/env bash
# AR settlement interface correction (Stage 2C.0) — end-to-end proof.
#
# The behaviour of the corrected state lives in
# ar_settlement_interface_correction_test.sql and is invoked from here.
# Everything in THIS file needs something a single SQL script cannot provide:
#
#   - ⚠️ THE COUNTERFACTUAL, which must show the OLD mapping FAILING the new
#     suite. A migration's own test cannot measure the state the migration
#     removes, so this file re-applies Stage 2A on top of the correction —
#     which resets the six policies to MFIN_MI_RECEIPT — and proves the suite
#     goes RED. That is the guard against somebody later "fixing" the apparent
#     receipt/receipt naming mismatch and reintroducing the defect.
#   - the ROLLBACK, which needs committed state on both sides of it;
#   - the ACL round trip, compared byte for byte;
#   - idempotency, and the apply -> rollback -> apply cycle.
#
# Usage:  ./ar_settlement_interface_correction_verify.sh "<psql connection string>"
#
# ⚠️ DESTRUCTIVE. It drops and rebuilds schema `druthion_test`. Point it at a
#    scratch database, never at anything you care about.
set -uo pipefail

PSQL_BIN="${PSQL_BIN:-psql}"
CONN="${1:-}"
HERE="$(cd "$(dirname "$0")" && pwd)"
STAGE2A="$HERE/../migrations/20260913200000_mfin_transaction_rls.sql"
LOCKDOWN="$HERE/../migrations/20260915090000_mfin_settlement_write_lockdown.sql"
MIG="$HERE/../migrations/20260915100000_mfin_ar_settlement_interface_correction.sql"
RB="$HERE/../rollbacks/20260915100000_mfin_ar_settlement_interface_correction_rollback.sql"
FIX="$HERE/settlement_lockdown_fixture.sql"
SUITE="$HERE/ar_settlement_interface_correction_test.sql"
FAILURES=0

SETTLEMENT="'payment','payment_allocation','receipt','receipt_allocation'"
ALL8="'ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',$SETTLEMENT"

run() { $PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q "$@"; }
val() { $PSQL_BIN ${CONN:+"$CONN"} -t -A -c "$1"; }

# The full ACL over all eight, every privilege and grantee, as one string.
ACL_SQL="select coalesce(string_agg(c.relname||':'||coalesce(g.rolname,'PUBLIC')||':'||a.privilege_type, ',' order by c.relname, coalesce(g.rolname,'PUBLIC'), a.privilege_type), '<none>')
 from pg_class c join pg_namespace n on n.oid=c.relnamespace
 cross join lateral aclexplode(c.relacl) a left join pg_roles g on g.oid=a.grantee
 where n.nspname='druthion_test' and c.relname in ($ALL8);"

# Every policy's rendered predicate, as one string — the shape fingerprint.
POL_SQL="select coalesce(string_agg(tablename||'.'||policyname||'='||coalesce(qual,'')||'|'||coalesce(with_check,''), ',' order by tablename, policyname), '<none>')
 from pg_policies where schemaname='druthion_test' and tablename in ($ALL8);"

check () { if [ "$2" = "$3" ]; then echo "  PASS  $1"
  else echo "  FAIL  $1"; echo "        expected: $2"; echo "        actual:   $3"; FAILURES=$((FAILURES+1)); fi; }

echo "════ setup — fixture, Stage 2A, settlement lockdown ════"
run -f "$FIX"      >/dev/null || exit 1
run -f "$STAGE2A"  >/dev/null || exit 1
run -f "$LOCKDOWN" >/dev/null || exit 1

ACL_BEFORE="$(val "$ACL_SQL")"

check "before: the 6 AR settlement policies name MFIN_MI_RECEIPT" "6" \
      "$(val "select count(*) from pg_policies where schemaname='druthion_test' and tablename in ('receipt','receipt_allocation') and (coalesce(qual,'')||' '||coalesce(with_check,'')) like '%MFIN_MI_RECEIPT%';")"
check "before: none names MFIN_MI_PAYMENT" "0" \
      "$(val "select count(*) from pg_policies where schemaname='druthion_test' and tablename in ('receipt','receipt_allocation') and (coalesce(qual,'')||' '||coalesce(with_check,'')) like '%MFIN_MI_PAYMENT%';")"
check "before: the lockdown holds — authenticated has no settlement INSERT/UPDATE" "0" \
      "$(val "select count(*) from unnest(array['payment','payment_allocation','receipt','receipt_allocation']) t cross join unnest(array['INSERT','UPDATE']) p where has_table_privilege('authenticated', 'druthion_test.'||quote_ident(t), p);")"

echo
echo "════ ⚠️ COUNTERFACTUAL — the suite must be RED against the OLD mapping ════"
# The correction is not applied yet, so the database is in exactly the state
# Stage 2A left it. If the new suite passes here, it is not testing the
# correction at all.
if run -f "$SUITE" >/dev/null 2>&1; then
  echo "  FAIL  the correction suite PASSED against the uncorrected mapping — it proves nothing"
  FAILURES=$((FAILURES+1))
else
  echo "  PASS  the correction suite fails against the uncorrected MFIN_MI_RECEIPT mapping"
fi

echo
echo "════ apply the correction ════"
OUT="$(run -f "$MIG" 2>&1)"
if [ $? -ne 0 ]; then echo "$OUT"; echo "  FAIL  the migration did not apply"; exit 1; fi
echo "$OUT" | grep -E "NOTICE:  (Preflight passed|Policy check passed|ACL check passed|Settlement write lockdown)" | sed 's/^/  /'

check "after: the 6 AR settlement policies name MFIN_MI_PAYMENT" "6" \
      "$(val "select count(*) from pg_policies where schemaname='druthion_test' and tablename in ('receipt','receipt_allocation') and (coalesce(qual,'')||' '||coalesce(with_check,'')) like '%MFIN_MI_PAYMENT%';")"
check "after: NOT ONE still names MFIN_MI_RECEIPT" "0" \
      "$(val "select count(*) from pg_policies where schemaname='druthion_test' and tablename in ('receipt','receipt_allocation') and (coalesce(qual,'')||' '||coalesce(with_check,'')) like '%MFIN_MI_RECEIPT%';")"
check "after: all 24 Stage 2A policies still present" "24" \
      "$(val "select count(*) from pg_policies where schemaname='druthion_test' and tablename in ($ALL8);")"
check "⚠️ after: the migration granted and revoked NOTHING" "$ACL_BEFORE" "$(val "$ACL_SQL")"
check "after: the settlement write lockdown still holds" "0" \
      "$(val "select count(*) from unnest(array['payment','payment_allocation','receipt','receipt_allocation']) t cross join unnest(array['INSERT','UPDATE']) p where has_table_privilege('authenticated', 'druthion_test.'||quote_ident(t), p);")"
check "after: DELETE is still revoked on all eight" "0" \
      "$(val "select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace cross join lateral aclexplode(c.relacl) a left join pg_roles g on g.oid=a.grantee where n.nspname='druthion_test' and c.relname in ($ALL8) and a.privilege_type='DELETE' and coalesce(g.rolname,'PUBLIC') in ('authenticated','anon','PUBLIC');")"

echo
echo "════ behaviour suite ════"
SUITE_OUT="$(run -f "$SUITE" 2>&1)"
SUITE_RC=$?
echo "$SUITE_OUT" | grep -E "PASS |FAIL |════|green" | sed 's/^NOTICE:  //' | sed 's/^/  /'
if [ $SUITE_RC -ne 0 ]; then
  echo "  FAIL  behaviour suite did not exit clean"
  echo "$SUITE_OUT" | grep -E "ERROR|WARNING" | sed 's/^/        /'
  FAILURES=$((FAILURES+1))
else
  echo "  PASS  behaviour suite exit 0"
fi

echo
echo "════ idempotency — a second apply is a no-op ════"
POL_ONCE="$(val "$POL_SQL")"
OUT2="$(run -f "$MIG" 2>&1)"
if [ $? -ne 0 ]; then echo "  FAIL  the second apply errored"; FAILURES=$((FAILURES+1));
else echo "  PASS  the second apply succeeded"; fi
if echo "$OUT2" | grep -q "Already corrected: no receipt policy names MFIN_MI_RECEIPT"; then
  echo "  PASS  it recognised the corrected state and said so"
else
  echo "  FAIL  the second apply did not report an already-corrected state"; FAILURES=$((FAILURES+1))
fi
check "policies byte-identical after the second apply" "$POL_ONCE" "$(val "$POL_SQL")"

echo
echo "════ rollback round trip ════"
run -f "$RB" >/dev/null || { echo "  FAIL  the rollback errored"; FAILURES=$((FAILURES+1)); }
check "rollback restored MFIN_MI_RECEIPT on all 6" "6" \
      "$(val "select count(*) from pg_policies where schemaname='druthion_test' and tablename in ('receipt','receipt_allocation') and (coalesce(qual,'')||' '||coalesce(with_check,'')) like '%MFIN_MI_RECEIPT%';")"
check "rollback left no policy naming MFIN_MI_PAYMENT" "0" \
      "$(val "select count(*) from pg_policies where schemaname='druthion_test' and tablename in ('receipt','receipt_allocation') and (coalesce(qual,'')||' '||coalesce(with_check,'')) like '%MFIN_MI_PAYMENT%';")"
check "rollback changed no grant either" "$ACL_BEFORE" "$(val "$ACL_SQL")"
check "rollback left all 24 policies in place" "24" \
      "$(val "select count(*) from pg_policies where schemaname='druthion_test' and tablename in ($ALL8);")"

echo
echo "════ re-apply after rollback ════"
run -f "$MIG" >/dev/null || { echo "  FAIL  the re-apply errored"; FAILURES=$((FAILURES+1)); }
check "apply -> rollback -> apply lands on the same policy set" "$POL_ONCE" "$(val "$POL_SQL")"

echo
echo "════ ⚠️ SECOND COUNTERFACTUAL — re-applying Stage 2A reintroduces the defect ════"
# Stage 2A drop/creates the same six policy names, so re-running it silently
# reverts this correction. That is a real deployment-ordering hazard, and the
# suite must be the thing that notices.
run -f "$STAGE2A" >/dev/null 2>&1
check "Stage 2A re-applied — the 6 are back on MFIN_MI_RECEIPT" "6" \
      "$(val "select count(*) from pg_policies where schemaname='druthion_test' and tablename in ('receipt','receipt_allocation') and (coalesce(qual,'')||' '||coalesce(with_check,'')) like '%MFIN_MI_RECEIPT%';")"
if run -f "$SUITE" >/dev/null 2>&1; then
  echo "  FAIL  the suite still passes with the mapping reverted — it would not catch a re-apply"
  FAILURES=$((FAILURES+1))
else
  echo "  PASS  the suite goes RED when the mapping is changed back"
fi
run -f "$MIG" >/dev/null 2>&1   # leave the database corrected

echo
if [ "$FAILURES" -eq 0 ]; then
  echo "════ AR SETTLEMENT INTERFACE CORRECTION VERIFIED ════"
else
  echo "════ $FAILURES CHECK(S) FAILED ════"
fi
exit $(( FAILURES > 0 ? 1 : 0 ))
