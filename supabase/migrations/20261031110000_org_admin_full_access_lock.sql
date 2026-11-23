-- REVIEW -- NOT APPLIED. Payroll build, file 26: THE LOCK. Organization admin full access cannot be reduced through the database as the app sees it.
-- Apply ONLY after file 24 is applied and its VERIFY is clean. Records itself in supabase_migrations.schema_migrations as 20261031110000 (name org_admin_full_access_lock).
-- Safe to run twice.
--
-- THE RULE IT ENFORCES (owner, 31 Oct 2026): "Nobody can reduce it: not a supervisor, not the root, not any screen of the app."
--   Refusal: SQLSTATE 42501, message "Organization administrator access is permanent and cannot be reduced", with a DETAIL line saying which
--   rule was hit. The app's own Access Control screens show that message through their normal error state; no screen was redesigned.
--
-- HOW (the right tool for this: DEFERRED CONSTRAINT TRIGGERS, not BEFORE triggers)
--   The guards check the END STATE at COMMIT, not each statement. That is what makes the allowed cases work with no flags and no bypass:
--   deleting an organization (the cascade removes the organization row in the same transaction, so nothing is left to protect), removing or
--   demoting a person (their ORG_ADMIN rows and their default-administrator rows leave together), interface deactivation or deletion (an interface
--   that is no longer active is no longer covered), and file 24's own sync (it only adds). A change that is undone before commit (delete a grant
--   row and put it back) is allowed because nothing was reduced. The price: a refusal surfaces at commit, i.e. at the end of the request, as the
--   same 42501 error; PostgREST returns it like any other. Nobody can switch a deferred guard off from the app (SET CONSTRAINTS ... IMMEDIATE only
--   makes it fire earlier). Disabling a trigger needs table ownership, which the app never has.
--
-- WHAT IS REFUSED (the protected roles and their rows are exactly those of file 24; DTS_CORE_ADMIN is not protected)
--   1. admin.role_interface_privilege: update, disable, flip to DENY or delete of a row a protected role must hold (FULL_ACCESS and every privilege
--      it does not expand to, on an ACTIVE covered interface of its own application). Explicit CREATE/READ/UPDATE/DELETE rows are not refused:
--      FULL_ACCESS already covers them, so removing one reduces nothing.
--   2. admin.role: deactivating, deleting, re-coding or re-homing a protected role.
--   3. admin.role_application: disabling or deleting a protected role's row for its own application.
--   4. admin.organization_role: disabling or deleting a protected role's row for an organization that exists and has the application.
--   5. admin.user_role: disabling or deleting an active org admin's default-administrator-role row (on a covered interface of an application the
--      organization has) while the person remains an active ORG_ADMIN of that organization; and thinning a still-active ORG_ADMIN's own rows.
--      To remove a person: remove their ORG_ADMIN assignment first (or both in one request); the second removal is then allowed.
--   6. admin.application: clearing or changing a default_admin_role_code that is set (it would silently un-protect the role). Setting it for the
--      first time is allowed. (This guard is an addition to the owner's list; it closes the one door the list left open.)
--
-- WHAT STAYS ALLOWED (each proven in rbac_26_TEST.sql)
--   File 24's sync; fn_delete_organization_cascade (file 20b); removing or demoting a person; deactivating or deleting an interface; changes to roles
--   that are not protected (EMPLOYEE, PAYROLL_ADMIN, custom roles, DTS_CORE_ADMIN); anything on an inactive person, membership or account.
--
-- THE ONLY WAY TO CHANGE THE RULE AFTERWARDS is a new reviewed database migration (drop or replace these triggers; the rollback of this file lists them).
--   Nobody in the app, and no role below table owner, can change it. Documented in docs/AUTH-AND-RBAC.md.
--
-- NOT VERIFIED (no live read in this session): the live triggers on these tables that may also fire; RLS; whether the live app calls any function that
--   deletes protected rows as part of a legitimate flow that I did not find (the deferred check would refuse it at commit with the message above). The
--   preflight below refuses to install if the rule does not hold TODAY, so the first request after apply cannot fail because of an old gap.

begin;

do $preflight$
declare v_n bigint;
begin
  if to_regprocedure('admin.fn_org_admin_apply(bigint,bigint,bigint,bigint)') is null or to_regprocedure('admin.fn_org_admin_target_grants(bigint,bigint,bigint)') is null then
    raise exception 'ORG_ADMIN_LOCK_DRIFT: file 24 is not applied. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261031100000') then
    raise exception 'ORG_ADMIN_LOCK_DRIFT: ledger row 20261031100000 (file 24) is missing. Nothing was changed.';
  end if;
  select count(*) into v_n from admin.fn_org_admin_target_grants() t
   where not exists (select 1 from admin.role_interface_privilege x where x.role_id = t.role_id and x.interface_id = t.interface_id and x.privilege_id = t.privilege_id and x.effect = 'ALLOW' and x.status);
  if v_n > 0 then raise exception 'ORG_ADMIN_LOCK_DRIFT: % protected grant row(s) are missing today; run file 24 (or admin.fn_org_admin_apply()) and its VERIFY first. Nothing was changed.', v_n; end if;
  select count(*) into v_n from admin.fn_org_admin_active_admins() a
   join admin.fn_org_admin_protected_roles() pr on not pr.is_org_admin_role
   where exists (select 1 from admin.organization_application oa where oa.organization_id = a.organization_id and oa.application_id = pr.application_id and oa.status)
     and not exists (select 1 from admin.user_role ur where ur.auth_user_id = a.auth_user_id and ur.organization_id = a.organization_id and ur.role_id = pr.role_id and ur.status);
  if v_n > 0 then raise exception 'ORG_ADMIN_LOCK_DRIFT: % org admin(s) lack a default administrator role today; run file 24 VERIFY first. Nothing was changed.', v_n; end if;
end $preflight$;

-- ---------------------------------------------------------------------------------------------------------------------------------
-- THE REFUSAL (one place for the message)
-- ---------------------------------------------------------------------------------------------------------------------------------
create or replace function admin.fn_org_admin_lock_fail(p_detail text) returns void
language plpgsql security definer set search_path = admin, pg_temp as $$
begin
  raise exception 'Organization administrator access is permanent and cannot be reduced'
    using errcode = '42501', detail = p_detail,
          hint = 'The only way to change this rule is a new reviewed database migration. To remove a person, remove their Organization Admin assignment first.';
end $$;

-- ---------------------------------------------------------------------------------------------------------------------------------
-- THE CHECKS (each looks at the END STATE of one key; all internal)
-- ---------------------------------------------------------------------------------------------------------------------------------
create or replace function admin.fn_org_admin_lock_check_grant(p_role bigint, p_interface bigint, p_privilege bigint) returns void
language plpgsql stable security definer set search_path = admin, pg_temp as $$
begin
  if exists (select 1 from admin.fn_org_admin_target_grants(p_role, p_interface, p_privilege))
     and not exists (select 1 from admin.role_interface_privilege x where x.role_id = p_role and x.interface_id = p_interface and x.privilege_id = p_privilege and x.effect = 'ALLOW' and x.status) then
    perform admin.fn_org_admin_lock_fail(format('grant row (role %s, interface %s, privilege %s) of a protected role must stay an active ALLOW', p_role, p_interface, p_privilege));
  end if;
end $$;

create or replace function admin.fn_org_admin_lock_check_role(p_role bigint, p_code text, p_application bigint, p_organization bigint) returns void
language plpgsql stable security definer set search_path = admin, pg_temp as $$
begin
  if p_organization is null and admin.fn_org_admin_is_protected_code(p_code, p_application)
     and not exists (select 1 from admin.role r where r.role_id = p_role and r.status and r.organization_id is null and r.role_code = p_code and r.application_id = p_application) then
    perform admin.fn_org_admin_lock_fail(format('protected role %s must stay active, global and in its own application', p_code));
  end if;
end $$;

create or replace function admin.fn_org_admin_lock_check_application(p_application bigint, p_old_code text) returns void
language plpgsql stable security definer set search_path = admin, pg_temp as $$
begin
  if p_old_code is not null and p_old_code <> all (admin.fn_org_admin_excluded_role_codes())
     and exists (select 1 from admin.application a where a.application_id = p_application and a.default_admin_role_code is distinct from p_old_code) then
    perform admin.fn_org_admin_lock_fail(format('application %s default administrator role %s cannot be cleared or changed', p_application, p_old_code));
  end if;
end $$;

create or replace function admin.fn_org_admin_lock_check_role_application(p_role bigint, p_application bigint) returns void
language plpgsql stable security definer set search_path = admin, pg_temp as $$
begin
  if exists (select 1 from admin.role r where r.role_id = p_role and r.organization_id is null and r.application_id = p_application
             and admin.fn_org_admin_is_protected_code(r.role_code, r.application_id))
     and not exists (select 1 from admin.role_application x where x.role_id = p_role and x.application_id = p_application and x.status) then
    perform admin.fn_org_admin_lock_fail(format('protected role %s must stay authorized for its own application %s', p_role, p_application));
  end if;
end $$;

create or replace function admin.fn_org_admin_lock_check_org_role(p_org bigint, p_role bigint) returns void
language plpgsql stable security definer set search_path = admin, pg_temp as $$
declare v_role record;
begin
  select r.role_code, r.application_id into v_role from admin.role r where r.role_id = p_role and r.organization_id is null;
  if v_role.role_code is null or not admin.fn_org_admin_is_protected_code(v_role.role_code, v_role.application_id) then return; end if;
  if not exists (select 1 from admin.organization o where o.organization_id = p_org) then return; end if;     -- the organization is gone: nothing to protect
  if v_role.role_code <> 'ORG_ADMIN'
     and not exists (select 1 from admin.organization_application oa where oa.organization_id = p_org and oa.application_id = v_role.application_id and oa.status) then return; end if;
  if not exists (select 1 from admin.organization_role x where x.organization_id = p_org and x.role_id = p_role and x.status) then
    perform admin.fn_org_admin_lock_fail(format('protected role %s must stay enabled in organization %s', v_role.role_code, p_org));
  end if;
end $$;

create or replace function admin.fn_org_admin_lock_check_user_role(p_user uuid, p_org bigint, p_role bigint, p_interface bigint) returns void
language plpgsql stable security definer set search_path = admin, pg_temp as $$
declare v_role record;
begin
  select r.role_code, r.application_id into v_role from admin.role r where r.role_id = p_role and r.organization_id is null;
  if v_role.role_code is null or not admin.fn_org_admin_is_protected_code(v_role.role_code, v_role.application_id) then return; end if;
  if not exists (select 1 from admin.organization o where o.organization_id = p_org) then return; end if;
  -- the interface must still be a covered one for this role, in an application the organization still has
  if not exists (select 1 from admin.fn_org_admin_covered_interfaces(p_role) ci where ci.interface_id = p_interface) then return; end if;
  if not exists (select 1 from admin.organization_application oa where oa.organization_id = p_org and oa.application_id = v_role.application_id and oa.status) then return; end if;
  if v_role.role_code = 'ORG_ADMIN' then
    -- thinning: only refused while the person still holds other active ORG_ADMIN rows (full demotion removes them all and is allowed)
    if not (exists (select 1 from admin.user_role o2 where o2.auth_user_id = p_user and o2.organization_id = p_org and o2.role_id = p_role and o2.status and o2.interface_id <> p_interface)
            and exists (select 1 from admin.fn_org_admin_active_admins(p_org) a where a.auth_user_id = p_user)) then return; end if;
  else
    -- a default administrator role: only an ACTIVE org admin of this organization is protected
    if not exists (select 1 from admin.fn_org_admin_active_admins(p_org) a where a.auth_user_id = p_user) then return; end if;
  end if;
  if not exists (select 1 from admin.user_role x where x.auth_user_id = p_user and x.organization_id = p_org and x.role_id = p_role and x.interface_id = p_interface and x.status) then
    perform admin.fn_org_admin_lock_fail(format('person %s must keep %s on interface %s in organization %s while they remain an active Organization Admin', p_user, v_role.role_code, p_interface, p_org));
  end if;
end $$;

-- ---------------------------------------------------------------------------------------------------------------------------------
-- TRIGGER FUNCTIONS AND THE DEFERRED CONSTRAINT TRIGGERS (row level, AFTER UPDATE OR DELETE, checked at COMMIT)
-- ---------------------------------------------------------------------------------------------------------------------------------
create or replace function admin.fn_org_admin_lock_trg_grant() returns trigger language plpgsql security definer set search_path = admin, pg_temp as $$
begin perform admin.fn_org_admin_lock_check_grant(old.role_id, old.interface_id, old.privilege_id); return null; end $$;
create or replace function admin.fn_org_admin_lock_trg_role() returns trigger language plpgsql security definer set search_path = admin, pg_temp as $$
begin perform admin.fn_org_admin_lock_check_role(old.role_id, old.role_code, old.application_id, old.organization_id); return null; end $$;
create or replace function admin.fn_org_admin_lock_trg_application() returns trigger language plpgsql security definer set search_path = admin, pg_temp as $$
begin perform admin.fn_org_admin_lock_check_application(old.application_id, old.default_admin_role_code); return null; end $$;
create or replace function admin.fn_org_admin_lock_trg_role_application() returns trigger language plpgsql security definer set search_path = admin, pg_temp as $$
begin if old.status then perform admin.fn_org_admin_lock_check_role_application(old.role_id, old.application_id); end if; return null; end $$;
create or replace function admin.fn_org_admin_lock_trg_org_role() returns trigger language plpgsql security definer set search_path = admin, pg_temp as $$
begin if old.status then perform admin.fn_org_admin_lock_check_org_role(old.organization_id, old.role_id); end if; return null; end $$;
create or replace function admin.fn_org_admin_lock_trg_user_role() returns trigger language plpgsql security definer set search_path = admin, pg_temp as $$
begin if old.status then perform admin.fn_org_admin_lock_check_user_role(old.auth_user_id, old.organization_id, old.role_id, old.interface_id); end if; return null; end $$;

drop trigger if exists trg_org_admin_lock_grant on admin.role_interface_privilege;
create constraint trigger trg_org_admin_lock_grant after update or delete on admin.role_interface_privilege
  deferrable initially deferred for each row execute function admin.fn_org_admin_lock_trg_grant();
drop trigger if exists trg_org_admin_lock_role on admin.role;
create constraint trigger trg_org_admin_lock_role after update or delete on admin.role
  deferrable initially deferred for each row execute function admin.fn_org_admin_lock_trg_role();
drop trigger if exists trg_org_admin_lock_application on admin.application;
create constraint trigger trg_org_admin_lock_application after update or delete on admin.application
  deferrable initially deferred for each row execute function admin.fn_org_admin_lock_trg_application();
drop trigger if exists trg_org_admin_lock_role_application on admin.role_application;
create constraint trigger trg_org_admin_lock_role_application after update or delete on admin.role_application
  deferrable initially deferred for each row execute function admin.fn_org_admin_lock_trg_role_application();
drop trigger if exists trg_org_admin_lock_org_role on admin.organization_role;
create constraint trigger trg_org_admin_lock_org_role after update or delete on admin.organization_role
  deferrable initially deferred for each row execute function admin.fn_org_admin_lock_trg_org_role();
drop trigger if exists trg_org_admin_lock_user_role on admin.user_role;
create constraint trigger trg_org_admin_lock_user_role after update or delete on admin.user_role
  deferrable initially deferred for each row execute function admin.fn_org_admin_lock_trg_user_role();

-- internal only
do $grants$
declare r record;
begin
  for r in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'admin' and p.proname like 'fn\_org\_admin\_lock\_%' loop
    execute format('revoke all on function %s from public, anon, authenticated', r.sig);
    if exists (select 1 from pg_roles where rolname = 'service_role') then execute format('revoke all on function %s from service_role', r.sig); end if;
  end loop;
end $grants$;

do $postcheck$
begin
  if (select count(*) from pg_trigger where tgname like 'trg\_org\_admin\_lock\_%' and not tgisinternal and tgdeferrable and tginitdeferred) <> 6 then
    raise exception 'ORG_ADMIN_LOCK_POSTCHECK: expected 6 deferred constraint triggers. Rolling back.';
  end if;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'admin' and p.proname like 'fn\_org\_admin\_lock\_%'
             and (has_function_privilege('authenticated', p.oid, 'execute') or has_function_privilege('anon', p.oid, 'execute'))) then
    raise exception 'ORG_ADMIN_LOCK_POSTCHECK: a lock function is client-callable. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261031110000', 'org_admin_full_access_lock') on conflict (version) do nothing;

commit;
