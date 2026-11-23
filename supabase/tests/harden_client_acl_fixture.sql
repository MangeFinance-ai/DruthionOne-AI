-- Fixture for 20260913190000_harden_druthion_client_acl.sql
--
-- ============================================================================
-- ⚠️ THIS FIXTURE REPRODUCES THE *BAD* STATE, ON PURPOSE.
-- ============================================================================
-- A fixture that built a clean schema would let the migration pass by having
-- nothing to do. The point of this one is the out-of-repo default ACL that
-- 20260908180000's header records:
--
--   "The druthion_test schema was originally exposed with USAGE and default
--    privileges granted only to anon/authenticated (set up outside these tracked
--    migrations, before this repo's migration history starts)."
--
-- So the default privileges are installed FIRST, and every table and function
-- below is then created UNDER them — inheriting anon SELECT, authenticated
-- TRUNCATE and anon EXECUTE exactly the way live did. The migrations' own
-- `revoke ... from public` lines are reproduced verbatim too, so the test
-- measures the real residue: a revoke of PUBLIC that leaves `anon=X` standing.
--
-- ⚠️ Dropped and rebuilt on every run. The counterfactuals at the end of the
--    verify harness deliberately leave the ACL in states no real database is in,
--    and a fixture that topped up an existing schema would measure the next run
--    against a baseline the previous run invented.

drop schema if exists druthion_test cascade;
drop schema if exists auth cascade;

do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated; end if;
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon; end if;
  -- BYPASSRLS as Supabase grants it, so the service_role assertions mean something.
  if not exists (select 1 from pg_roles where rolname = 'service_role') then create role service_role bypassrls; end if;
end $$;

create schema druthion_test;
create schema auth;
create or replace function auth.uid() returns uuid language sql stable as $$
  select nullif(current_setting('test.auth_uid', true), '')::uuid;
$$;

grant usage on schema druthion_test to anon, authenticated, service_role;

-- ── ⚠️ THE ORIGINAL OUT-OF-REPO DEFAULT ACL, INSTALLED BEFORE ANYTHING EXISTS ──
-- This is the thing under test. Everything created after this line inherits it.
alter default privileges for role postgres in schema druthion_test
  grant all on tables to anon, authenticated;
alter default privileges for role postgres in schema druthion_test
  grant all on sequences to anon, authenticated;
alter default privileges for role postgres in schema druthion_test
  grant execute on routines to anon, authenticated;

-- ── 20260908180000's service_role defaults, verbatim ─────────────────────────
alter default privileges for role postgres in schema druthion_test grant all on tables to service_role;
alter default privileges for role postgres in schema druthion_test grant all on sequences to service_role;
alter default privileges for role postgres in schema druthion_test grant all on routines to service_role;

-- ── Tables ───────────────────────────────────────────────────────────────────
create table druthion_test.organization (organization_id bigserial primary key, organization_name text);
create table druthion_test.app_user (
  user_id bigserial primary key, auth_user_id uuid, organization_id bigint, status boolean default true);
create table druthion_test.role (
  role_id bigserial primary key, role_code text, status boolean default true, organization_id bigint);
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
create table druthion_test.legal_entity (
  id uuid primary key default gen_random_uuid(), organization_id bigint, entity_name text, status text default 'ACTIVE');
-- No RLS declared in the repo for this one. That is the point of it being here.
create table druthion_test.organization_application (
  organization_application_id uuid primary key default gen_random_uuid(),
  organization_id bigint, application_id bigint, status boolean default true, is_default boolean default false);
-- Two of the Stage 2A eight, enough to prove the order-independent DELETE block.
create table druthion_test.ar_invoice (id uuid primary key default gen_random_uuid(), organization_id bigint);
create table druthion_test.payment (id uuid primary key default gen_random_uuid(), organization_id bigint);

-- ── Functions, with the migrations' own revoke lines reproduced verbatim ─────
create or replace function druthion_test.fn_platform_initialized()
returns boolean language sql stable security definer set search_path = druthion_test, pg_temp as $$
  select exists (select 1 from druthion_test.user_role ur
    join druthion_test.role r on r.role_id = ur.role_id
    where r.role_code = 'ADMIN' and ur.status = true);
$$;
grant execute on function druthion_test.fn_platform_initialized() to anon, authenticated;

create or replace function druthion_test.fn_caller_organization_id()
returns bigint language sql stable security definer set search_path = druthion_test, pg_temp as $$
  select organization_id from druthion_test.app_user where auth_user_id = auth.uid() and status = true limit 1;
$$;
revoke all on function druthion_test.fn_caller_organization_id() from public;
grant execute on function druthion_test.fn_caller_organization_id() to authenticated;

create or replace function druthion_test.fn_is_active_app_user()
returns boolean language sql stable security definer set search_path = druthion_test, pg_temp as $$
  select exists (select 1 from druthion_test.app_user where auth_user_id = auth.uid() and status = true);
$$;
revoke all on function druthion_test.fn_is_active_app_user() from public;
grant execute on function druthion_test.fn_is_active_app_user() to authenticated;

create or replace function druthion_test.fn_effective_interface_privileges(p_user_id bigint, p_organization_id bigint)
returns table (interface_id bigint, privilege_id bigint)
language sql stable security definer set search_path = druthion_test, pg_temp as $$
  select distinct ur.interface_id, rip.privilege_id
  from druthion_test.user_role ur
  join druthion_test.role_interface_privilege rip
    on rip.role_id = ur.role_id and rip.interface_id = ur.interface_id
   and rip.status = true and rip.effect = 'ALLOW'
  where ur.user_id = p_user_id and ur.organization_id = p_organization_id and ur.status = true;
$$;
revoke all on function druthion_test.fn_effective_interface_privileges(bigint, bigint) from public;
grant execute on function druthion_test.fn_effective_interface_privileges(bigint, bigint) to authenticated;

create or replace function druthion_test.fn_has_interface_privilege_in_org(
  p_organization_id bigint, p_interface_codes text[], p_privilege_code text default 'READ')
returns boolean language sql stable security definer set search_path = druthion_test, pg_temp as $$
  select exists (
    select 1 from druthion_test.app_user au
    join druthion_test.fn_effective_interface_privileges(au.user_id, p_organization_id) fp on true
    join druthion_test.application_interface ai on ai.interface_id = fp.interface_id
    join druthion_test.privilege pr on pr.privilege_id = fp.privilege_id
    where au.auth_user_id = auth.uid() and au.status = true
      and ai.interface_code = any(p_interface_codes) and pr.privilege_code = p_privilege_code);
$$;
revoke all on function druthion_test.fn_has_interface_privilege_in_org(bigint, text[], text) from public;
grant execute on function druthion_test.fn_has_interface_privilege_in_org(bigint, text[], text) to authenticated;

create or replace function druthion_test.fn_impersonation_scope(
  p_admin_user_id bigint, p_target_user_id bigint, p_organization_id bigint)
returns jsonb language sql stable security definer set search_path = druthion_test, pg_temp as $$
  select coalesce(jsonb_agg(jsonb_build_object('interface_id', a.interface_id, 'privilege_id', a.privilege_id)), '[]'::jsonb)
  from druthion_test.fn_effective_interface_privileges(p_admin_user_id, p_organization_id) a
  join druthion_test.fn_effective_interface_privileges(p_target_user_id, p_organization_id) t
    on t.interface_id = a.interface_id and t.privilege_id = a.privilege_id;
$$;
revoke all on function druthion_test.fn_impersonation_scope(bigint, bigint, bigint) from public;
grant execute on function druthion_test.fn_impersonation_scope(bigint, bigint, bigint) to authenticated;

create or replace function druthion_test.fn_role_assignable_in(p_role_id bigint, p_organization_id bigint)
returns boolean language sql stable security definer set search_path = druthion_test, pg_temp as $$
  select exists (select 1 from druthion_test.role r where r.role_id = p_role_id and r.status = true
    and (r.organization_id is null or r.organization_id = p_organization_id));
$$;
revoke all on function druthion_test.fn_role_assignable_in(bigint, bigint) from public;
grant execute on function druthion_test.fn_role_assignable_in(bigint, bigint) to authenticated;

create or replace function druthion_test.fn_save_organization_application(
  p_organization_application_id uuid, p_organization_id bigint, p_application_id bigint,
  p_status boolean, p_is_default boolean, p_provisioned_at timestamptz, p_launch_settings jsonb)
returns setof druthion_test.organization_application
language plpgsql security invoker set search_path = druthion_test, pg_temp as $$
declare v_id uuid;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  insert into druthion_test.organization_application (organization_id, application_id, status, is_default)
  values (p_organization_id, p_application_id, coalesce(p_status,true), coalesce(p_is_default,false))
  returning organization_application_id into v_id;
  return query select * from druthion_test.organization_application where organization_application_id = v_id;
end; $$;
revoke all on function druthion_test.fn_save_organization_application(uuid, bigint, bigint, boolean, boolean, timestamptz, jsonb) from public, anon;
grant execute on function druthion_test.fn_save_organization_application(uuid, bigint, bigint, boolean, boolean, timestamptz, jsonb) to authenticated;

-- The trigger-only function, and its trigger.
create table druthion_test.provision_log (id bigserial primary key, note text);
create or replace function druthion_test.fn_auto_provision_admin_for_interface()
returns trigger language plpgsql security definer set search_path = druthion_test, pg_temp as $$
begin insert into druthion_test.provision_log (note) values ('provisioned ' || new.interface_code); return new; end $$;
create trigger trg_auto_provision_admin_for_interface
  after insert on druthion_test.application_interface
  for each row execute function druthion_test.fn_auto_provision_admin_for_interface();

-- ── Policies, so the "policy helper keeps EXECUTE" assertion has real subjects ─
alter table druthion_test.legal_entity enable row level security;
create policy mfin_legal_entity_select on druthion_test.legal_entity for select to authenticated
using (druthion_test.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_LEGALENTITY'], 'READ'));

alter table druthion_test.organization enable row level security;
create policy organization_select on druthion_test.organization for select to authenticated
using (druthion_test.fn_is_active_app_user());

alter table druthion_test.app_user enable row level security;
create policy app_user_select on druthion_test.app_user for select to authenticated
using (druthion_test.fn_is_active_app_user()
       and organization_id is not distinct from druthion_test.fn_caller_organization_id());

-- ⚠️ An INSERT policy is needed for the column-default test to measure what it
--    claims to. Without one, RLS refuses the insert with SQLSTATE 42501 — the
--    SAME error a missing EXECUTE raises — and the test would report the column
--    default as broken no matter what the migration did. The first run of the
--    suite did exactly that.
create policy app_user_insert on druthion_test.app_user for insert to authenticated
with check (druthion_test.fn_is_active_app_user()
            and organization_id is not distinct from druthion_test.fn_caller_organization_id());

-- ⚠️ The column default from 20260910100000 — a second, non-policy reason
--    fn_caller_organization_id must keep authenticated EXECUTE. A column default
--    is evaluated with the INSERTING role's privileges.
alter table druthion_test.app_user alter column organization_id set default druthion_test.fn_caller_organization_id();

-- ── Data ─────────────────────────────────────────────────────────────────────
insert into druthion_test.organization (organization_id, organization_name) values (1,'Org One'),(2,'Org Two');
insert into druthion_test.application (application_id, application_code) values (1,'ROOT');
insert into druthion_test.application_module (module_id, application_id) values (1,1);
insert into druthion_test.privilege (privilege_id, privilege_code) values (1,'READ'),(2,'UPDATE');
insert into druthion_test.role (role_id, role_code, organization_id) values (1,'ADMIN',null);
insert into druthion_test.application_interface (interface_id, application_id, module_id, interface_code)
  values (10,1,1,'MFIN_ADM_LEGALENTITY');
insert into druthion_test.app_user (user_id, auth_user_id, organization_id) values
  (100,'aaaaaaaa-0000-4000-8000-00000000000a',1),
  (200,'bbbbbbbb-0000-4000-8000-00000000000b',2);
insert into druthion_test.role_interface_privilege (role_id, interface_id, privilege_id) values (1,10,1);
insert into druthion_test.user_role (user_id, role_id, organization_id, interface_id) values (100,1,1,10);
insert into druthion_test.legal_entity (organization_id, entity_name) values (1,'Alpha Ltd'),(2,'Beta Ltd');

-- service_role, as 20260908180000 grants it.
grant all on all tables in schema druthion_test to service_role;
grant all on all sequences in schema druthion_test to service_role;
grant all on all routines in schema druthion_test to service_role;
