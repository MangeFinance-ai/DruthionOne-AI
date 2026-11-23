-- Fixes a live authorization defect in wfo.fn_can_provision_employee(boolean): a properly authorized WFO organization administrator was
-- refused "not authorized to create an employee with an application login" because the login branch required
-- admin.fn_can_manage_user_organization(v_org, 'CREATE'), which is gated on the ADMINISTRATION HUB's own APP_USERS / ACCESS_CONTROL
-- interfaces -- a role scoped to the WFO application (the whole point of a company or org-assignable-global WFO role) never holds either.
--
-- NOT APPLIED to any database except the rehearsed, explicitly-approved run against DruthionOne on 2026-09-27, diagnosed live via
-- simulated-session calls to wfo.fn_assignable_roles() / wfo.fn_can_provision_employee() against real data.
-- ROLLBACK: supabase/rollbacks/20260930302000_wfo_can_provision_employee_login_scope_fix_rollback.sql
--
-- ============================================================================================
-- WHY THIS EXISTS
-- ============================================================================================
--   wfo.fn_can_provision_employee(p_with_login), when p_with_login is true, already checks the correct, WFO-scoped gate
--   (WFO_HR_EMP_LOGIN CREATE) -- then ADDITIONALLY required admin.fn_can_manage_user_organization(v_org, 'CREATE'), which is:
--     admin.fn_can_access_organization(p_organization_id)
--     and admin.fn_has_interface_privilege_in_org(p_organization_id, array['APP_USERS','ACCESS_CONTROL'], upper(p_privilege_code))
--   APP_USERS and ACCESS_CONTROL are Administration Hub (ROOT) interfaces (20260906150000 / 20260913190000). fn_can_manage_user_organization
--   is correct and untouched here -- it is exactly right for the Administration Hub's OWN membership-management screens (confirmed live: also
--   referenced by 20260930200000, 240000, 250000). Borrowing it for the WFO employee-login path required a Root Administrator's own hub
--   privilege from an Organization Administrator whose role is, by design (CLAUDE.md, this prompt's own requirement A.5), scoped to WFO and
--   never touches the Administration Hub at all -- so no WFO-only role could ever satisfy it, no matter how it was configured.
--
-- ============================================================================================
-- WHAT THIS FILE DOES -- and does not do
-- ============================================================================================
--   Replaces `and admin.fn_can_manage_user_organization(v_org, 'CREATE')` with `and admin.fn_can_access_organization(v_org)` in the login
--   branch only: WFO_HR_EMP_LOGIN CREATE (unchanged, already correct) remains the privilege gate; fn_can_access_organization (confirmed
--   domain-neutral: platform administrator, OR an active member of the organization, OR READ on its parent -- no Administration Hub
--   interface anywhere in it) replaces the wrongly-scoped membership check with "the caller must still actually belong to this
--   organization," which a WFO_HR_EMP_LOGIN holder always does. admin.fn_can_manage_user_organization itself is not modified, and every
--   Administration Hub caller of it is unaffected.
--
-- ============================================================================================

begin;

-- ============================================================================================
-- PART 0: PREFLIGHT
-- ============================================================================================
do $$
declare v_md5 text;
begin
  if to_regprocedure('wfo.fn_can_provision_employee(boolean)') is null then
    raise exception '20260930302000: wfo.fn_can_provision_employee(boolean) does not exist.';
  end if;
  if to_regprocedure('admin.fn_can_access_organization(bigint)') is null then
    raise exception '20260930302000 requires admin.fn_can_access_organization(bigint).';
  end if;

  -- Exact live predecessor body, captured before this file was written. Refuses to run if anything has changed it since.
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_can_provision_employee(boolean)');
  if v_md5 <> 'c50e06ed7a0b99eca9f56771e19cb8d4' and v_md5 <> '0ce1ec527eb5745b7f0cd3fef3b2bba4' then
    raise exception '20260930302000: wfo.fn_can_provision_employee has changed since the captured predecessor body (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
end $$;

-- ============================================================================================
-- PART A: THE FIX -- one clause changed, everything else byte-identical to the captured predecessor body
-- ============================================================================================
CREATE OR REPLACE FUNCTION wfo.fn_can_provision_employee(p_with_login boolean DEFAULT false)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
begin
  if v_org is null or auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    return false;
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMPLOYEE']::text[], 'CREATE') then
    return false;
  end if;
  if coalesce(p_with_login, false) then
    return admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_LOGIN']::text[], 'CREATE')
       and admin.fn_can_access_organization(v_org);
  end if;
  return true;
end;
$function$;

-- ============================================================================================
-- PART B: POST-CONDITIONS
-- ============================================================================================
do $$
declare v_md5 text;
begin
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_can_provision_employee(boolean)');
  if v_md5 <> '0ce1ec527eb5745b7f0cd3fef3b2bba4' then
    raise exception '20260930302000 postcondition failed: wfo.fn_can_provision_employee body does not match the expected fixed body (md5 %).', v_md5;
  end if;
  if exists (select 1 from pg_proc p where p.oid = to_regprocedure('wfo.fn_can_provision_employee(boolean)') and p.prosrc like '%fn_can_manage_user_organization%') then
    raise exception '20260930302000 postcondition failed: wfo.fn_can_provision_employee still references fn_can_manage_user_organization.';
  end if;
  if not exists (select 1 from pg_proc p where p.oid = to_regprocedure('wfo.fn_can_provision_employee(boolean)') and p.prosrc like '%fn_can_access_organization%') then
    raise exception '20260930302000 postcondition failed: wfo.fn_can_provision_employee does not call fn_can_access_organization.';
  end if;
  if not has_function_privilege('authenticated', 'wfo.fn_can_provision_employee(boolean)', 'EXECUTE') then
    raise exception '20260930302000 postcondition failed: authenticated lost EXECUTE on wfo.fn_can_provision_employee.';
  end if;
end $$;

commit;
