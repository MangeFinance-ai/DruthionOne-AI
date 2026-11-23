#!/usr/bin/env bash
# 20260913190000 — end-to-end proof of the client ACL hardening.
#
# ⚠️ Every check here needs REAL COMMITTED STATE on both sides of an apply and a
#    rollback, and several need the migration to ABORT — which cannot be tested
#    from inside itself. So the whole suite is a harness rather than a .sql file.
#
# Usage:  ./harden_client_acl_verify.sh "<psql connection string>"
set -uo pipefail

PSQL_BIN="${PSQL_BIN:-psql}"
CONN="${1:-}"
HERE="$(cd "$(dirname "$0")" && pwd)"
MIG="$HERE/../migrations/20260913190000_harden_druthion_client_acl.sql"
RB="$HERE/../rollbacks/20260913190000_harden_druthion_client_acl_rollback.sql"
FAILURES=0

run() { $PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q "$@"; }
val() { $PSQL_BIN ${CONN:+"$CONN"} -t -A -c "$1"; }
# ⚠️ Each statement gets its OWN -c. `psql -c "set role x; select ..."` sends them
#    as one simple-query string and prints only the FIRST result tag ("SET"), so
#    the query's answer never comes back. The first run of this suite reported
#    "SET" as the row count for every role-scoped check because of it.
#    Separate -c flags share one session and one transaction, so `set role`
#    still applies to the query that follows.
as_user() { # $1 auth uid  $2 query
  $PSQL_BIN ${CONN:+"$CONN"} -t -A -1 \
    -c "set role authenticated" -c "set local test.auth_uid = '$1'" -c "$2" | tail -1; }
as_anon() { # $1 query
  $PSQL_BIN ${CONN:+"$CONN"} -t -A -1 -c "set role anon" -c "$1" | tail -1; }

# The complete client-visible ACL over every relation and function in the schema,
# as one string. Relations and routines both, because this migration changes both.
ACL_SQL="select coalesce((
   select string_agg(x, ',' order by x) from (
     select c.relname||':'||coalesce(g.rolname,'PUBLIC')||':'||a.privilege_type as x
     from pg_class c join pg_namespace n on n.oid=c.relnamespace
     cross join lateral aclexplode(c.relacl) a left join pg_roles g on g.oid=a.grantee
     where n.nspname='druthion_test'
     union all
     select 'fn '||p.proname||'('||pg_get_function_identity_arguments(p.oid)||'):'||coalesce(g.rolname,'PUBLIC')||':'||a.privilege_type
     from pg_proc p join pg_namespace n on n.oid=p.pronamespace
     cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
     left join pg_roles g on g.oid=a.grantee
     where n.nspname='druthion_test'
   ) s), '<none>');"

# The default-ACL state, separately — it is not an object grant and round-trips
# on its own terms.
DEFACL_SQL="select coalesce(string_agg(d.defaclobjtype::text||':'||coalesce(g.rolname,'PUBLIC')||':'||a.privilege_type, ',' order by d.defaclobjtype::text, coalesce(g.rolname,'PUBLIC'), a.privilege_type), '<none>')
 from pg_default_acl d join pg_namespace n on n.oid=d.defaclnamespace
 cross join lateral aclexplode(d.defaclacl) a left join pg_roles g on g.oid=a.grantee
 where n.nspname='druthion_test';"

check () { if [ "$2" = "$3" ]; then echo "  PASS  $1"
  else echo "  FAIL  $1"; echo "        expected: $2"; echo "        actual:   $3"; FAILURES=$((FAILURES+1)); fi; }

# Run a statement as a role and report RAISED / OK / the value.
as_role () { # $1 role  $2 sql-returning-notice
  val "do \$\$ begin set local role $1; $2 reset role;
       exception when insufficient_privilege then reset role; raise notice 'RAISED'; end \$\$;" 2>&1 \
    | grep -oE 'RAISED|OK|[0-9]+ rows' | head -1
}

echo "════ setup — a schema built UNDER the live-shaped bad default ACL ════"
run -f "$HERE/harden_client_acl_fixture.sql" >/dev/null || exit 1
BEFORE="$(val "$ACL_SQL")"
BEFORE_DEF="$(val "$DEFACL_SQL")"

echo "════ the state the migration exists to fix, measured before it runs ════"
check "anon can execute the helpers despite every 'revoke from public' in the repo" "t" \
      "$(val "select has_function_privilege('anon','druthion_test.fn_effective_interface_privileges(bigint,bigint)','EXECUTE');")"
check "authenticated holds TRUNCATE, which no RLS policy can gate" "t" \
      "$(val "select has_table_privilege('authenticated','druthion_test.legal_entity','TRUNCATE');")"
check "anon holds SELECT on application tables" "t" \
      "$(val "select has_table_privilege('anon','druthion_test.legal_entity','SELECT');")"
# ⚠️ The privilege-matrix oracle. fn_effective_interface_privileges never
#    references auth.uid(), so EXECUTE alone is enough to enumerate anyone.
check "anon can enumerate another user's privilege matrix (the oracle)" "1" \
      "$(as_anon "select count(*) from druthion_test.fn_effective_interface_privileges(100,1);")"

echo "════ ⚠️ preflight must REFUSE while a client role can create objects ════"
run -c "grant create on schema druthion_test to authenticated;" >/dev/null
GATE="$($PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q -f "$MIG" 2>&1)"
if echo "$GATE" | grep -q "hold CREATE on schema druthion_test"; then
  echo "  PASS  refuses when a client role holds CREATE (it could re-open every door)"
else
  echo "  FAIL  a client role with CREATE did not stop the migration"; FAILURES=$((FAILURES+1))
fi
check "nothing was changed by the refused run" "$BEFORE" "$(val "$ACL_SQL")"
run -c "revoke create on schema druthion_test from authenticated;" >/dev/null

echo "════ forward ════"
run -f "$MIG" >/dev/null || exit 1
AFTER="$(val "$ACL_SQL")"
AFTER_DEF="$(val "$DEFACL_SQL")"

echo "════ functions ════"
check "anon can no longer execute the privilege-matrix helper" "f" \
      "$(val "select has_function_privilege('anon','druthion_test.fn_effective_interface_privileges(bigint,bigint)','EXECUTE');")"
check "the oracle is closed to anon (raises, not empty)" "RAISED" \
      "$(as_role anon "perform 1 from druthion_test.fn_effective_interface_privileges(100,1);")"
check "no function but fn_platform_initialized is anon-executable" "0" \
      "$(val "select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
              where n.nspname='druthion_test' and p.prokind='f' and p.proname<>'fn_platform_initialized'
                and has_function_privilege('anon',p.oid,'EXECUTE');")"
check "no function in the schema is PUBLIC-executable" "0" \
      "$(val "select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
              where n.nspname='druthion_test' and p.prokind='f'
                and has_function_privilege('public',p.oid,'EXECUTE');")"

echo "════ the pre-authentication flow still works ════"
check "anon keeps EXECUTE on fn_platform_initialized" "t" \
      "$(val "select has_function_privilege('anon','druthion_test.fn_platform_initialized()','EXECUTE');")"
check "anon keeps USAGE on the schema (PostgREST needs it to reach that function)" "t" \
      "$(val "select has_schema_privilege('anon','druthion_test','USAGE');")"
# The fixture has an ADMIN row, so the honest expectation is `t`. What is being
# proved is that the call SUCCEEDS as anon, not any particular answer.
check "and anon can actually still call it" "t" \
      "$(as_anon "select druthion_test.fn_platform_initialized();")"

echo "════ ⚠️ policy helpers keep authenticated EXECUTE — and reads still work ════"
# The ACL check and the behaviour check are both here on purpose: the grant being
# present is not the same claim as the query succeeding.
for FN in "fn_has_interface_privilege_in_org(bigint,text[],text)" "fn_is_active_app_user()" "fn_caller_organization_id()"; do
  check "authenticated still executes $FN" "t" \
        "$(val "select has_function_privilege('authenticated','druthion_test.$FN','EXECUTE');")"
done
check "an RLS-gated read still returns the caller's own tenant row" "1" \
      "$(as_user aaaaaaaa-0000-4000-8000-00000000000a "select count(*) from druthion_test.legal_entity;")"
check "and still returns nothing for the other tenant's" "0" \
      "$(as_user bbbbbbbb-0000-4000-8000-00000000000b "select count(*) from druthion_test.legal_entity;")"
# ⚠️ The column default at 20260910100000:126 is a non-policy reason the same
#    helper must stay executable. An insert that cannot evaluate its own default
#    fails with an error that looks nothing like a permissions decision.
check "an insert whose column default calls a helper still works" "OK" \
      "$(as_role authenticated "set local test.auth_uid='aaaaaaaa-0000-4000-8000-00000000000a';
          insert into druthion_test.app_user (auth_user_id) values (gen_random_uuid()); raise notice 'OK';")"

echo "════ the four functions deliberately closed to authenticated ════"
check "fn_auto_provision_admin_for_interface (trigger-only)" "f" \
      "$(val "select has_function_privilege('authenticated','druthion_test.fn_auto_provision_admin_for_interface()','EXECUTE');")"
check "fn_impersonation_scope (definer-nested only, and an oracle)" "f" \
      "$(val "select has_function_privilege('authenticated','druthion_test.fn_impersonation_scope(bigint,bigint,bigint)','EXECUTE');")"
check "fn_role_assignable_in (definer-nested only)" "f" \
      "$(val "select has_function_privilege('authenticated','druthion_test.fn_role_assignable_in(bigint,bigint)','EXECUTE');")"
check "fn_save_organization_application (RLS unproven)" "f" \
      "$(val "select has_function_privilege('authenticated','druthion_test.fn_save_organization_application(uuid,bigint,bigint,boolean,boolean,timestamptz,jsonb)','EXECUTE');")"
# ⚠️ Measurement 4, re-proved against the real trigger: closing the function to
#    every client role must NOT stop the trigger firing.
check "the trigger still fires after its function was closed to all clients" "OK" \
      "$(as_role authenticated "insert into druthion_test.application_interface
            (interface_id, application_id, module_id, interface_code) values (99,1,1,'PROBE'); raise notice 'OK';")"
check "and it really wrote its row" "1" \
      "$(val "select count(*) from druthion_test.provision_log where note='provisioned PROBE';")"

echo "════ tables ════"
check "no client role holds TRUNCATE, REFERENCES, TRIGGER or MAINTAIN anywhere" "0" \
      "$(val "select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace
              cross join lateral aclexplode(c.relacl) a join pg_roles g on g.oid=a.grantee
              where n.nspname='druthion_test' and g.rolname in ('anon','authenticated')
                and a.privilege_type in ('TRUNCATE','REFERENCES','TRIGGER','MAINTAIN');")"
check "anon holds no relation privilege at all" "0" \
      "$(val "select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace
              cross join lateral aclexplode(c.relacl) a join pg_roles g on g.oid=a.grantee
              where n.nspname='druthion_test' and g.rolname='anon';")"
# ⚠️ THE PRESERVATION CHECK. "Harden the ACL" is trivially satisfiable by
#    revoking everything, which would take the product down. These four must
#    survive untouched.
for P in SELECT INSERT UPDATE DELETE; do
  check "authenticated keeps $P on legal_entity (RLS-backed behaviour depends on it)" "t" \
        "$(val "select has_table_privilege('authenticated','druthion_test.legal_entity','$P');")"
done
check "authenticated keeps sequence USAGE (bigserial inserts need it)" "t" \
      "$(val "select has_sequence_privilege('authenticated','druthion_test.app_user_user_id_seq','USAGE');")"

echo "════ Stage 2A tables — DELETE removed regardless of which migration ran first ════"
check "authenticated holds no DELETE on ar_invoice" "f" \
      "$(val "select has_table_privilege('authenticated','druthion_test.ar_invoice','DELETE');")"
check "authenticated holds no DELETE on payment" "f" \
      "$(val "select has_table_privilege('authenticated','druthion_test.payment','DELETE');")"
check "and the delete RAISES rather than reporting zero rows" "RAISED" \
      "$(as_role authenticated "delete from druthion_test.ar_invoice; raise notice 'OK';")"

echo "════ default privileges — FUTURE objects are deny-by-default ════"
run -c "create table druthion_test.zz_future (id int); create sequence druthion_test.zz_future_seq;
        create function druthion_test.zz_future_fn() returns int language sql as 'select 1';" >/dev/null
check "a new table grants anon nothing" "f" \
      "$(val "select has_table_privilege('anon','druthion_test.zz_future','SELECT');")"
check "a new table grants authenticated nothing" "f" \
      "$(val "select has_table_privilege('authenticated','druthion_test.zz_future','SELECT');")"
check "a new table grants authenticated no TRUNCATE" "f" \
      "$(val "select has_table_privilege('authenticated','druthion_test.zz_future','TRUNCATE');")"
check "a new sequence grants anon nothing" "f" \
      "$(val "select has_sequence_privilege('anon','druthion_test.zz_future_seq','USAGE');")"
# ⚠️ THE HOLE THE MIGRATION CANNOT CLOSE, ASSERTED AS IT ACTUALLY IS.
#    `alter default privileges ... revoke execute on routines from public` is a
#    silent no-op (measured four ways -- see the note in the migration), so a new
#    function IS still world-executable. This check expects `t` deliberately: if
#    it ever starts returning `f`, PostgreSQL's behaviour changed and the
#    standing "every migration must revoke PUBLIC itself" rule can be retired.
#    Asserting the comfortable answer here would hide a live hole.
check "⚠️ a new function IS still world-executable (documented, unfixable here)" "t" \
      "$(val "select has_function_privilege('public','druthion_test.zz_future_fn()','EXECUTE');")"
# ⚠️ Reads proacl DIRECTLY. has_function_privilege('anon', ...) is TRUE whenever
#    PUBLIC holds EXECUTE, so it cannot tell "anon has its own grant" from "anon
#    inherits PUBLIC's" — and with the PUBLIC hole above still open it would
#    report failure no matter what the migration did.
check "...and the anon/authenticated ROUTINE defaults DID go (those were real entries)" "0" \
      "$(val "select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
              cross join lateral aclexplode(p.proacl) a join pg_roles g on g.oid=a.grantee
              where n.nspname='druthion_test' and p.proname='zz_future_fn'
                and g.rolname in ('anon','authenticated');")"
check "service_role still inherits its defaults" "t" \
      "$(val "select has_table_privilege('service_role','druthion_test.zz_future','SELECT');")"
run -c "grant select on druthion_test.zz_future to authenticated;" >/dev/null
check "an explicit grant still works on a new object" "t" \
      "$(val "select has_table_privilege('authenticated','druthion_test.zz_future','SELECT');")"
# ⚠️ THE INDEPENDENCE PROOF. Changing the default fixes nothing that already
#    exists — which is exactly why PART 4/5/6 exist and are not a footnote.
check "changing the default did NOT retroactively touch an existing table" "t" \
      "$(val "select has_table_privilege('service_role','druthion_test.legal_entity','SELECT');")"
run -c "drop table druthion_test.zz_future; drop sequence druthion_test.zz_future_seq;
        drop function druthion_test.zz_future_fn();" >/dev/null

echo "════ service_role is untouched ════"
check "service_role keeps schema USAGE" "t" "$(val "select has_schema_privilege('service_role','druthion_test','USAGE');")"
check "service_role keeps DELETE on the Stage 2A tables" "t" \
      "$(val "select has_table_privilege('service_role','druthion_test.ar_invoice','DELETE');")"
check "service_role can still execute every function" "0" \
      "$(val "select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
              where n.nspname='druthion_test' and p.prokind='f'
                and not has_function_privilege('service_role',p.oid,'EXECUTE');")"

echo "════ idempotency ════"
run -f "$MIG" >/dev/null || exit 1
check "second apply leaves the ACL unchanged" "$AFTER" "$(val "$ACL_SQL")"
check "second apply leaves the default ACL unchanged" "$AFTER_DEF" "$(val "$DEFACL_SQL")"

echo "════ rollback restores the exact previous ACL ════"
run -f "$RB" >/dev/null || exit 1
check "object ACL restored byte for byte" "$BEFORE" "$(val "$ACL_SQL")"
check "restore point dropped" "" "$(val "select to_regclass('druthion_test.acl_restore_point')::text;")"
check "policies untouched throughout (2 select + 1 insert + 1 mfin)" "4" \
      "$(val "select count(*) from pg_policies where schemaname='druthion_test';")"
check "the RLS-gated read works again" "1" \
      "$(as_user aaaaaaaa-0000-4000-8000-00000000000a "select count(*) from druthion_test.legal_entity;")"

# ⚠️ THE SHARED-TABLE PROPERTY. acl_restore_point is written by BOTH this
# migration and 20260913200000. Each rollback must delete only its own rows and
# must NOT drop the table while the other migration still owns some — otherwise
# rolling back one silently destroys the other's ability to roll back at all.
echo "════ coexistence with 20260913200000 on the shared restore point ════"
run -f "$MIG" >/dev/null || exit 1
run -c "insert into druthion_test.acl_restore_point
          (migration, table_name, grantee, privilege, change)
        values ('20260913200000_mfin_transaction_rls','ar_invoice','authenticated','DELETE','REVOKED');" >/dev/null
MINE_BEFORE="$(val "select count(*) from druthion_test.acl_restore_point
                    where migration='20260913190000_harden_druthion_client_acl';")"
run -f "$RB" >/dev/null || exit 1
check "the other migration's row survives this rollback" "1" \
      "$(val "select count(*) from druthion_test.acl_restore_point
              where migration='20260913200000_mfin_transaction_rls';")"
check "the table is NOT dropped while another migration owns rows" "druthion_test.acl_restore_point" \
      "$(val "select to_regclass('druthion_test.acl_restore_point')::text;")"
check "and this migration's own rows are all gone" "0" \
      "$(val "select count(*) from druthion_test.acl_restore_point
              where migration='20260913190000_harden_druthion_client_acl';")"
[ "$MINE_BEFORE" -gt 0 ] || { echo "  FAIL  this migration recorded nothing, so the check above proves nothing"; FAILURES=$((FAILURES+1)); }
run -c "delete from druthion_test.acl_restore_point;
        drop table druthion_test.acl_restore_point;" >/dev/null

echo "════ rollback is idempotent ════"
run -f "$RB" >/dev/null || exit 1
check "ACL still the prior state after a second rollback" "$BEFORE" "$(val "$ACL_SQL")"

# ⚠️ THE COUNTERFACTUAL THAT MAKES THE ROLLBACK CHECK MEAN ANYTHING.
# "Restores the prior state" is trivially satisfied by a rollback that grants
# anon EXECUTE on everything — correct above, where anon started with it. It is
# WRONG on a database where anon never had it: there, that rollback leaves the
# schema MORE OPEN than it started.
echo "════ counterfactual — a database where anon NEVER had EXECUTE ════"
run -c "revoke execute on all functions in schema druthion_test from anon;
        revoke all on all tables in schema druthion_test from anon;
        revoke all on all sequences in schema druthion_test from anon;" >/dev/null
NAKED="$(val "$ACL_SQL")"
run -f "$MIG" >/dev/null || exit 1
check "nothing recorded for anon when there was nothing to revoke" "0" \
      "$(val "select count(*) from druthion_test.acl_restore_point
              where migration='20260913190000_harden_druthion_client_acl' and grantee='anon' and change='REVOKED';")"
run -f "$RB" >/dev/null || exit 1
check "rollback granted anon NOTHING back — no widening" "$NAKED" "$(val "$ACL_SQL")"

# ⚠️ THE MIRROR. One rollback has to be correct in both worlds, which is only
# possible if it reads what was recorded rather than assuming.
echo "════ counterfactual — the assertion that guards the whole design ════"
# Break measurement 2 on purpose: make a policy helper un-executable and confirm
# the migration REFUSES rather than taking every RLS-gated read down with it.
run -f "$HERE/harden_client_acl_fixture.sql" >/dev/null || exit 1
# Written to a file rather than inlined: the function body needs dollar quoting,
# and nesting that inside "$( ... -c " ... " )" is a shell-quoting trap.
BREAK_SQL="$(mktemp)"
cat > "$BREAK_SQL" <<'BREAKEOF'
revoke all on function druthion_test.fn_is_active_app_user() from public, authenticated;
BREAKEOF
run -f "$BREAK_SQL" >/dev/null || exit 1
rm -f "$BREAK_SQL"
CF="$($PSQL_BIN ${CONN:+"$CONN"} -v ON_ERROR_STOP=1 -q -f "$MIG" 2>&1)"
if echo "$CF" | grep -q "named in an RLS policy but authenticated can no longer execute"; then
  echo "  PASS  refuses when a policy helper would be left un-executable, and names it"
  echo "$CF" | grep -oE "fn_[a-z_]+ \(used by [a-z_]+\)" | head -2 | sed 's/^/        /'
else
  echo "  FAIL  the migration did not catch an un-executable policy helper"; FAILURES=$((FAILURES+1))
fi

echo
if [ "$FAILURES" -eq 0 ]; then echo "════ ALL PROPERTIES HOLD ════"; else echo "════ $FAILURES FAILURE(S) ════"; fi
exit "$FAILURES"
