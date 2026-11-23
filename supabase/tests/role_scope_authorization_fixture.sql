-- Fixture for 20260913185000_fix_role_scope_authorization.sql
--
-- ============================================================================
-- ⚠️ EVERY FUNCTION BELOW IS A VERBATIM COPY FROM AN APPLIED MIGRATION.
-- ============================================================================
-- Re-implementing them "equivalently" would test a different authorization
-- system than the one production runs. Sources:
--
--   fn_effective_interface_privileges   20260904120000
--   fn_is_confirmed_administrator       20260906150000
--   fn_has_any_interface_privilege      20260906150000
--   fn_has_interface_privilege_in_org   20260906150000
--   fn_caller_organization_id           20260910100000
--   fn_role_assignable_in               20260910120000
--   fn_assign_access                    20260910120000 (v3, the one with the scope check)
--   fn_create_role_and_assign           20260906150000
--
-- The two functions UNDER TEST -- fn_save_role_grants and fn_sync_role_holders --
-- are deliberately NOT defined here. The migration replaces them, so the fixture
-- installs the 20260906150000 (vulnerable) originals and lets the migration do
-- its job; the harness measures the defect before applying and its absence after.
--
-- ⚠️ Dropped and rebuilt on every run. The harness applies and rolls back the
--    migration repeatedly, and a fixture that topped up an existing schema would
--    measure each run against a baseline the previous one left behind.

drop schema if exists druthion_test cascade;
drop schema if exists auth cascade;

do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated; end if;
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon; end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then create role service_role bypassrls; end if;
end $$;

create schema druthion_test;
create schema auth;
create or replace function auth.uid() returns uuid language sql stable as $$
  select nullif(current_setting('test.auth_uid', true), '')::uuid;
$$;
grant usage on schema druthion_test to anon, authenticated, service_role;

-- ── Tables ───────────────────────────────────────────────────────────────────
create table druthion_test.organization (
  organization_id bigserial primary key, organization_name text, status boolean default true);
create table druthion_test.app_user (
  user_id bigserial primary key, auth_user_id uuid, organization_id bigint, status boolean default true);
create table druthion_test.role (
  role_id bigserial primary key, role_code text unique, role_name text, role_description text,
  status boolean default true,
  -- ⚠️ 20260910120000: NULL = global/platform role, else the owning organization.
  organization_id bigint references druthion_test.organization (organization_id));
create table druthion_test.privilege (privilege_id bigserial primary key, privilege_code text);
create table druthion_test.application (application_id bigserial primary key, application_code text);
create table druthion_test.application_module (module_id bigserial primary key, application_id bigint);
create table druthion_test.application_interface (
  interface_id bigserial primary key, application_id bigint, module_id bigint,
  interface_code text, interface_name text, status boolean default true);
create table druthion_test.role_interface_privilege (
  role_interface_privilege_id bigserial primary key, role_id bigint, interface_id bigint,
  privilege_id bigint, effect text default 'ALLOW', status boolean default true);
create table druthion_test.user_role (
  user_role_id bigserial primary key, user_id bigint, role_id bigint, organization_id bigint,
  application_id bigint, module_id bigint, interface_id bigint, status boolean default true,
  updated_at timestamptz default now());
create table druthion_test.access_change_audit (
  access_change_audit_id bigserial primary key, action text, actor_user_id bigint,
  target_user_id bigint, organization_id bigint, role_id bigint,
  previous_role_ids bigint[], resulting_role_ids bigint[], interface_ids bigint[],
  rows_created int, rows_reactivated int, created_at timestamptz default now());

-- ── Helper functions, verbatim ───────────────────────────────────────────────
create or replace function druthion_test.fn_effective_interface_privileges(
  p_user_id bigint, p_organization_id bigint)
returns table (interface_id bigint, privilege_id bigint)
language sql stable security definer set search_path = druthion_test, pg_temp as $$
  with granted as (
    select distinct ur.interface_id, rip.privilege_id
    from druthion_test.user_role ur
    join druthion_test.role_interface_privilege rip
      on rip.role_id = ur.role_id
     and rip.interface_id = ur.interface_id
     and rip.status = true
     and rip.effect = 'ALLOW'
    where ur.user_id = p_user_id
      and ur.organization_id = p_organization_id
      and ur.status = true
  )
  select g.interface_id, g.privilege_id
  from granted g
  join druthion_test.privilege p on p.privilege_id = g.privilege_id
  where p.privilege_code <> 'FULL_ACCESS'
  union
  select g.interface_id, cp.privilege_id
  from granted g
  join druthion_test.privilege p on p.privilege_id = g.privilege_id
  join druthion_test.privilege cp on cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
  where p.privilege_code = 'FULL_ACCESS';
$$;

create or replace function druthion_test.fn_is_confirmed_administrator()
returns boolean language sql stable security definer set search_path = druthion_test, pg_temp as $$
  select exists (
    select 1 from druthion_test.app_user au
    join druthion_test.user_role ur on ur.user_id = au.user_id and ur.status = true
    join druthion_test.role r on r.role_id = ur.role_id and r.role_code = 'ADMIN' and r.status = true
    where au.auth_user_id = auth.uid() and au.status = true);
$$;

create or replace function druthion_test.fn_has_any_interface_privilege(
  p_interface_codes text[], p_privilege_code text default 'READ')
returns boolean language sql stable security definer set search_path = druthion_test, pg_temp as $$
  select exists (
    select 1 from druthion_test.app_user au
    join druthion_test.user_role ur on ur.user_id = au.user_id and ur.status = true
    join druthion_test.fn_effective_interface_privileges(au.user_id, ur.organization_id) fp on true
    join druthion_test.application_interface ai on ai.interface_id = fp.interface_id
    join druthion_test.privilege pr on pr.privilege_id = fp.privilege_id
    where au.auth_user_id = auth.uid()
      and ai.interface_code = any(p_interface_codes)
      and pr.privilege_code = p_privilege_code);
$$;

create or replace function druthion_test.fn_has_interface_privilege_in_org(
  p_organization_id bigint, p_interface_codes text[], p_privilege_code text default 'READ')
returns boolean language sql stable security definer set search_path = druthion_test, pg_temp as $$
  select exists (
    select 1 from druthion_test.app_user au
    join druthion_test.fn_effective_interface_privileges(au.user_id, p_organization_id) fp on true
    join druthion_test.application_interface ai on ai.interface_id = fp.interface_id
    join druthion_test.privilege pr on pr.privilege_id = fp.privilege_id
    where au.auth_user_id = auth.uid() and au.status = true
      and ai.interface_code = any(p_interface_codes)
      and pr.privilege_code = p_privilege_code);
$$;

create or replace function druthion_test.fn_caller_organization_id()
returns bigint language sql stable security definer set search_path = druthion_test, pg_temp as $$
  select organization_id from druthion_test.app_user
  where auth_user_id = auth.uid() and status = true limit 1;
$$;

create or replace function druthion_test.fn_role_assignable_in(p_role_id bigint, p_organization_id bigint)
returns boolean language sql stable security definer set search_path = druthion_test, pg_temp as $$
  select exists (
    select 1 from druthion_test.role r
    where r.role_id = p_role_id and r.status = true
      and (r.organization_id is null or r.organization_id = p_organization_id));
$$;

-- ── fn_assign_access, verbatim from 20260910120000 ──────────────────────────
create or replace function druthion_test.fn_assign_access(
  p_user_ids bigint[], p_organization_ids bigint[], p_role_id bigint)
returns jsonb language plpgsql security definer set search_path = druthion_test, pg_temp as $$
declare
  v_caller_id bigint; v_interface_ids bigint[]; v_created_total int := 0;
  v_reactivated_total int := 0; v_row_count int; v_user_id bigint; v_org_id bigint;
  v_invalid_user_ids bigint[]; v_invalid_org_ids bigint[]; v_total_candidates int;
  v_previous_roles bigint[]; v_resulting_roles bigint[]; v_audit_ids bigint[] := '{}'; v_audit_id bigint;
begin
  if p_user_ids is null or array_length(p_user_ids, 1) is null then
    raise exception 'At least one app user is required.'; end if;
  if p_organization_ids is null or array_length(p_organization_ids, 1) is null then
    raise exception 'At least one organization is required.'; end if;
  if p_role_id is null then raise exception 'A role is required.'; end if;

  select user_id into v_caller_id from druthion_test.app_user where auth_user_id = auth.uid() and status = true;
  if v_caller_id is null then raise exception 'No active app user found for the current session.'; end if;

  if not exists (select 1 from druthion_test.role where role_id = p_role_id and status = true) then
    raise exception 'Role % is unknown or inactive.', p_role_id; end if;

  select array_agg(o) into v_invalid_org_ids from unnest(p_organization_ids) as o
  where not exists (select 1 from druthion_test.organization where organization_id = o and status = true);
  select array_agg(u) into v_invalid_user_ids from unnest(p_user_ids) as u
  where not exists (select 1 from druthion_test.app_user where user_id = u and status = true);
  if v_invalid_org_ids is not null or v_invalid_user_ids is not null then
    raise exception 'One or more requested users or organizations are invalid or inactive.'; end if;

  -- Role scope: an organization-owned role cannot be assigned outside its organization.
  select array_agg(o) into v_invalid_org_ids from unnest(p_organization_ids) as o
  where not druthion_test.fn_role_assignable_in(p_role_id, o);
  if v_invalid_org_ids is not null then
    raise exception 'This role belongs to a different organization and cannot be assigned there.'; end if;

  select array_agg(u) into v_invalid_user_ids from unnest(p_user_ids) as u
  where exists (select 1 from druthion_test.app_user au
    where au.user_id = u and not (au.organization_id = any(p_organization_ids)));
  if v_invalid_user_ids is not null then
    raise exception 'One or more users do not belong to the requested organization. A user belongs to exactly one organization.'; end if;

  foreach v_org_id in array p_organization_ids loop
    if not exists (
      select 1 from druthion_test.user_role ur
      join druthion_test.fn_effective_interface_privileges(v_caller_id, ur.organization_id) fp on true
      join druthion_test.application_interface ai on ai.interface_id = fp.interface_id
      where ur.user_id = v_caller_id and ur.organization_id = v_org_id and ur.status = true
        and ai.interface_code in ('USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS')
    ) then
      raise exception 'You do not have permission to assign access in organization %.', v_org_id; end if;
  end loop;

  select array_agg(distinct interface_id) into v_interface_ids
  from druthion_test.role_interface_privilege
  where role_id = p_role_id and status = true and effect = 'ALLOW';
  if v_interface_ids is null or array_length(v_interface_ids, 1) is null then
    raise exception 'This role has no active interface grants to assign.'; end if;

  foreach v_user_id in array p_user_ids loop
    foreach v_org_id in array p_organization_ids loop
      select coalesce(array_agg(distinct ur.role_id), '{}') into v_previous_roles
      from druthion_test.user_role ur
      where ur.user_id = v_user_id and ur.organization_id = v_org_id and ur.status = true;

      update druthion_test.user_role ur set status = true, updated_at = now()
      where ur.user_id = v_user_id and ur.organization_id = v_org_id
        and ur.role_id = p_role_id and ur.status = false and ur.interface_id = any(v_interface_ids);
      get diagnostics v_row_count = row_count;
      v_reactivated_total := v_reactivated_total + v_row_count;

      insert into druthion_test.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
      select v_user_id, p_role_id, v_org_id, ai.application_id, ai.module_id, ai.interface_id, true
      from druthion_test.application_interface ai
      where ai.interface_id = any(v_interface_ids) and ai.status = true
        and not exists (select 1 from druthion_test.user_role ur2
          where ur2.user_id = v_user_id and ur2.organization_id = v_org_id
            and ur2.role_id = p_role_id and ur2.interface_id = ai.interface_id);
      get diagnostics v_row_count = row_count;
      v_created_total := v_created_total + v_row_count;

      select coalesce(array_agg(distinct ur.role_id), '{}') into v_resulting_roles
      from druthion_test.user_role ur
      where ur.user_id = v_user_id and ur.organization_id = v_org_id and ur.status = true;

      insert into druthion_test.access_change_audit
        (action, actor_user_id, target_user_id, organization_id, role_id,
         previous_role_ids, resulting_role_ids, interface_ids, rows_created, rows_reactivated)
      values ('ASSIGN', v_caller_id, v_user_id, v_org_id, p_role_id,
         v_previous_roles, v_resulting_roles, v_interface_ids, v_created_total, v_reactivated_total)
      returning access_change_audit_id into v_audit_id;
      v_audit_ids := v_audit_ids || v_audit_id;
    end loop;
  end loop;

  select count(*) into v_total_candidates from druthion_test.application_interface ai
  where ai.interface_id = any(v_interface_ids) and ai.status = true;
  v_total_candidates := v_total_candidates * array_length(p_user_ids, 1) * array_length(p_organization_ids, 1);

  return jsonb_build_object('ok', true, 'action', 'ASSIGN', 'audit_reference', v_audit_ids,
    'role_id', p_role_id, 'affected_table', 'user_role',
    'users_processed', array_length(p_user_ids, 1),
    'organizations_processed', array_length(p_organization_ids, 1),
    'rows_created', v_created_total, 'rows_reactivated', v_reactivated_total,
    'rows_skipped_existing', greatest(v_total_candidates - v_created_total - v_reactivated_total, 0),
    'completed_at', now());
end; $$;

-- ── fn_create_role_and_assign, verbatim from 20260906150000 ─────────────────
-- ⚠️ Note it inserts into `role` WITHOUT organization_id, so every role it makes
--    is GLOBAL. Test 8 depends on that being true.
create or replace function druthion_test.fn_create_role_and_assign(
  p_role_code text, p_role_name text, p_role_description text,
  p_grants jsonb, p_user_ids bigint[], p_organization_ids bigint[])
returns jsonb language plpgsql security definer set search_path = druthion_test, pg_temp as $$
declare
  v_caller_id bigint; v_new_role_id bigint; v_grants_added int := 0;
  v_assign_result jsonb; v_normalized_code text;
begin
  if p_role_code is null or length(btrim(p_role_code)) = 0 then raise exception 'A role code is required.'; end if;
  if p_role_name is null or length(btrim(p_role_name)) = 0 then raise exception 'A role name is required.'; end if;
  if p_grants is null or jsonb_typeof(p_grants) <> 'array' or jsonb_array_length(p_grants) = 0 then
    raise exception 'At least one interface grant is required to create a role.'; end if;

  select user_id into v_caller_id from druthion_test.app_user where auth_user_id = auth.uid() and status = true;
  if v_caller_id is null then raise exception 'No active app user found for the current session.'; end if;

  if not (
    druthion_test.fn_has_any_interface_privilege(array['ROLES'], 'CREATE')
    and druthion_test.fn_has_any_interface_privilege(array['ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS'], 'CREATE')
    and druthion_test.fn_is_confirmed_administrator()
  ) then raise exception 'You do not have permission to create a role and its Application Grants.'; end if;

  v_normalized_code := upper(btrim(p_role_code));
  if exists (select 1 from druthion_test.role where role_code = v_normalized_code) then
    raise exception 'A role with code % already exists.', v_normalized_code; end if;

  insert into druthion_test.role (role_code, role_name, role_description, status)
  values (v_normalized_code, btrim(p_role_name), p_role_description, true)
  returning role_id into v_new_role_id;

  insert into druthion_test.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  select v_new_role_id, (elem->>'interface_id')::bigint, (elem->>'privilege_id')::bigint, 'ALLOW', true
  from jsonb_array_elements(p_grants) as elem;
  get diagnostics v_grants_added = row_count;
  if v_grants_added = 0 then raise exception 'Failed to create any Application Grants for the new role.'; end if;

  if p_user_ids is not null and array_length(p_user_ids, 1) is not null
     and p_organization_ids is not null and array_length(p_organization_ids, 1) is not null then
    v_assign_result := druthion_test.fn_assign_access(p_user_ids, p_organization_ids, v_new_role_id);
  else
    v_assign_result := jsonb_build_object('users_processed', 0, 'organizations_processed', 0, 'rows_created', 0, 'rows_skipped_existing', 0);
  end if;

  return jsonb_build_object('role_id', v_new_role_id, 'grants_added', v_grants_added) || v_assign_result;
end; $$;

-- ── The two under test: the 20260906150000 VULNERABLE originals ─────────────
-- ⚠️ BYTE-IDENTICAL to the bodies in the rollback file, which are themselves
--    verbatim 20260906150000. The harness asserts that rolling back restores
--    these exactly, by md5 of pg_get_functiondef -- so a re-typed or reflowed
--    copy here would fail that check for a reason that has nothing to do with
--    the rollback being correct. The first run failed exactly that way.
-- The migration replaces these. The harness measures the defect before it runs.
create or replace function druthion_test.fn_sync_role_holders(p_role_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = druthion_test, pg_temp
as $$
declare
  v_caller_id bigint;
  v_interface_ids bigint[];
  v_added int := 0;
  v_removed int := 0;
  v_row_count int;
  v_users_affected int;
  v_orgs_affected int;
  v_holder record;
begin
  select user_id into v_caller_id from druthion_test.app_user where auth_user_id = auth.uid() and status = true;
  if v_caller_id is null then
    raise exception 'No active app user found for the current session.';
  end if;

  if not exists (
    select 1
    from druthion_test.user_role ur
    join druthion_test.fn_effective_interface_privileges(v_caller_id, ur.organization_id) fp on true
    join druthion_test.application_interface ai on ai.interface_id = fp.interface_id
    join druthion_test.privilege pr on pr.privilege_id = fp.privilege_id
    where ur.user_id = v_caller_id and ur.status = true
      and ai.interface_code in ('ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS')
      and pr.privilege_code = 'UPDATE'
  ) then
    raise exception 'You do not have permission to synchronize this role''s holders.';
  end if;

  select count(distinct user_id), count(distinct organization_id) into v_users_affected, v_orgs_affected
  from druthion_test.user_role where role_id = p_role_id;

  select array_agg(distinct interface_id) into v_interface_ids
  from druthion_test.role_interface_privilege
  where role_id = p_role_id and status = true and effect = 'ALLOW';

  for v_holder in
    select distinct user_id, organization_id from druthion_test.user_role where role_id = p_role_id
  loop
    insert into druthion_test.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
    select v_holder.user_id, p_role_id, v_holder.organization_id, ai.application_id, ai.module_id, ai.interface_id, true
    from druthion_test.application_interface ai
    where ai.interface_id = any(coalesce(v_interface_ids, array[]::bigint[]))
      and ai.status = true
      and not exists (
        select 1 from druthion_test.user_role ur2
        where ur2.user_id = v_holder.user_id and ur2.organization_id = v_holder.organization_id
          and ur2.role_id = p_role_id and ur2.interface_id = ai.interface_id
      );
    get diagnostics v_row_count = row_count;
    v_added := v_added + v_row_count;
  end loop;

  delete from druthion_test.user_role
  where role_id = p_role_id
    and interface_id <> all(coalesce(v_interface_ids, array[]::bigint[]));
  get diagnostics v_row_count = row_count;
  v_removed := v_row_count;

  return jsonb_build_object(
    'role_id', p_role_id,
    'rows_added', v_added,
    'rows_removed', v_removed,
    'users_affected', coalesce(v_users_affected, 0),
    'organizations_affected', coalesce(v_orgs_affected, 0)
  );
end;
$$;

revoke all on function druthion_test.fn_sync_role_holders(bigint) from public;
grant execute on function druthion_test.fn_sync_role_holders(bigint) to authenticated;

create or replace function druthion_test.fn_save_role_grants(
  p_role_id bigint,
  p_insert jsonb,
  p_delete_ids bigint[]
)
returns jsonb
language plpgsql
security definer
set search_path = druthion_test, pg_temp
as $$
declare
  v_caller_id bigint;
  v_added int := 0;
  v_removed int := 0;
  v_sync jsonb;
begin
  select user_id into v_caller_id from druthion_test.app_user where auth_user_id = auth.uid() and status = true;
  if v_caller_id is null then
    raise exception 'No active app user found for the current session.';
  end if;

  if not (
    druthion_test.fn_has_any_interface_privilege(array['ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS'], 'UPDATE')
    and druthion_test.fn_is_confirmed_administrator()
  ) then
    raise exception 'You do not have permission to change this role''s Application Grants.';
  end if;

  if p_delete_ids is not null and array_length(p_delete_ids, 1) is not null then
    delete from druthion_test.role_interface_privilege
    where role_interface_privilege_id = any(p_delete_ids) and role_id = p_role_id;
    get diagnostics v_removed = row_count;
  end if;

  if p_insert is not null and jsonb_typeof(p_insert) = 'array' and jsonb_array_length(p_insert) > 0 then
    insert into druthion_test.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
    select p_role_id, (elem->>'interface_id')::bigint, (elem->>'privilege_id')::bigint, 'ALLOW', true
    from jsonb_array_elements(p_insert) as elem;
    get diagnostics v_added = row_count;
  end if;

  -- Same transaction: the holder-sync below sees the grant changes just made above.
  v_sync := druthion_test.fn_sync_role_holders(p_role_id);

  return v_sync || jsonb_build_object('grants_added', v_added, 'grants_removed', v_removed);
end;
$$;

revoke all on function druthion_test.fn_save_role_grants(bigint, jsonb, bigint[]) from public;
grant execute on function druthion_test.fn_save_role_grants(bigint, jsonb, bigint[]) to authenticated;

-- ============================================================================
-- THE TWO TENANTS
-- ============================================================================
--   org 1 "Alpha"          org 2 "Beta"
--   Alice  (100) ADMIN     Betty (300) ADMIN          <- administrators
--   Carl   (400)           Bob   (200), Dana (500)    <- ordinary users
--
--   role 1  ADMIN            global   (organization_id null)
--   role 20 BETA_PAYROLL     OWNED BY ORG 2           <- the one Alice must not touch
--   role 30 GLOBAL_REPORTS   global                   <- held in BOTH orgs
-- ============================================================================
insert into druthion_test.organization (organization_id, organization_name) values (1,'Alpha'),(2,'Beta');
insert into druthion_test.application (application_id, application_code) values (1,'ROOT');
insert into druthion_test.application_module (module_id, application_id) values (1,1);
insert into druthion_test.privilege (privilege_id, privilege_code) values
  (1,'READ'),(2,'UPDATE'),(3,'CREATE'),(4,'DELETE');
insert into druthion_test.application_interface (interface_id, application_id, module_id, interface_code, interface_name) values
  (10,1,1,'ROLE_INTERFACES','Role Interfaces'),
  (11,1,1,'CUSTOMERS','Customers'),
  (12,1,1,'PAYROLL','Payroll'),
  (13,1,1,'USER_ROLES','User Roles'),
  (14,1,1,'REPORTS','Reports'),
  (15,1,1,'ROLES','Roles');

insert into druthion_test.role (role_id, role_code, role_name, organization_id) values
  (1,'ADMIN','Administrator', null),
  (20,'BETA_PAYROLL','Beta Payroll Editor', 2),
  (30,'GLOBAL_REPORTS','Global Reports Reader', null);

insert into druthion_test.app_user (user_id, auth_user_id, organization_id) values
  (100,'aaaaaaaa-0000-4000-8000-00000000000a',1),   -- Alice, Alpha admin
  (200,'bbbbbbbb-0000-4000-8000-00000000000b',2),   -- Bob,   Beta user
  (300,'cccccccc-0000-4000-8000-00000000000c',2),   -- Betty, Beta admin
  (400,'dddddddd-0000-4000-8000-00000000000d',1),   -- Carl,  Alpha user
  (500,'eeeeeeee-0000-4000-8000-00000000000e',2);   -- Dana,  Beta user

-- ADMIN grants: ROLE_INTERFACES UPDATE, USER_ROLES READ/UPDATE, ROLES CREATE,
-- ROLE_INTERFACES CREATE (fn_create_role_and_assign needs the CREATE pair).
insert into druthion_test.role_interface_privilege (role_id, interface_id, privilege_id) values
  (1,10,2), (1,10,3), (1,13,1), (1,13,2), (1,15,3);

-- Alice administers Alpha only. Betty administers Beta only.
insert into druthion_test.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id) values
  (100,1,1,1,1,10), (100,1,1,1,1,13), (100,1,1,1,1,15),
  (300,1,2,1,1,10), (300,1,2,1,1,13), (300,1,2,1,1,15);

-- Beta's own role grants PAYROLL READ; Bob holds it in Beta.
insert into druthion_test.role_interface_privilege (role_id, interface_id, privilege_id) values (20,12,1);
insert into druthion_test.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id)
  values (200,20,2,1,1,12);

-- The global role grants REPORTS READ and is held in BOTH organizations, so the
-- documented cross-organization sweep has something real to reach.
insert into druthion_test.role_interface_privilege (role_id, interface_id, privilege_id) values (30,14,1);
insert into druthion_test.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id) values
  (400,30,1,1,1,14),   -- Carl in Alpha
  (500,30,2,1,1,14);   -- Dana in Beta

-- ⚠️ EVERY SEQUENCE ADVANCED PAST THE EXPLICIT IDS ABOVE. The rows above name
--    their own primary keys so the tests can refer to "role 20" and "Alice
--    (100)" readably, but that leaves each bigserial's sequence at 1 — and
--    `fn_create_role_and_assign` inserts a role WITHOUT an id, so nextval
--    returns 1, collides with ADMIN, and the function fails with a primary-key
--    violation that looks exactly like an authorization failure. Test 8 failed
--    this way on the first run.
select setval('druthion_test.organization_organization_id_seq',
              (select max(organization_id) from druthion_test.organization));
select setval('druthion_test.app_user_user_id_seq',
              (select max(user_id) from druthion_test.app_user));
select setval('druthion_test.role_role_id_seq',
              (select max(role_id) from druthion_test.role));
select setval('druthion_test.privilege_privilege_id_seq',
              (select max(privilege_id) from druthion_test.privilege));
select setval('druthion_test.application_application_id_seq',
              (select max(application_id) from druthion_test.application));
select setval('druthion_test.application_module_module_id_seq',
              (select max(module_id) from druthion_test.application_module));
select setval('druthion_test.application_interface_interface_id_seq',
              (select max(interface_id) from druthion_test.application_interface));

grant select, insert, update, delete on all tables in schema druthion_test to authenticated;
grant usage, select on all sequences in schema druthion_test to authenticated;
grant all on all tables in schema druthion_test to service_role;
grant all on all sequences in schema druthion_test to service_role;
grant all on all routines in schema druthion_test to service_role;
