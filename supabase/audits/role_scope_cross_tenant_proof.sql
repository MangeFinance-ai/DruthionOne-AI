-- Does fn_save_role_grants / fn_sync_role_holders scope authority to the
-- organization that OWNS p_role_id?
--
-- Two organizations. Alice is a confirmed ADMIN in org 1 with UPDATE on
-- ROLE_INTERFACES. Org 2 owns a role (role.organization_id = 2) that Bob holds.
-- Alice has no standing in org 2 whatsoever.
--
-- The function bodies are VERBATIM from 20260906150000_access_control_workspace.sql.
-- The role.organization_id column and fn_role_assignable_in are verbatim from
-- 20260910120000_role_organization_scope.sql.

create schema druthion_test;
create schema auth;
do $$ begin
  if not exists (select 1 from pg_roles where rolname='authenticated') then create role authenticated; end if;
end $$;
create or replace function auth.uid() returns uuid language sql stable as $$
  select nullif(current_setting('test.auth_uid', true), '')::uuid; $$;

create table druthion_test.organization (organization_id bigserial primary key, organization_name text);
create table druthion_test.app_user (
  user_id bigserial primary key, auth_user_id uuid, organization_id bigint, status boolean default true);
create table druthion_test.role (
  role_id bigserial primary key, role_code text, status boolean default true,
  organization_id bigint references druthion_test.organization(organization_id));
create table druthion_test.privilege (privilege_id bigserial primary key, privilege_code text);
create table druthion_test.application (application_id bigserial primary key, application_code text);
create table druthion_test.application_module (module_id bigserial primary key, application_id bigint);
create table druthion_test.application_interface (
  interface_id bigserial primary key, application_id bigint, module_id bigint,
  interface_code text, status boolean default true);
create table druthion_test.role_interface_privilege (
  role_interface_privilege_id bigserial primary key, role_id bigint, interface_id bigint,
  privilege_id bigint, effect text default 'ALLOW', status boolean default true);
create table druthion_test.user_role (
  user_role_id bigserial primary key, user_id bigint, role_id bigint, organization_id bigint,
  application_id bigint, module_id bigint, interface_id bigint, status boolean default true);

-- VERBATIM from 20260904120000.
create or replace function druthion_test.fn_effective_interface_privileges(
  p_user_id bigint, p_organization_id bigint)
returns table (interface_id bigint, privilege_id bigint)
language sql stable security definer set search_path = druthion_test, pg_temp as $$
  select distinct rip.interface_id, rip.privilege_id
  from druthion_test.user_role ur
  join druthion_test.role_interface_privilege rip on rip.role_id = ur.role_id and rip.status = true and rip.effect = 'ALLOW'
  where ur.user_id = p_user_id and ur.organization_id = p_organization_id and ur.status = true;
$$;

-- VERBATIM from 20260906150000.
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

-- VERBATIM from 20260910120000 — the scope check that fn_assign_access DOES call.
create or replace function druthion_test.fn_role_assignable_in(p_role_id bigint, p_organization_id bigint)
returns boolean language sql stable security definer set search_path = druthion_test, pg_temp as $$
  select exists (select 1 from druthion_test.role r
    where r.role_id = p_role_id and r.status = true
      and (r.organization_id is null or r.organization_id = p_organization_id));
$$;

-- VERBATIM from 20260906150000 — the two under review.
create or replace function druthion_test.fn_sync_role_holders(p_role_id bigint)
returns jsonb language plpgsql security definer set search_path = druthion_test, pg_temp as $$
declare
  v_caller_id bigint; v_interface_ids bigint[]; v_added int := 0; v_removed int := 0;
  v_row_count int; v_users_affected int; v_orgs_affected int; v_holder record;
begin
  select user_id into v_caller_id from druthion_test.app_user where auth_user_id = auth.uid() and status = true;
  if v_caller_id is null then raise exception 'No active app user found for the current session.'; end if;

  if not exists (
    select 1 from druthion_test.user_role ur
    join druthion_test.fn_effective_interface_privileges(v_caller_id, ur.organization_id) fp on true
    join druthion_test.application_interface ai on ai.interface_id = fp.interface_id
    join druthion_test.privilege pr on pr.privilege_id = fp.privilege_id
    where ur.user_id = v_caller_id and ur.status = true
      and ai.interface_code in ('ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS')
      and pr.privilege_code = 'UPDATE'
  ) then raise exception 'You do not have permission to synchronize this role''s holders.'; end if;

  select count(distinct user_id), count(distinct organization_id) into v_users_affected, v_orgs_affected
  from druthion_test.user_role where role_id = p_role_id;

  select array_agg(distinct interface_id) into v_interface_ids
  from druthion_test.role_interface_privilege
  where role_id = p_role_id and status = true and effect = 'ALLOW';

  for v_holder in select distinct user_id, organization_id from druthion_test.user_role where role_id = p_role_id
  loop
    insert into druthion_test.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
    select v_holder.user_id, p_role_id, v_holder.organization_id, ai.application_id, ai.module_id, ai.interface_id, true
    from druthion_test.application_interface ai
    where ai.interface_id = any(coalesce(v_interface_ids, array[]::bigint[])) and ai.status = true
      and not exists (select 1 from druthion_test.user_role ur2
        where ur2.user_id = v_holder.user_id and ur2.organization_id = v_holder.organization_id
          and ur2.role_id = p_role_id and ur2.interface_id = ai.interface_id);
    get diagnostics v_row_count = row_count; v_added := v_added + v_row_count;
  end loop;

  delete from druthion_test.user_role
  where role_id = p_role_id and interface_id <> all(coalesce(v_interface_ids, array[]::bigint[]));
  get diagnostics v_row_count = row_count; v_removed := v_row_count;

  return jsonb_build_object('role_id', p_role_id, 'rows_added', v_added, 'rows_removed', v_removed,
    'users_affected', coalesce(v_users_affected,0), 'organizations_affected', coalesce(v_orgs_affected,0));
end; $$;

create or replace function druthion_test.fn_save_role_grants(p_role_id bigint, p_insert jsonb, p_delete_ids bigint[])
returns jsonb language plpgsql security definer set search_path = druthion_test, pg_temp as $$
declare v_caller_id bigint; v_added int := 0; v_removed int := 0; v_sync jsonb;
begin
  select user_id into v_caller_id from druthion_test.app_user where auth_user_id = auth.uid() and status = true;
  if v_caller_id is null then raise exception 'No active app user found for the current session.'; end if;

  if not (druthion_test.fn_has_any_interface_privilege(array['ROLE_INTERFACES','ACCESS_ROLE_PERMISSIONS'],'UPDATE')
          and druthion_test.fn_is_confirmed_administrator()) then
    raise exception 'You do not have permission to change this role''s Application Grants.'; end if;

  if p_delete_ids is not null and array_length(p_delete_ids,1) is not null then
    delete from druthion_test.role_interface_privilege
    where role_interface_privilege_id = any(p_delete_ids) and role_id = p_role_id;
    get diagnostics v_removed = row_count; end if;

  if p_insert is not null and jsonb_typeof(p_insert)='array' and jsonb_array_length(p_insert)>0 then
    insert into druthion_test.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
    select p_role_id, (elem->>'interface_id')::bigint, (elem->>'privilege_id')::bigint, 'ALLOW', true
    from jsonb_array_elements(p_insert) as elem;
    get diagnostics v_added = row_count; end if;

  v_sync := druthion_test.fn_sync_role_holders(p_role_id);
  return v_sync || jsonb_build_object('grants_added', v_added, 'grants_removed', v_removed);
end; $$;

grant usage on schema druthion_test to authenticated;
grant execute on all functions in schema druthion_test to authenticated;
grant select, insert, update, delete on all tables in schema druthion_test to authenticated;

-- ── The two tenants ─────────────────────────────────────────────────────────
insert into druthion_test.organization (organization_id, organization_name) values (1,'Org One'),(2,'Org Two');
insert into druthion_test.application (application_id, application_code) values (1,'ROOT');
insert into druthion_test.application_module (module_id, application_id) values (1,1);
insert into druthion_test.application_interface (interface_id, application_id, module_id, interface_code) values
  (10,1,1,'ROLE_INTERFACES'), (11,1,1,'CUSTOMERS'), (12,1,1,'PAYROLL');
insert into druthion_test.privilege (privilege_id, privilege_code) values (1,'READ'),(2,'UPDATE');

-- ADMIN is global (organization_id null). Org 2 owns role 20.
insert into druthion_test.role (role_id, role_code, organization_id) values
  (1,'ADMIN', null), (20,'ORG2_PAYROLL_EDITOR', 2);

insert into druthion_test.app_user (user_id, auth_user_id, organization_id) values
  (100,'aaaaaaaa-0000-4000-8000-00000000000a',1),   -- Alice, org 1
  (200,'bbbbbbbb-0000-4000-8000-00000000000b',2);   -- Bob,   org 2

-- Alice: ADMIN in org 1, and UPDATE on ROLE_INTERFACES there.
insert into druthion_test.role_interface_privilege (role_id, interface_id, privilege_id) values (1,10,2);
insert into druthion_test.user_role (user_id, role_id, organization_id, interface_id) values (100,1,1,10);

-- Bob holds org 2's own role, which grants him PAYROLL in org 2.
insert into druthion_test.role_interface_privilege (role_id, interface_id, privilege_id) values (20,12,1);
insert into druthion_test.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id)
  values (200,20,2,1,1,12);

\echo ''
\echo '── Alice has NO standing in org 2 ──────────────────────────────────────'
select count(*) as alice_rows_in_org2 from druthion_test.user_role where user_id=100 and organization_id=2;
\echo ''
\echo '── The scope check fn_assign_access DOES call, evaluated for Alice ─────'
select druthion_test.fn_role_assignable_in(20, 1) as "role 20 assignable in Alice''s org 1?";
\echo ''
\echo '── Bob before ─────────────────────────────────────────────────────────'
select user_id, role_id, organization_id, interface_id from druthion_test.user_role where user_id=200;

\echo ''
\echo '══ Alice calls fn_save_role_grants on org 2''s role, as authenticated ══'
set role authenticated;
set test.auth_uid = 'aaaaaaaa-0000-4000-8000-00000000000a';
select druthion_test.fn_save_role_grants(20, '[{"interface_id":11,"privilege_id":2}]'::jsonb, null) as result;
reset role;

\echo ''
\echo '── Bob after ──────────────────────────────────────────────────────────'
select user_id, role_id, organization_id, interface_id from druthion_test.user_role where user_id=200;
\echo ''
select case when exists (select 1 from druthion_test.user_role where user_id=200 and interface_id=12)
       then 'Bob STILL has PAYROLL'
       else '>>> Bob LOST PAYROLL in org 2, stripped by an org 1 administrator <<<' end as outcome;
select case when exists (select 1 from druthion_test.user_role where user_id=200 and interface_id=11)
       then '>>> Bob was GRANTED CUSTOMERS in org 2 by an org 1 administrator <<<'
       else 'Bob has no CUSTOMERS' end as outcome;
