-- Fixes wfo.fn_assignable_roles() to explicitly exclude every Administration Hub / platform role code the Workforce Employee role picker
-- must never offer, regardless of any future org_assignable flag on them.
--
-- NOT APPLIED to any database except the rehearsed, explicitly-approved run against DruthionOne on 2026-09-27.
-- ROLLBACK: supabase/rollbacks/20260930304000_wfo_assignable_roles_hub_role_exclusion_rollback.sql
--
-- ============================================================================================
-- WHY THIS EXISTS
-- ============================================================================================
--   wfo.fn_assignable_roles() already excludes role_code = 'ADMIN', but not the other three Administration Hub / platform role codes
--   (confirmed live: all four exist as real roles): PLATFORM_ADMINISTRATOR, ORG_ADMIN, DTS_CORE_ADMIN. None of the three is currently marked
--   org_assignable, so none currently leaks through the existing org_assignable + organization_role opt-in gates (both unchanged and correct
--   -- see the header of 20260930302000 and 20260930303000 for why organization_role's per-organization enablement is a deliberate, documented
--   invariant, not a bug, and is not touched here) -- but the picker itself does not filter by role_code at all, so the day any one of the
--   three is EVER marked org_assignable, it would appear in the Workforce Employee role picker exactly like the fixed 'ADMIN' exclusion was
--   protecting against. This closes that gap explicitly, defensively, regardless of any future flag.
--
--   ⚠️ NOT DONE HERE: restricting this function to the WFO application alone. wfo.fn_assignable_roles() is also called by
--      EmployeeAccessPanel's "Access" screen for an EXISTING employee, across every application the organization holds (confirmed live:
--      src/features/wfo/components/EmployeeAccessPanel.tsx calls the same getAssignableRoles()), and the already-passing PROV-07 series in
--      onboarding_provisioning_test.sql specifically exercises MFIN role dominance through this same function. A hard WFO-only filter here
--      would silently regress that already-tested, real, relied-upon multi-application behaviour. The four excluded role codes are Hub-only
--      regardless of which application section they might otherwise appear under, so excluding them by name carries no such risk.
--
-- ============================================================================================
-- WHAT THIS FILE DOES
-- ============================================================================================
--   `r.role_code <> 'ADMIN'` becomes `r.role_code not in ('ADMIN', 'PLATFORM_ADMINISTRATOR', 'ORG_ADMIN', 'DTS_CORE_ADMIN')`. Nothing else in
--   the function changes: the org_assignable / organization_role gates for global roles, the organization-ownership gate for company roles,
--   admin.fn_role_within_caller_authority (strict dominance), and the access_preview computation are all byte-identical to the live
--   predecessor body.
--
-- ============================================================================================

begin;

-- ============================================================================================
-- PART 0: PREFLIGHT
-- ============================================================================================
do $$
declare v_md5 text;
begin
  if to_regprocedure('wfo.fn_assignable_roles()') is null then
    raise exception '20260930304000: wfo.fn_assignable_roles() does not exist.';
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_assignable_roles()');
  if v_md5 <> 'b131ebf31062f55a97bea31a4dce4b5c' and v_md5 <> '61ce12c260fc7abe8cf73a098fae4d1c' then
    raise exception '20260930304000: wfo.fn_assignable_roles has changed since the captured predecessor body (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
end $$;

-- ============================================================================================
-- PART A: THE FIX -- one clause changed, everything else byte-identical to the captured predecessor body
-- ============================================================================================
CREATE OR REPLACE FUNCTION wfo.fn_assignable_roles()
 RETURNS TABLE(application_id bigint, application_code text, application_name text, role_id bigint, role_code text, role_name text, role_scope text, access_preview jsonb)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
begin
  if auth.uid() is null or v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  if not (wfo.fn_can_provision_employee(true) or admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_LOGIN']::text[], 'UPDATE')) then
    raise exception 'You are not authorized to assign application roles in this organization.' using errcode = '42501';
  end if;
  return query
  select a.application_id, a.application_code::text, a.application_name::text, r.role_id, r.role_code::text, r.role_name::text,
         case when r.organization_id is null then 'global' else 'company' end,
         coalesce((
           select jsonb_agg(jsonb_build_object(
             'interface_id', x.interface_id,
             'interface_code', x.interface_code,
             'interface_name', x.interface_name,
             'privileges', to_jsonb(x.privileges)
           ) order by x.interface_name, x.interface_id)
           from (
             select ai2.interface_id, ai2.interface_code::text, ai2.interface_name::text,
                    array_agg(distinct coalesce(cp.privilege_code, p.privilege_code)::text
                              order by coalesce(cp.privilege_code, p.privilege_code)::text) as privileges
             from admin.role_interface_privilege rip2
             join admin.application_interface ai2 on ai2.interface_id = rip2.interface_id and ai2.application_id = a.application_id and ai2.status = true
             join admin.privilege p on p.privilege_id = rip2.privilege_id
             left join admin.privilege cp on p.privilege_code = 'FULL_ACCESS' and cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
             where rip2.role_id = r.role_id and rip2.status = true and rip2.effect = 'ALLOW'
               and not exists (
                 select 1
                 from admin.role_interface_privilege deny
                 join admin.privilege dp on dp.privilege_id = deny.privilege_id
                 where deny.role_id = r.role_id and deny.interface_id = rip2.interface_id
                   and deny.status = true and deny.effect = 'DENY'
                   and (dp.privilege_code = 'FULL_ACCESS' or dp.privilege_code = coalesce(cp.privilege_code, p.privilege_code))
               )
             group by ai2.interface_id, ai2.interface_code, ai2.interface_name
           ) x
         ), '[]'::jsonb)
  from admin.application a
  join admin.role_application ra on ra.application_id = a.application_id and ra.status = true
  join admin.role r on r.role_id = ra.role_id and r.status = true
  join admin.organization_role oro on oro.organization_id = v_org and oro.role_id = r.role_id and oro.status = true
  where a.status = true
    and admin.fn_effective_organization_application(v_org, a.application_id)
    and r.role_code not in ('ADMIN', 'PLATFORM_ADMINISTRATOR', 'ORG_ADMIN', 'DTS_CORE_ADMIN')
    and (r.organization_id = v_org or (r.organization_id is null and r.org_assignable))
    and admin.fn_role_within_caller_authority(r.role_id, v_org)
  order by a.application_name, (r.organization_id is null) desc, r.role_name;
end;
$function$;

-- ============================================================================================
-- PART B: POST-CONDITIONS
-- ============================================================================================
do $$
declare v_md5 text; v_src text;
begin
  select p.prosrc into v_src from pg_proc p where p.oid = to_regprocedure('wfo.fn_assignable_roles()');
  select md5(replace(v_src, E'\r', '')) into v_md5;
  if v_md5 <> '61ce12c260fc7abe8cf73a098fae4d1c' then
    raise exception '20260930304000 postcondition failed: wfo.fn_assignable_roles body does not match the expected fixed body (md5 %).', v_md5;
  end if;
  if v_src not like '%PLATFORM_ADMINISTRATOR%' or v_src not like '%ORG_ADMIN%' or v_src not like '%DTS_CORE_ADMIN%' or v_src not like '%''ADMIN''%' then
    raise exception '20260930304000 postcondition failed: wfo.fn_assignable_roles does not exclude all four Administration Hub role codes.';
  end if;
  if v_src not like '%fn_role_within_caller_authority%' then
    raise exception '20260930304000 postcondition failed: wfo.fn_assignable_roles no longer enforces strict privilege dominance.';
  end if;
  -- 'access_preview' itself is the RETURNS TABLE column name (the function signature, not prosrc/the body) -- the body text is checked
  -- via the interface/privilege aggregation it actually performs.
  if v_src not like '%interface_id%' or v_src not like '%privileges%' then
    raise exception '20260930304000 postcondition failed: wfo.fn_assignable_roles no longer returns the authoritative access preview.';
  end if;
  if not has_function_privilege('authenticated', 'wfo.fn_assignable_roles()', 'EXECUTE') then
    raise exception '20260930304000 postcondition failed: authenticated lost EXECUTE on wfo.fn_assignable_roles.';
  end if;
end $$;

commit;
