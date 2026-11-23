#!/usr/bin/env bash
# Stage 2A — DRAFT: proves the five required DELETE properties end to end.
#
# ⚠️ Property 4 (the rollback restores the prior ACL state) CANNOT be proven
#    inside a single transaction. It needs the forward file and the rollback file
#    to really commit, with a real snapshot taken on either side — so it lives
#    here rather than in the .sql test.
#
# Usage:  ./stage2a_delete_lockdown_verify.sh "<psql connection string>"
#         (defaults to a local socket database named stage2a)
set -uo pipefail

PSQL_BIN="${PSQL_BIN:-psql}"
CONN="${1:-}"
HERE="$(cd "$(dirname "$0")" && pwd)"
FAILURES=0

run()  { $PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q "$@"; }
val()  { $PSQL_BIN ${CONN:+"$CONN"} -t -A -c "$1"; }

# The DELETE ACL over the eight tables, as one comparable string.
ACL_SQL="select coalesce(string_agg(c.relname || ':' || coalesce(g.rolname,'PUBLIC'), ',' order by c.relname, coalesce(g.rolname,'PUBLIC')), '<none>')
 from pg_class c join pg_namespace n on n.oid=c.relnamespace
 cross join lateral aclexplode(c.relacl) a left join pg_roles g on g.oid=a.grantee
 where n.nspname='druthion_test' and a.privilege_type='DELETE'
   and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                     'payment','payment_allocation','receipt','receipt_allocation');"

check () { # name expected actual
  if [ "$2" = "$3" ]; then echo "  PASS  $1"
  else echo "  FAIL  $1"; echo "        expected: $2"; echo "        actual:   $3"; FAILURES=$((FAILURES+1)); fi
}

echo "════ setup ════"
run -f "$HERE/stage2a_delete_lockdown_fixture.sql" >/dev/null || exit 1

BEFORE="$(val "$ACL_SQL")"
echo "  DELETE ACL before: $BEFORE"

echo "════ forward ════"
run -f "$HERE/stage2a_delete_lockdown.sql" >/dev/null || exit 1
AFTER="$(val "$ACL_SQL")"
echo "  DELETE ACL after:  $AFTER"

# 1/2/3/5 — behaviour, in one transaction that rolls itself back.
echo "════ properties 1, 2, 2b, 3, 5 ════"
$PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q -f "$HERE/stage2a_delete_lockdown_test.sql" 2>&1 \
  | sed -n 's/^\(psql:[^ ]* \)\?NOTICE:  \(PASS\|FAIL\)/  \2/p'
[ "${PIPESTATUS[0]}" -eq 0 ] || { echo "  FAIL  the behaviour suite raised"; FAILURES=$((FAILURES+1)); }

# `authenticated` gone, `service_role` kept — asserted on the committed state.
check "authenticated holds no DELETE after the lockdown" \
      "0" "$(val "select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace
              cross join lateral aclexplode(c.relacl) a join pg_roles g on g.oid=a.grantee
              where n.nspname='druthion_test' and a.privilege_type='DELETE' and g.rolname='authenticated'
                and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                                  'payment','payment_allocation','receipt','receipt_allocation');")"

check "service_role keeps DELETE on all eight" \
      "8" "$(val "select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace
              cross join lateral aclexplode(c.relacl) a join pg_roles g on g.oid=a.grantee
              where n.nspname='druthion_test' and a.privilege_type='DELETE' and g.rolname='service_role'
                and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                                  'payment','payment_allocation','receipt','receipt_allocation');")"

check "the restore point recorded exactly the 8 revoked grants" \
      "8" "$(val "select count(*) from druthion_test.mfin_delete_grant_restore_point
                   where migration='20260913_stage2a_transaction_rls' and grantee='authenticated';")"

echo "════ idempotency — a second apply must record nothing new ════"
run -f "$HERE/stage2a_delete_lockdown.sql" >/dev/null || exit 1
check "restore point still holds exactly 8 rows after a second apply" \
      "8" "$(val "select count(*) from druthion_test.mfin_delete_grant_restore_point;")"
check "DELETE ACL unchanged by the second apply" \
      "$AFTER" "$(val "$ACL_SQL")"

echo "════ property 4 — rollback restores the prior ACL state ════"
run -f "$HERE/stage2a_delete_lockdown_rollback.sql" >/dev/null || exit 1
check "DELETE ACL restored byte for byte" "$BEFORE" "$(val "$ACL_SQL")"
check "restore point table dropped" \
      "" "$(val "select to_regclass('druthion_test.mfin_delete_grant_restore_point')::text;")"

echo "════ rollback is idempotent ════"
run -f "$HERE/stage2a_delete_lockdown_rollback.sql" >/dev/null || exit 1
check "DELETE ACL still the prior state after a second rollback" "$BEFORE" "$(val "$ACL_SQL")"

# ⚠️ THE COUNTERFACTUAL THAT MAKES PROPERTY 4 MEAN ANYTHING.
#
# "Restores the prior state" is trivially satisfiable by a rollback that grants
# DELETE to `authenticated` on all eight unconditionally — it would look correct
# on the run above, where `authenticated` started with all eight. It is WRONG on
# a database where `authenticated` never had DELETE: there, that rollback would
# leave the database MORE OPEN than it started, which is not a rollback.
echo "════ counterfactual — a database where authenticated NEVER had DELETE ════"
run -c "revoke delete on all tables in schema druthion_test from authenticated;" >/dev/null
NAKED="$(val "$ACL_SQL")"
run -f "$HERE/stage2a_delete_lockdown.sql" >/dev/null || exit 1
check "nothing recorded when there was nothing to revoke" \
      "0" "$(val "select coalesce((select count(*) from druthion_test.mfin_delete_grant_restore_point), 0);")"
run -f "$HERE/stage2a_delete_lockdown_rollback.sql" >/dev/null || exit 1
check "rollback granted NOTHING back — no widening" "$NAKED" "$(val "$ACL_SQL")"

# ⚠️ The two states the forward file must REFUSE rather than adapt to.
echo "════ preflight refusals ════"
run -c "grant delete on druthion_test.ar_invoice to public;" >/dev/null
if $PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q -f "$HERE/stage2a_delete_lockdown.sql" >/dev/null 2>&1; then
  echo "  FAIL  a PUBLIC DELETE grant did not stop the lockdown"; FAILURES=$((FAILURES+1))
else
  echo "  PASS  refuses when DELETE is granted to PUBLIC (revoking authenticated would achieve nothing)"
fi
run -c "revoke delete on druthion_test.ar_invoice from public;" >/dev/null

run -c "grant delete on druthion_test.receipt to anon;" >/dev/null
if $PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q -f "$HERE/stage2a_delete_lockdown.sql" >/dev/null 2>&1; then
  echo "  FAIL  an anon DELETE grant did not stop the lockdown"; FAILURES=$((FAILURES+1))
else
  echo "  PASS  refuses when DELETE is granted to anon (a bigger hole than the one being closed)"
fi
run -c "revoke delete on druthion_test.receipt from anon;" >/dev/null

echo
if [ "$FAILURES" -eq 0 ]; then echo "════ ALL PROPERTIES HOLD ════"; else echo "════ $FAILURES FAILURE(S) ════"; fi
exit "$FAILURES"
