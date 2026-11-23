-- Behaviour suite for 20260913185000_fix_role_scope_authorization.sql
--
-- Run AFTER the fixture and AFTER the migration. Properties 1-9 live here;
-- property 10 (the counterfactual) needs the migration rolled back and re-applied
-- around it, so it lives in role_scope_authorization_verify.sh.
--
-- Every test runs as `authenticated` with a real auth.uid(), because the whole
-- authorization chain hangs off auth.uid() and testing as the owner would prove
-- nothing.

\set ON_ERROR_STOP on

create or replace function pg_temp.ok(p_pass boolean, p_label text) returns void
language plpgsql as $$
begin
  raise notice '%', case when p_pass then 'PASS ' else 'FAIL ' end || p_label;
end $$;

-- Calls a function as a given user and reports 'RAISED' or 'OK'. The exception
-- is caught so the suite keeps running and so we can assert on WHAT happened
-- rather than just that psql stopped.
create or replace function pg_temp.attempt(p_uid text, p_sql text) returns text
language plpgsql as $$
begin
  perform set_config('role', 'authenticated', true);
  perform set_config('test.auth_uid', p_uid, true);
  execute p_sql;
  perform set_config('role', 'none', true);
  return 'OK';
exception when others then
  perform set_config('role', 'none', true);
  return 'RAISED: ' || sqlerrm;
end $$;

do $$
declare
  ALICE constant text := 'aaaaaaaa-0000-4000-8000-00000000000a';  -- Alpha admin
  BETTY constant text := 'cccccccc-0000-4000-8000-00000000000c';  -- Beta admin
  r text;
  v_rip_before int; v_rip_after int;
  v_ur_before int;  v_ur_after int;
  v_n int;
  v_role_id bigint;
begin
  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 1/2. An Alpha administrator must not reach Beta''s own role ---';
  -- ══════════════════════════════════════════════════════════════════════════
  -- Alice is a confirmed ADMIN and holds ROLE_INTERFACES UPDATE -- in Alpha.
  -- She has no rows at all in Beta. Role 20 is owned by Beta.
  perform pg_temp.ok(
    (select count(*) from druthion_test.user_role where user_id = 100 and organization_id = 2) = 0,
    '0  precondition: Alice holds nothing in Beta');
  perform pg_temp.ok(
    (select organization_id from druthion_test.role where role_id = 20) = 2,
    '0  precondition: role 20 is owned by Beta');

  select count(*) into v_rip_before from druthion_test.role_interface_privilege where role_id = 20;
  select count(*) into v_ur_before  from druthion_test.user_role where user_id = 200;

  r := pg_temp.attempt(ALICE,
    'select druthion_test.fn_save_role_grants(20, ''[{"interface_id":11,"privilege_id":1}]''::jsonb, null)');
  perform pg_temp.ok(r like 'RAISED:%organization you do not administer%',
    '1  Alpha admin CANNOT change Beta role grants');

  r := pg_temp.attempt(ALICE, 'select druthion_test.fn_sync_role_holders(20)');
  perform pg_temp.ok(r like 'RAISED:%organization you do not administer%',
    '2  Alpha admin CANNOT sync Beta role holders');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 3/4. A refusal must change nothing ---';
  -- ══════════════════════════════════════════════════════════════════════════
  -- ⚠️ The point of these two. A check placed after the DELETE would still
  --    "refuse" -- and would already have destroyed the rows.
  select count(*) into v_rip_after from druthion_test.role_interface_privilege where role_id = 20;
  perform pg_temp.ok(v_rip_before = v_rip_after,
    '3  rejected save changed ZERO role_interface_privilege rows (' || v_rip_before || ' -> ' || v_rip_after || ')');

  select count(*) into v_ur_after from druthion_test.user_role where user_id = 200;
  perform pg_temp.ok(v_ur_before = v_ur_after,
    '4  rejected sync changed ZERO user_role rows (' || v_ur_before || ' -> ' || v_ur_after || ')');

  -- And the destructive direction, which is what the original proof exploited.
  r := pg_temp.attempt(ALICE,
    'select druthion_test.fn_save_role_grants(20, null, (select array_agg(role_interface_privilege_id)
       from druthion_test.role_interface_privilege where role_id = 20))');
  perform pg_temp.ok(r like 'RAISED:%',
    '4b Alpha admin cannot STRIP Beta''s role either');
  perform pg_temp.ok(
    (select count(*) from druthion_test.user_role where user_id = 200) = v_ur_before,
    '4c and Bob still holds every access row he started with');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 5/6. The legitimate same-organization administrator still works ---';
  -- ══════════════════════════════════════════════════════════════════════════
  -- ⚠️ Without these, "harden the function" is trivially satisfiable by refusing
  --    everyone, which would break the Role Permissions screen entirely.
  r := pg_temp.attempt(BETTY,
    'select druthion_test.fn_save_role_grants(20, ''[{"interface_id":11,"privilege_id":1}]''::jsonb, null)');
  perform pg_temp.ok(r = 'OK', '5  Beta admin CAN modify Beta''s own role');
  perform pg_temp.ok(
    (select count(*) from druthion_test.role_interface_privilege where role_id = 20 and interface_id = 11) = 1,
    '5b and the grant really landed');
  perform pg_temp.ok(
    (select count(*) from druthion_test.user_role where user_id = 200 and interface_id = 11) = 1,
    '5c and Bob''s holder row was synced for it');

  r := pg_temp.attempt(BETTY, 'select druthion_test.fn_sync_role_holders(20)');
  perform pg_temp.ok(r = 'OK', '6  authorized sync still works');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 7. fn_assign_access is untouched ---';
  -- ══════════════════════════════════════════════════════════════════════════
  r := pg_temp.attempt(BETTY, 'select druthion_test.fn_assign_access(array[500]::bigint[], array[2]::bigint[], 20)');
  perform pg_temp.ok(r = 'OK', '7  Beta admin can still assign Beta''s role in Beta');
  perform pg_temp.ok(
    (select count(*) from druthion_test.user_role where user_id = 500 and role_id = 20) > 0,
    '7b and Dana really received it');
  -- Its own pre-existing scope check must still refuse the cross-organization case.
  r := pg_temp.attempt(ALICE, 'select druthion_test.fn_assign_access(array[400]::bigint[], array[1]::bigint[], 20)');
  perform pg_temp.ok(r like 'RAISED:%different organization%',
    '7c and it still refuses Beta''s role into Alpha (20260910120000''s check intact)');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 8. fn_create_role_and_assign is untouched ---';
  -- ══════════════════════════════════════════════════════════════════════════
  r := pg_temp.attempt(ALICE,
    'select druthion_test.fn_create_role_and_assign(''ALPHA_NEW'', ''Alpha New Role'', null,
       ''[{"interface_id":14,"privilege_id":1}]''::jsonb, array[400]::bigint[], array[1]::bigint[])');
  perform pg_temp.ok(r = 'OK', '8  Alpha admin can still create a role and assign it');
  select role_id into v_role_id from druthion_test.role where role_code = 'ALPHA_NEW';
  perform pg_temp.ok(v_role_id is not null, '8b the role exists');
  -- ⚠️ It creates a GLOBAL role -- it never sets organization_id. If that ever
  --    changes, the new role would be org-owned and this migration's predicate
  --    would start governing it, so the assumption is asserted rather than assumed.
  perform pg_temp.ok(
    (select organization_id is null from druthion_test.role where role_id = v_role_id),
    '8c and it is GLOBAL, as fn_create_role_and_assign has always made them');
  perform pg_temp.ok(
    (select count(*) from druthion_test.user_role where user_id = 400 and role_id = v_role_id) > 0,
    '8d and Carl received it');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 9. GLOBAL roles: the documented contract, explicitly preserved ---';
  -- ══════════════════════════════════════════════════════════════════════════
  -- ⚠️ ACCESS_ROLE_PERMISSIONS describes itself as affecting "every user
  --    currently assigned that role, IN EVERY ORGANIZATION". Role 30 is global
  --    and held by Carl (Alpha) and Dana (Beta). An Alpha administrator editing
  --    it SHOULD reach Dana. Narrowing that would be inventing semantics, and
  --    this test exists to catch a future change that does.
  perform pg_temp.ok(
    (select organization_id is null from druthion_test.role where role_id = 30),
    '9  precondition: role 30 is global');
  perform pg_temp.ok(
    (select count(distinct organization_id) from druthion_test.user_role where role_id = 30) = 2,
    '9b precondition: it is held in both organizations');

  r := pg_temp.attempt(ALICE,
    'select druthion_test.fn_save_role_grants(30, ''[{"interface_id":11,"privilege_id":1}]''::jsonb, null)');
  perform pg_temp.ok(r = 'OK', '9c an Alpha admin CAN still edit a global role');
  select count(*) into v_n from druthion_test.user_role
  where role_id = 30 and organization_id = 2 and interface_id = 11;
  perform pg_temp.ok(v_n = 1,
    '9d and it still reaches Beta''s holder -- the cross-organization sweep is INTENDED for global roles');

  r := pg_temp.attempt(ALICE, 'select druthion_test.fn_sync_role_holders(30)');
  perform pg_temp.ok(r = 'OK', '9e sync on a global role is likewise unchanged');

  -- ── The predicate itself, directly ────────────────────────────────────────
  raise notice '--- the predicate, evaluated directly ---';
  perform set_config('test.auth_uid', ALICE, true);
  perform pg_temp.ok(druthion_test.fn_role_grants_scope_ok(30) = true,  'P1 Alice: global role  -> true');
  perform pg_temp.ok(druthion_test.fn_role_grants_scope_ok(20) = false, 'P2 Alice: Beta''s role  -> false');
  perform set_config('test.auth_uid', BETTY, true);
  perform pg_temp.ok(druthion_test.fn_role_grants_scope_ok(20) = true,  'P3 Betty: Beta''s role  -> true');
  perform pg_temp.ok(druthion_test.fn_role_grants_scope_ok(30) = true,  'P4 Betty: global role  -> true');
  -- ⚠️ A role id that does not exist resolves to NO owning organization, so it
  --    cannot be authorized against one. Refusing is the safe answer and is a
  --    deliberate behaviour change from "silently affect zero rows".
  perform pg_temp.ok(druthion_test.fn_role_grants_scope_ok(999999) = false, 'P5 unknown role id -> false');
  perform set_config('test.auth_uid', '', true);

  -- ── Shape assertions ──────────────────────────────────────────────────────
  raise notice '--- shape ---';
  select count(*) into v_n from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'druthion_test'
    and p.proname in ('fn_save_role_grants','fn_sync_role_holders','fn_role_grants_scope_ok')
    and p.prosecdef
    and array_to_string(p.proconfig, ',') like '%search_path=druthion_test, pg_temp%';
  perform pg_temp.ok(v_n = 3, 'S1 all three are SECURITY DEFINER with search_path pinned');

  perform pg_temp.ok(
    has_function_privilege('authenticated','druthion_test.fn_save_role_grants(bigint, jsonb, bigint[])','EXECUTE')
    and has_function_privilege('authenticated','druthion_test.fn_sync_role_holders(bigint)','EXECUTE'),
    'S2 authenticated still holds EXECUTE on both -- the fix is not a revoke');

  -- ⚠️ The predicate is NOT client-callable, and does not need to be: both
  --    callers are SECURITY DEFINER, and a nested call inside one runs with the
  --    definer's rights. Tests 5 and 6 passing while this is false is the proof.
  perform pg_temp.ok(
    not has_function_privilege('authenticated','druthion_test.fn_role_grants_scope_ok(bigint)','EXECUTE'),
    'S3 fn_role_grants_scope_ok is NOT granted to authenticated (definer-nested only)');

  select count(*) into v_n from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'druthion_test' and p.proname in ('fn_save_role_grants','fn_sync_role_holders');
  perform pg_temp.ok(v_n = 2, 'S4 exactly one overload of each -- no vulnerable definition left beside the fix');
end $$;
