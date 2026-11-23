-- STUB ONLY — never apply to a real project; it is not a migration.
-- Minimal stand-ins for the Druthion platform (auth/admin/mfin/wfo) so the REAL
-- 20261113224424_ats_core_schema.sql and 73_ats_commands_PROPOSED.sql run unmodified
-- on an empty scratch database (or PGlite). Run as the bootstrap superuser `postgres`.
--
-- Helper semantics (toy approximations of the live ones):
--   auth.uid()                                  request.jwt.claim.sub as uuid (empty/unset -> null), like Supabase.
--   admin.fn_caller_organization_id()           the caller's (auth.uid()) row in admin.test_membership.
--                                               Each toy user has exactly one membership = one active org.
--   admin.fn_session_must_change_password()     test_membership.must_change_password of the caller.
--   admin.fn_has_interface_privilege_in_org(org, codes, priv)
--                                               true iff the caller is a member of org AND has a
--                                               test_interface_grant row (org, any of codes, priv).
-- Not modelled: platform super-admin bypass, role_application/organization_role layers, real JWT.

do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then create role service_role nologin bypassrls; end if;
end $$;

create schema if not exists auth;
create schema if not exists admin;
create schema if not exists mfin;
create schema if not exists wfo;
grant usage on schema auth, admin, mfin, wfo to anon, authenticated, service_role;

create or replace function auth.uid() returns uuid language sql stable as $$
  select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid
$$;
grant execute on function auth.uid() to anon, authenticated, service_role;

create table admin.organization (
  organization_id bigint primary key,
  organization_name text not null
);

create table admin.test_membership (
  auth_user_id uuid primary key,          -- one active org per toy user
  organization_id bigint not null references admin.organization(organization_id),
  must_change_password boolean not null default false
);

create table admin.test_interface_grant (
  auth_user_id uuid not null,
  organization_id bigint not null references admin.organization(organization_id),
  interface_code text not null,
  privilege_code text not null,
  primary key (auth_user_id, organization_id, interface_code, privilege_code)
);

create or replace function admin.fn_caller_organization_id() returns bigint
language sql stable security definer set search_path = '' as $$
  select m.organization_id from admin.test_membership m where m.auth_user_id = auth.uid()
$$;

create or replace function admin.fn_session_must_change_password() returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce((select m.must_change_password from admin.test_membership m where m.auth_user_id = auth.uid()), false)
$$;

create or replace function admin.fn_has_interface_privilege_in_org(p_organization_id bigint, p_interface_codes text[], p_privilege_code text)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from admin.test_membership m
      join admin.test_interface_grant g on g.auth_user_id = m.auth_user_id and g.organization_id = m.organization_id
     where m.auth_user_id = auth.uid() and m.organization_id = p_organization_id
       and g.interface_code = any (p_interface_codes) and g.privilege_code = p_privilege_code)
$$;

revoke all on function admin.fn_caller_organization_id(), admin.fn_session_must_change_password(),
  admin.fn_has_interface_privilege_in_org(bigint, text[], text) from public;
grant execute on function admin.fn_caller_organization_id(), admin.fn_session_must_change_password(),
  admin.fn_has_interface_privilege_in_org(bigint, text[], text) to authenticated, service_role;

create table mfin.vendor (id uuid primary key, organization_id bigint not null references admin.organization(organization_id), vendor_name text);
create table mfin.customer (id uuid primary key, organization_id bigint not null references admin.organization(organization_id));
create table wfo.wfo_employee (employee_id uuid primary key);
