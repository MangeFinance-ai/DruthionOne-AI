#!/usr/bin/env bash
# 20260913185000 — end-to-end proof of the role-scope authorization fix.
#
# Properties 1-9 are behaviour and live in role_scope_authorization_test.sql.
# Property 10 — the counterfactual — needs the fix REMOVED and REINSTATED around
# a live exploit attempt, which cannot be done from inside a single script.
#
# Usage:  ./role_scope_authorization_verify.sh "<psql connection string>"
set -uo pipefail

PSQL_BIN="${PSQL_BIN:-psql}"
CONN="${1:-}"
HERE="$(cd "$(dirname "$0")" && pwd)"
MIG="$HERE/../migrations/20260913185000_fix_role_scope_authorization.sql"
RB="$HERE/../rollbacks/20260913185000_fix_role_scope_authorization_rollback.sql"
FAILURES=0

run() { $PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q "$@"; }
val() { $PSQL_BIN ${CONN:+"$CONN"} -t -A -c "$1"; }

check () { if [ "$2" = "$3" ]; then echo "  PASS  $1"
  else echo "  FAIL  $1"; echo "        expected: $2"; echo "        actual:   $3"; FAILURES=$((FAILURES+1)); fi; }

ALICE='aaaaaaaa-0000-4000-8000-00000000000a'

# Alice's exploit attempt, as a single value: does an Alpha administrator manage
# to give Beta's user a new interface through Beta's own role?
#
# ⚠️ IT CLEARS THE MARKER FIRST. Without that, this reports the RESIDUE of any
#    earlier successful escalation rather than the outcome of THIS attempt — so
#    "re-applying the migration closes it again" failed on the first run purely
#    because a previous counterfactual had already left the row behind. A probe
#    that cannot be run twice in a row is not a probe.
exploit () {
  $PSQL_BIN ${CONN:+"$CONN"} -q \
    -c "delete from druthion_test.user_role where user_id = 200 and interface_id = 11;" \
    -c "delete from druthion_test.role_interface_privilege where role_id = 20 and interface_id = 11;" \
    >/dev/null 2>&1
  $PSQL_BIN ${CONN:+"$CONN"} -t -A -1 \
    -c "set role authenticated" \
    -c "set local test.auth_uid = '$ALICE'" \
    -c "select druthion_test.fn_save_role_grants(20, '[{\"interface_id\":11,\"privilege_id\":1}]'::jsonb, null)" \
    >/dev/null 2>&1
  val "select case when exists (select 1 from druthion_test.user_role
                                where user_id = 200 and interface_id = 11)
              then 'ESCALATED' else 'BLOCKED' end;"
}

echo "════ setup ════"
run -f "$HERE/role_scope_authorization_fixture.sql" >/dev/null || exit 1

# ⚠️ THE DEFECT, MEASURED BEFORE THE FIX IS APPLIED. Without this the suite
#    could pass against a schema where the exploit never worked in the first
#    place, and would be proving nothing.
echo "════ the defect, reproduced against the UNPATCHED functions ════"
check "an Alpha administrator escalates into Beta through Beta's own role" "ESCALATED" "$(exploit)"
check "  and fn_role_assignable_in said NO the whole time (the check existed, unconsulted)" "f" \
      "$(val "select druthion_test.fn_role_assignable_in(20, 1);")"

echo "════ forward ════"
run -f "$HERE/role_scope_authorization_fixture.sql" >/dev/null || exit 1
run -f "$MIG" >/dev/null || exit 1
check "the scope predicate exists" "druthion_test.fn_role_grants_scope_ok(bigint)" \
      "$(val "select to_regprocedure('druthion_test.fn_role_grants_scope_ok(bigint)')::text;")"

echo "════ properties 1-9 (behaviour) ════"
# ⚠️ RUN ONCE, captured. The suite MUTATES data — it creates a role, assigns
#    access, adds grants — so a second run for the purpose of counting failures
#    executes against the first run's leftovers and reports failures that are
#    artefacts of running it twice. The first version of this harness did that
#    and reported 2 phantom failures.
BEHAVIOUR_OUT="$($PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q -f "$HERE/role_scope_authorization_test.sql" 2>&1)"
BEHAVIOUR_RC=$?
echo "$BEHAVIOUR_OUT" | sed -n 's/^\(psql:[^ ]* \)\?NOTICE:  \(PASS\|FAIL\|---\)/  \2/p'
[ "$BEHAVIOUR_RC" -eq 0 ] || { echo "  FAIL  the behaviour suite raised"; FAILURES=$((FAILURES+1)); }
BEHAVIOUR_FAILS="$(echo "$BEHAVIOUR_OUT" | grep -c 'NOTICE:  FAIL' || true)"
if [ "$BEHAVIOUR_FAILS" -gt 0 ]; then
  FAILURES=$((FAILURES + BEHAVIOUR_FAILS))
fi

echo "════ 10. ⚠️ COUNTERFACTUAL — remove the check, the defect must return ════"
# This is what makes every test above mean something. If the exploit stays
# BLOCKED with the fix removed, then something ELSE is doing the blocking and
# these tests are not testing this migration.
run -f "$HERE/role_scope_authorization_fixture.sql" >/dev/null || exit 1
run -f "$MIG" >/dev/null || exit 1
check "with the fix applied, the exploit is blocked" "BLOCKED" "$(exploit)"

run -f "$HERE/role_scope_authorization_fixture.sql" >/dev/null || exit 1
run -f "$MIG" >/dev/null || exit 1
run -f "$RB"  >/dev/null || exit 1
check "10 with the target-role organization check removed, the defect RETURNS" "ESCALATED" "$(exploit)"
check "   and the predicate is gone with it" "" \
      "$(val "select coalesce(to_regprocedure('druthion_test.fn_role_grants_scope_ok(bigint)')::text, '');")"

# Re-applying must close it again — a fix that only works on a virgin schema is
# not a fix.
run -f "$MIG" >/dev/null || exit 1
check "   re-applying the migration closes it again" "BLOCKED" "$(exploit)"

echo "════ idempotency ════"
run -f "$HERE/role_scope_authorization_fixture.sql" >/dev/null || exit 1
run -f "$MIG" >/dev/null || exit 1
run -f "$MIG" >/dev/null || exit 1
check "second apply still blocks" "BLOCKED" "$(exploit)"
check "second apply leaves exactly one overload of each" "2" \
      "$(val "select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
              where n.nspname='druthion_test' and p.proname in ('fn_save_role_grants','fn_sync_role_holders');")"

echo "════ rollback is idempotent, and restores the exact prior definitions ════"
run -f "$HERE/role_scope_authorization_fixture.sql" >/dev/null || exit 1
BEFORE_DEF="$(val "select md5(string_agg(pg_get_functiondef(p.oid), '|' order by p.proname))
                   from pg_proc p join pg_namespace n on n.oid=p.pronamespace
                   where n.nspname='druthion_test' and p.proname in ('fn_save_role_grants','fn_sync_role_holders');")"
run -f "$MIG" >/dev/null || exit 1
run -f "$RB"  >/dev/null || exit 1
check "both bodies restored byte for byte" "$BEFORE_DEF" \
      "$(val "select md5(string_agg(pg_get_functiondef(p.oid), '|' order by p.proname))
              from pg_proc p join pg_namespace n on n.oid=p.pronamespace
              where n.nspname='druthion_test' and p.proname in ('fn_save_role_grants','fn_sync_role_holders');")"
run -f "$RB" >/dev/null || exit 1
check "a second rollback is a no-op" "$BEFORE_DEF" \
      "$(val "select md5(string_agg(pg_get_functiondef(p.oid), '|' order by p.proname))
              from pg_proc p join pg_namespace n on n.oid=p.pronamespace
              where n.nspname='druthion_test' and p.proname in ('fn_save_role_grants','fn_sync_role_holders');")"
check "and 20260910120000's helper survived the rollback" "druthion_test.fn_role_assignable_in(bigint,bigint)" \
      "$(val "select to_regprocedure('druthion_test.fn_role_assignable_in(bigint, bigint)')::text;")"

echo "════ ⚠️ preflight refusals ════"
run -f "$HERE/role_scope_authorization_fixture.sql" >/dev/null || exit 1
# Without role.organization_id there is no scope to enforce, and applying would
# install a check that is always true — worse than refusing, because it looks fixed.
run -c "alter table druthion_test.role drop column organization_id cascade;" >/dev/null 2>&1
if run -f "$MIG" >/dev/null 2>&1; then
  echo "  FAIL  applied against a schema with no role.organization_id"; FAILURES=$((FAILURES+1))
else echo "  PASS  refuses when role.organization_id is absent (nothing to scope)"; fi

# ⚠️ If the target functions are missing, `create or replace` would CREATE them —
#    installing the fix as a second overload beside a still-callable vulnerable
#    original. Refusing is the only safe answer.
run -f "$HERE/role_scope_authorization_fixture.sql" >/dev/null || exit 1
run -c "drop function druthion_test.fn_save_role_grants(bigint, jsonb, bigint[]);" >/dev/null 2>&1
if run -f "$MIG" >/dev/null 2>&1; then
  echo "  FAIL  applied against a schema missing fn_save_role_grants"; FAILURES=$((FAILURES+1))
else echo "  PASS  refuses when a target function is missing (would install an overload, not a fix)"; fi

echo
if [ "$FAILURES" -eq 0 ]; then echo "════ ALL PROPERTIES HOLD ════"; else echo "════ $FAILURES FAILURE(S) ════"; fi
exit "$FAILURES"
