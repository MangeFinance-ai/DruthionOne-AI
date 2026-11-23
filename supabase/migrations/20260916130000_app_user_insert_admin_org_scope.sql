-- Druthion One -- let a confirmed System Administrator create an App User directly in a
-- different (child) operating entity, not only their own (DTS Core / MFIN access-hierarchy
-- spec, section 6: "Root/Hub administrators may select only authorized child entities").
--
-- ============================================================================
-- THE DEFECT THIS FIXES
-- ============================================================================
-- app_user_insert (20260910100000_organization_binding.sql) requires
--   organization_id is not distinct from fn_caller_organization_id()
-- for every caller, with no exception. fn_caller_organization_id() is the caller's own
-- app_user.organization_id -- a fixed value, unrelated to Switch Entity / user_context. So even
-- a confirmed System Administrator who has switched the active entity to a different operating
-- entity cannot create an App User there directly: the insert is rejected regardless of what the
-- browser sends, and AppUserForm's own comment records that it stopped sending organization_id
-- at all for exactly this reason.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
-- Widens app_user_insert with an OR branch, evaluated only for a confirmed administrator
-- (fn_is_confirmed_administrator() -- the same definition already used for every other
-- global-configuration write in this schema): such a caller may also insert with
-- organization_id set to any currently ACTIVE organization, not only their own. Every other
-- caller keeps the original, unchanged behavior -- own organization only.
--
-- This mirrors a rule the frontend already relies on: getAuthorizedApplicationsForOrganization /
-- getAllActiveOrganizationsForAdmin (organization-context.service.ts) already treat a confirmed
-- administrator as authorized for every active organization when switching entities. This
-- migration applies that same, already-adopted rule to App User creation, rather than inventing a
-- new authorization boundary.
--
-- Deliberately NOT touched: app_user_update / app_user_delete. The spec asks for the CREATE-time
-- entity picker only ("Default Organization from the active entity context... Root/Hub
-- administrators may select only authorized child entities"); moving an EXISTING user between
-- organizations is a distinct, larger operation (it would need to carry or retire their
-- user_role assignments -- see fk_user_role_user_org's ON UPDATE CASCADE) and is out of scope
-- here.
--
-- Schema: admin. Idempotent. Transactional. Reversible:
--   supabase/rollbacks/20260916130000_app_user_insert_admin_org_scope_rollback.sql
-- Depends on 20260910100000_organization_binding.sql (fn_caller_organization_id, app_user_insert)
-- and the existing fn_is_confirmed_administrator / fn_has_any_interface_privilege.

begin;

-- ============================================================================
-- PART 1 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regclass('admin.app_user') is null then
    raise exception 'admin.app_user does not exist. Nothing was changed.';
  end if;
  if to_regclass('admin.organization') is null then
    raise exception 'admin.organization does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_caller_organization_id()') is null then
    raise exception 'fn_caller_organization_id() does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_is_confirmed_administrator()') is null then
    raise exception 'fn_is_confirmed_administrator() does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_has_any_interface_privilege(text[], text)') is null then
    raise exception 'fn_has_any_interface_privilege(text[], text) does not exist. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 2 -- Widen app_user_insert. Same privilege check as before, plus the new OR branch.
-- ============================================================================
drop policy if exists app_user_insert on admin.app_user;
create policy app_user_insert on admin.app_user for insert to authenticated
with check (
  admin.fn_has_any_interface_privilege(array['APP_USERS'], 'CREATE')
  and (
    organization_id is not distinct from admin.fn_caller_organization_id()
    or (
      admin.fn_is_confirmed_administrator()
      and exists (
        select 1 from admin.organization o
        where o.organization_id = organization_id and o.status = true
      )
    )
  )
);

-- ============================================================================
-- PART 3 -- Closing assertions.
-- ============================================================================
do $$
declare
  v_check text;
begin
  select pg_get_expr(pol.polwithcheck, pol.polrelid)
    into v_check
  from pg_policy pol
  join pg_class rel on rel.oid = pol.polrelid
  join pg_namespace ns on ns.oid = rel.relnamespace
  where ns.nspname = 'admin' and rel.relname = 'app_user' and pol.polname = 'app_user_insert';

  if v_check is null then
    raise exception 'FAIL: app_user_insert policy was not found after creation.';
  end if;
  if v_check not ilike '%fn_is_confirmed_administrator%' then
    raise exception 'FAIL: app_user_insert does not reference fn_is_confirmed_administrator -- the admin cross-entity branch is missing.';
  end if;

  raise notice 'app_user_insert now allows a confirmed administrator to create an App User in any active organization; every other caller is still restricted to their own.';
end $$;

commit;

notify pgrst, 'reload schema';
