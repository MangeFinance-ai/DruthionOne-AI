-- Rollback for 20260930302000_wfo_can_provision_employee_login_scope_fix.sql.
--
-- Restores wfo.fn_can_provision_employee(boolean) to its exact pre-fix body (md5-guarded: a function changed since 20260930302000 was
-- applied is refused, not overwritten). admin.fn_can_manage_user_organization is not touched by this file either way.
--
-- ⚠️ REINTRODUCES THE LIVE DEFECT this migration fixed: after this rollback, a WFO organization administrator whose role is correctly
--    scoped to the WFO application (holding WFO_HR_EMP_LOGIN CREATE) is refused "not authorized to create an employee with an application
--    login" again, because the login branch once more requires the Administration Hub's own APP_USERS / ACCESS_CONTROL privilege. Roll back
--    only if the fix itself is the problem.
--
-- Safe to run when 20260930302000 was never applied: the guard accepts either body.

begin;

do $$
declare v_md5 text;
begin
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_can_provision_employee(boolean)');
  if v_md5 is null then raise exception 'Rollback guard: wfo.fn_can_provision_employee(boolean) does not exist.'; end if;
  if v_md5 <> '0ce1ec527eb5745b7f0cd3fef3b2bba4' and v_md5 <> 'c50e06ed7a0b99eca9f56771e19cb8d4' then
    raise exception 'Rollback guard: wfo.fn_can_provision_employee has been changed since 20260930302000 (current md5 %). Restoring the pre-fix body would overwrite that change.', v_md5;
  end if;
end $$;

-- The exact pre-fix body, captured live via pg_get_functiondef before 20260930302000 was written.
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
       and admin.fn_can_manage_user_organization(v_org, 'CREATE');
  end if;
  return true;
end;
$function$;

do $$
declare v_md5 text;
begin
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_can_provision_employee(boolean)');
  if v_md5 <> 'c50e06ed7a0b99eca9f56771e19cb8d4' then
    raise exception 'Rollback post-condition failed: wfo.fn_can_provision_employee is not back at its pre-fix body (md5 %).', v_md5;
  end if;
end $$;

commit;
