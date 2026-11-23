-- LOCAL DATABASE ONLY. Stand-in for the RBAC corner of the live schema, used by files 24 and 26 and their tests (rbac_24_TEST.sql, rbac_26_TEST.sql).
-- Faithful where it matters: the FULL_ACCESS expansion function is the repo text of migration 20260930280000 with ONE change: production's FULL_ACCESS branch also
-- expands to APPROVE (owner's read of the live function, 31 Oct 2026; the repo migration predates it). The grant
-- validator is the live one (as in local_stubs.sql), the global-role auto-enablement is the live migration 20261009140000 run as written.
-- Everything else (fn_assign_access, the grant core, onboarding, removal, org delete) is a SHORT stand-in that does what the live function is documented
-- to do. A pass proves the new SQL behaves as written against this stand-in, NOT that live matches. Never run against the live project.
create schema if not exists auth; create schema if not exists admin; create schema if not exists app_audit; create schema if not exists supabase_migrations;
do $r$ begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated nologin; end if;
end $r$;
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
create table supabase_migrations.schema_migrations (version text primary key, name text);

create table admin.application (application_id bigint primary key, application_code text, default_admin_role_code text, status boolean default true);
create table admin.application_module (module_id bigint primary key, application_id bigint, module_code text, status boolean default true);
create table admin.application_interface (interface_id bigserial primary key, application_id bigint, module_id bigint, interface_code text unique, status boolean default true);
create table admin.privilege (privilege_id bigserial primary key, privilege_code text unique, status boolean default true);
create table admin.role (role_id bigserial primary key, role_code text, organization_id bigint, application_id bigint, status boolean default true, org_assignable boolean default false);
create unique index role_code_uq on admin.role (upper(role_code));
create table admin.role_application (role_id bigint, application_id bigint, status boolean default true);
create table admin.role_interface_privilege (role_interface_privilege_id bigserial primary key, role_id bigint not null, interface_id bigint not null, privilege_id bigint not null,
  effect text not null default 'ALLOW', status boolean not null default true, unique (role_id, interface_id, privilege_id));
create table admin.organization (organization_id bigint primary key, organization_name text, status boolean default true, parent_organization_id bigint);
create table admin.organization_application (organization_id bigint, application_id bigint, status boolean default true, unique (organization_id, application_id));
create table admin.organization_role (organization_role_id uuid primary key default gen_random_uuid(), organization_id bigint, role_id bigint, status boolean default true);
create table admin.app_user (user_id bigserial primary key, auth_user_id uuid unique, status boolean default true);
create table admin.user_organization (auth_user_id uuid, organization_id bigint, status boolean default true, unique (auth_user_id, organization_id));
create table admin.user_role (user_role_id bigserial primary key, user_id bigint not null, auth_user_id uuid not null, role_id bigint not null, organization_id bigint not null, application_id bigint,
  module_id bigint, interface_id bigint not null, status boolean not null default true, assigned_by_auth_user_id uuid, unique (auth_user_id, role_id, organization_id, interface_id));
-- live: user_id is dual-written from auth_user_id by a trigger; the stand-in does the same
create function admin.fn_fill_user_id() returns trigger language plpgsql as $f$
begin if new.user_id is null then select user_id into new.user_id from admin.app_user where auth_user_id = new.auth_user_id; end if; return new; end $f$;
create trigger trg_fill_user_id before insert on admin.user_role for each row execute function admin.fn_fill_user_id();
create table app_audit.global_role_enablement_log (organization_role_id uuid primary key);   -- the live migration 20261009140000 recreates it; dropped there

-- helpers the live functions call
create function admin.fn_auth_user_is_active(p uuid) returns boolean language sql stable as $$ select coalesce((select status from admin.app_user where auth_user_id = p), false) $$;
create function admin.fn_session_must_change_password() returns boolean language sql stable as $$ select false $$;
create function admin.fn_user_holds_admin_role(p uuid) returns boolean language sql stable as $$ select false $$;
create function admin.fn_is_organization_effectively_active(p bigint) returns boolean language sql stable as $$ select coalesce((select status from admin.organization where organization_id = p), false) $$;
create function admin.fn_effective_organization_application(p_org bigint, p_app bigint) returns boolean language sql stable as $$
  select exists (select 1 from admin.organization_application where organization_id = p_org and application_id = p_app and status) and exists (select 1 from admin.application where application_id = p_app and status) $$;
-- stand-in for fn_is_valid_user_role_assignment: active membership, role enabled for the org, the interface valid for the role
create function admin.fn_is_valid_user_role_assignment(p_user uuid, p_role bigint, p_org bigint, p_app bigint, p_module bigint, p_if bigint) returns boolean language sql stable as $$
  select exists (select 1 from admin.user_organization uo where uo.auth_user_id = p_user and uo.organization_id = p_org and uo.status)
     and (exists (select 1 from admin.role r where r.role_id = p_role and r.role_code = 'ORG_ADMIN')
          or exists (select 1 from admin.organization_role orr where orr.organization_id = p_org and orr.role_id = p_role and orr.status)) $$;
create or replace function admin.fn_effective_interface_privileges(p_auth_user_id uuid, p_organization_id bigint)
returns table(interface_id bigint, privilege_id bigint)
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
  with provisioned as materialized (
    select a.application_id
    from admin.application a
    where admin.fn_effective_organization_application(p_organization_id, a.application_id)
  ),
  admin_holder as materialized (
    select admin.fn_user_holds_admin_role(p_auth_user_id) as is_admin
  ),
  granted as (
    select distinct ur.interface_id, rip.privilege_id
    from admin.user_role ur
    join admin.role_interface_privilege rip
      on rip.role_id = ur.role_id
     and rip.interface_id = ur.interface_id
     and rip.status = true
     and rip.effect = 'ALLOW'
    join admin.application_interface ai
      on ai.interface_id = ur.interface_id
    join provisioned pv
      on pv.application_id = ai.application_id
    where ur.auth_user_id = p_auth_user_id
      and ur.organization_id = p_organization_id
      and ur.status = true
  ),
  effective as (
    select g.interface_id, g.privilege_id
    from granted g
    join admin.privilege p on p.privilege_id = g.privilege_id
    where p.privilege_code <> 'FULL_ACCESS'
    union
    select g.interface_id, cp.privilege_id
    from granted g
    join admin.privilege p on p.privilege_id = g.privilege_id
    join admin.privilege cp on cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE', 'APPROVE')
    where p.privilege_code = 'FULL_ACCESS'
    union
    -- Phase 1 Item F: a platform ADMIN's blanket CRUD grant used to require only that the
    -- ORGANIZATION was active -- not that the APPLICATION was actually provisioned to it. That let an
    -- admin resolve full privileges on, e.g., MFIN interfaces inside an organization MFIN was never
    -- provisioned to, purely because MFIN exists globally and is active somewhere. The join to
    -- "provisioned" (which also runs the ancestor-ceiling check) is what closes that.
    select ai.interface_id, cp.privilege_id
    from admin.application_interface ai
    join provisioned pv
      on pv.application_id = ai.application_id
    cross join admin.privilege cp
    cross join admin_holder h
    where cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
      and ai.status = true
      and h.is_admin
  )
  select distinct e.interface_id, e.privilege_id
  from effective e
  where admin.fn_is_organization_effectively_active(p_organization_id)
    -- 280000: a session that must still change its temporary password holds NO privilege at all. Only the CALLER's own effective
    -- privileges are emptied (p_auth_user_id = auth.uid()): the same function is used to evaluate ANOTHER user (for example the
    -- target of a credential reset), and that evaluation must not depend on the caller's state.
    and not (p_auth_user_id is not distinct from auth.uid() and admin.fn_session_must_change_password());
$function$;

-- the live global-role auto-enablement migration, run as written (it drops nothing; drop the placeholder log table first)
drop table app_audit.global_role_enablement_log;

-- THE LIVE GRANT VALIDATOR (migration 20260930353000, admin.fn_is_valid_role_interface body verbatim, and the live trigger
-- trg_validate_role_interface_privilege, which checks only ACTIVE ALLOW rows, per C16-5's notes). Created LAST so the stub's own seed rows above
-- are not judged. It is what refused the ORG_ADMIN payroll grant on production: a role may hold only screens of its OWN application.
create function admin.fn_is_valid_role_interface(p_role_id bigint, p_interface_id bigint) returns boolean language sql stable security definer set search_path to 'admin', 'pg_temp' as $f$
  select p_role_id is not null and p_interface_id is not null and exists (
    select 1 from admin.role r
    join admin.application_interface ai on ai.interface_id = p_interface_id and ai.status = true
    join admin.application_module am on am.module_id = ai.module_id and am.application_id = ai.application_id and am.status = true
    join admin.application a on a.application_id = ai.application_id and a.status = true
    where r.role_id = p_role_id and r.status = true and ai.application_id = r.application_id
      and (r.organization_id is null or (r.organization_id is not null
            and exists (select 1 from admin.role_application ra where ra.role_id = r.role_id and ra.application_id = ai.application_id and ra.status = true)))) $f$;
create function admin.fn_validate_role_interface_privilege() returns trigger language plpgsql as $f$
begin
  if new.status is true and new.effect = 'ALLOW' and not admin.fn_is_valid_role_interface(new.role_id, new.interface_id) then
    raise exception 'Interface % cannot be granted to role %.', new.interface_id, new.role_id using errcode = '23514';
  end if;
  return new;
end $f$;
create trigger trg_validate_role_interface_privilege before insert or update on admin.role_interface_privilege
  for each row execute function admin.fn_validate_role_interface_privilege();

