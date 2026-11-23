-- Druthion One -- server-side regression suite for the access-control invariants (item 7).
--
-- WHY THIS FILE EXISTS
-- Most of the item 7 checklist can be satisfied by the browser and still be false. "Organization
-- A admin cannot create Organization B users" and "READ-only page has no New/Edit/Delete" are
-- statements about the DATABASE; a UI test only proves the screen does not offer the action.
-- These assertions go around the UI entirely and speak to Postgres as the `authenticated` role.
--
-- HOW TO RUN
--   psql "$SUPABASE_DB_URL" -v ON_ERROR_STOP=1 -f access_control_invariants_test.sql
-- Every test runs inside one transaction that ROLLS BACK at the end: it seeds its own data and
-- leaves nothing behind. Run it against a scratch or test project, never production -- a failed
-- assertion aborts the transaction, which is the intended behaviour, but the seeding itself
-- briefly writes real rows.
--
-- REQUIRES migrations 20260910100000, 20260910110000 and 20260910120000 to be applied.
--
-- HOW AN ADMINISTRATOR IS SIMULATED
-- RLS reads auth.uid(), which reads request.jwt.claims. Setting that GUC and SET ROLE
-- authenticated reproduces exactly what PostgREST does for a signed-in browser -- the same
-- technique 20260909030000 used to diagnose the missing app_user_select policy.

\set ON_ERROR_STOP on

begin;

-- ============================================================================
-- Seed: two organizations, one administrator in each, one ordinary user in A.
-- ============================================================================
set local role postgres;

insert into druthion_test.organization (organization_code, organization_name, status)
values ('TESTORGA', 'Test Org A', true), ('TESTORGB', 'Test Org B', true);

create temporary table t_ids as
select
  (select organization_id from druthion_test.organization where organization_code = 'TESTORGA') as org_a,
  (select organization_id from druthion_test.organization where organization_code = 'TESTORGB') as org_b,
  '00000000-0000-4000-8000-0000000000a1'::uuid as auth_admin_a,
  '00000000-0000-4000-8000-0000000000b1'::uuid as auth_admin_b;

insert into druthion_test.app_user (organization_id, email, display_name, status, auth_user_id)
select org_a, 'admin-a@test.invalid', 'Admin A', true, auth_admin_a from t_ids
union all
select org_b, 'admin-b@test.invalid', 'Admin B', true, auth_admin_b from t_ids
union all
select org_a, 'member-a@test.invalid', 'Member A', true, null from t_ids;

-- Both administrators hold the global ADMIN role in their own organization, so each has
-- assignment authority exactly where they should and nowhere else.
insert into druthion_test.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
select au.user_id, r.role_id, au.organization_id, ai.application_id, ai.module_id, ai.interface_id, true
from druthion_test.app_user au
cross join (select role_id from druthion_test.role where role_code = 'ADMIN') r
cross join druthion_test.application_interface ai
where au.email in ('admin-a@test.invalid', 'admin-b@test.invalid') and ai.status = true;

create or replace function pg_temp.become(p_auth_user_id uuid) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_auth_user_id, 'role', 'authenticated')::text, true);
  execute 'set local role authenticated';
end $$;

create or replace function pg_temp.ok(p_condition boolean, p_label text) returns void language plpgsql as $$
begin
  if p_condition then
    raise notice 'PASS  %', p_label;
  else
    raise exception 'FAIL  %', p_label;
  end if;
end $$;

-- ============================================================================
-- 1. Cross-organization user creation is refused BY THE DATABASE.
--    Before 20260910100000 this insert succeeded -- the only thing stopping it was the form.
-- ============================================================================
do $$
declare v_org_b bigint; v_auth_a uuid; v_blocked boolean := false;
begin
  select org_b, auth_admin_a into v_org_b, v_auth_a from t_ids;
  perform pg_temp.become(v_auth_a);
  begin
    insert into druthion_test.app_user (organization_id, email, display_name, status)
    values (v_org_b, 'smuggled@test.invalid', 'Smuggled', true);
  exception when insufficient_privilege or check_violation then
    v_blocked := true;
  end;
  reset role;
  perform pg_temp.ok(v_blocked, 'Org A admin cannot create a user in Org B');
end $$;

-- ============================================================================
-- 2. Omitting organization_id resolves it from the session, not from the request.
-- ============================================================================
do $$
declare v_org_a bigint; v_auth_a uuid; v_landed bigint;
begin
  select org_a, auth_admin_a into v_org_a, v_auth_a from t_ids;
  perform pg_temp.become(v_auth_a);
  insert into druthion_test.app_user (email, display_name, status)
  values ('derived@test.invalid', 'Derived Org', true);
  reset role;
  select organization_id into v_landed from druthion_test.app_user where email = 'derived@test.invalid';
  perform pg_temp.ok(v_landed = v_org_a, 'Omitted organization_id defaults to the caller''s organization');
end $$;

-- ============================================================================
-- 3. A user_role can never name an organization other than its user's.
--    Asserted as `postgres`, bypassing RLS entirely: this must hold structurally, not because
--    a policy caught it.
-- ============================================================================
do $$
declare v_org_b bigint; v_member bigint; v_blocked boolean := false;
begin
  select org_b into v_org_b from t_ids;
  select user_id into v_member from druthion_test.app_user where email = 'member-a@test.invalid';
  begin
    insert into druthion_test.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
    select v_member, r.role_id, v_org_b, ai.application_id, ai.module_id, ai.interface_id, true
    from druthion_test.role r, druthion_test.application_interface ai
    where r.role_code = 'ADMIN' and ai.status = true limit 1;
  exception when foreign_key_violation then
    v_blocked := true;
  end;
  perform pg_temp.ok(v_blocked, 'user_role cannot point at an organization other than its user''s');
end $$;

-- ============================================================================
-- 4. Removing a role deactivates EVERY row that role produced -- never a subset.
-- ============================================================================
do $$
declare
  v_org_a bigint; v_auth_a uuid; v_member bigint; v_role bigint;
  v_before int; v_after int; v_result jsonb;
begin
  select org_a, auth_admin_a into v_org_a, v_auth_a from t_ids;
  select user_id into v_member from druthion_test.app_user where email = 'member-a@test.invalid';
  select role_id into v_role from druthion_test.role where role_code = 'ADMIN';

  perform pg_temp.become(v_auth_a);
  perform druthion_test.fn_assign_access(array[v_member], array[v_org_a], v_role);
  reset role;

  select count(*) into v_before from druthion_test.user_role
  where user_id = v_member and organization_id = v_org_a and role_id = v_role and status = true;
  perform pg_temp.ok(v_before > 1, 'Assignment produced more than one interface row (precondition)');

  perform pg_temp.become(v_auth_a);
  v_result := druthion_test.fn_remove_access(v_member, v_org_a, v_role);
  reset role;

  select count(*) into v_after from druthion_test.user_role
  where user_id = v_member and organization_id = v_org_a and role_id = v_role and status = true;

  perform pg_temp.ok(v_after = 0, 'Remove Access deactivates every row of the assignment');
  perform pg_temp.ok((v_result->>'rows_deactivated')::int = v_before, 'Receipt row count matches what was deactivated');
  perform pg_temp.ok(v_result->>'affected_table' = 'user_role', 'Receipt names the affected table');
  perform pg_temp.ok((v_result->>'audit_reference') is not null, 'Receipt carries an audit reference');
end $$;

-- ============================================================================
-- 5. Re-assigning after a removal REACTIVATES. Before 20260910110000 the anti-join in
--    fn_assign_access matched the deactivated row and silently created nothing.
-- ============================================================================
do $$
declare
  v_org_a bigint; v_auth_a uuid; v_member bigint; v_role bigint; v_result jsonb; v_active int;
begin
  select org_a, auth_admin_a into v_org_a, v_auth_a from t_ids;
  select user_id into v_member from druthion_test.app_user where email = 'member-a@test.invalid';
  select role_id into v_role from druthion_test.role where role_code = 'ADMIN';

  perform pg_temp.become(v_auth_a);
  v_result := druthion_test.fn_assign_access(array[v_member], array[v_org_a], v_role);
  reset role;

  select count(*) into v_active from druthion_test.user_role
  where user_id = v_member and organization_id = v_org_a and role_id = v_role and status = true;

  perform pg_temp.ok(v_active > 0, 'Re-assigning after removal restores access');
  perform pg_temp.ok((v_result->>'rows_reactivated')::int > 0, 'Re-assignment reactivates rather than silently skipping');
end $$;

-- ============================================================================
-- 6. Access from a SECOND role survives removing the first.
--    This is the invariant most likely to regress, because the naive implementation of
--    "remove access" deletes by interface rather than by assignment.
-- ============================================================================
do $$
declare
  v_org_a bigint; v_auth_a uuid; v_member bigint; v_admin_role bigint; v_second_role bigint;
  v_shared_interface bigint; v_still_there int;
begin
  select org_a, auth_admin_a into v_org_a, v_auth_a from t_ids;
  select user_id into v_member from druthion_test.app_user where email = 'member-a@test.invalid';
  select role_id into v_admin_role from druthion_test.role where role_code = 'ADMIN';
  select interface_id into v_shared_interface from druthion_test.application_interface where status = true order by interface_id limit 1;

  insert into druthion_test.role (role_code, role_name, role_description, organization_id, status)
  values ('TESTSECOND', 'Test Second Role', 'Overlaps ADMIN on one interface', null, true)
  returning role_id into v_second_role;

  insert into druthion_test.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  select v_second_role, v_shared_interface, p.privilege_id, 'ALLOW', true
  from druthion_test.privilege p where p.privilege_code = 'READ';

  perform pg_temp.become(v_auth_a);
  perform druthion_test.fn_assign_access(array[v_member], array[v_org_a], v_second_role);
  perform druthion_test.fn_remove_access(v_member, v_org_a, v_admin_role);
  reset role;

  select count(*) into v_still_there from druthion_test.user_role
  where user_id = v_member and organization_id = v_org_a
    and interface_id = v_shared_interface and status = true;

  perform pg_temp.ok(v_still_there > 0, 'Access granted by another active role survives the removal');
end $$;

-- ============================================================================
-- 7. The last System Administrator in an organization cannot be removed.
-- ============================================================================
do $$
declare
  v_org_b bigint; v_auth_b uuid; v_admin_b bigint; v_role bigint; v_blocked boolean := false;
begin
  select org_b, auth_admin_b into v_org_b, v_auth_b from t_ids;
  select user_id into v_admin_b from druthion_test.app_user where email = 'admin-b@test.invalid';
  select role_id into v_role from druthion_test.role where role_code = 'ADMIN';

  perform pg_temp.become(v_auth_b);
  begin
    perform druthion_test.fn_remove_access(v_admin_b, v_org_b, v_role);
  exception when others then
    v_blocked := true;
  end;
  reset role;
  perform pg_temp.ok(v_blocked, 'Refuses to remove the last System Administrator in an organization');
end $$;

-- ============================================================================
-- 8. Org A's administrator cannot remove access in Org B.
-- ============================================================================
do $$
declare
  v_org_b bigint; v_auth_a uuid; v_admin_b bigint; v_role bigint; v_blocked boolean := false;
begin
  select org_b, auth_admin_a into v_org_b, v_auth_a from t_ids;
  select user_id into v_admin_b from druthion_test.app_user where email = 'admin-b@test.invalid';
  select role_id into v_role from druthion_test.role where role_code = 'ADMIN';

  perform pg_temp.become(v_auth_a);
  begin
    perform druthion_test.fn_remove_access(v_admin_b, v_org_b, v_role);
  exception when others then
    v_blocked := true;
  end;
  reset role;
  perform pg_temp.ok(v_blocked, 'Org A admin cannot remove access in Org B');
end $$;

-- ============================================================================
-- 9. An organization-owned role cannot be assigned in another organization.
-- ============================================================================
do $$
declare
  v_org_a bigint; v_org_b bigint; v_auth_b uuid; v_admin_b bigint;
  v_scoped_role bigint; v_interface bigint; v_blocked boolean := false;
begin
  select org_a, org_b, auth_admin_b into v_org_a, v_org_b, v_auth_b from t_ids;
  select user_id into v_admin_b from druthion_test.app_user where email = 'admin-b@test.invalid';
  select interface_id into v_interface from druthion_test.application_interface where status = true order by interface_id limit 1;

  insert into druthion_test.role (role_code, role_name, role_description, organization_id, status)
  values ('TESTSCOPEDA', 'Test Scoped To A', 'Owned by Org A', v_org_a, true)
  returning role_id into v_scoped_role;

  insert into druthion_test.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  select v_scoped_role, v_interface, p.privilege_id, 'ALLOW', true
  from druthion_test.privilege p where p.privilege_code = 'READ';

  perform pg_temp.become(v_auth_b);
  begin
    perform druthion_test.fn_assign_access(array[v_admin_b], array[v_org_b], v_scoped_role);
  exception when others then
    v_blocked := true;
  end;
  reset role;
  perform pg_temp.ok(v_blocked, 'An Org A-scoped role cannot be assigned in Org B');
end $$;

-- ============================================================================
-- 10. The audit trail records what changed, and anon cannot execute the write functions.
-- ============================================================================
do $$
declare v_rows int; v_anon_can boolean;
begin
  select count(*) into v_rows from druthion_test.access_change_audit;
  perform pg_temp.ok(v_rows > 0, 'access_change_audit recorded the operations above');

  select bool_or(has_function_privilege('anon', p.oid, 'EXECUTE')) into v_anon_can
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'druthion_test' and p.proname in ('fn_assign_access', 'fn_remove_access');
  perform pg_temp.ok(coalesce(v_anon_can, false) = false, 'anon cannot execute the access-change functions');
end $$;

do $$ begin raise notice '--- all access-control invariants passed ---'; end $$;

rollback;
