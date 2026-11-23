-- Rollback for 20260930304000_wfo_assignable_roles_hub_role_exclusion.sql.
--
-- Restores wfo.fn_assignable_roles() to its exact pre-fix body (md5-guarded).
--
-- ⚠️ REINTRODUCES THE LIVE GAP this migration closed: after this rollback, only role_code = 'ADMIN' is excluded from the Workforce Employee
--    role picker -- PLATFORM_ADMINISTRATOR, ORG_ADMIN and DTS_CORE_ADMIN would appear there the day any one of them is ever marked
--    org_assignable. Roll back only if the fix itself is the problem.
--
-- Safe to run when 20260930304000 was never applied: the guard accepts either body.

begin;

do $$
declare v_md5 text;
begin
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_assignable_roles()');
  if v_md5 is null then raise exception 'Rollback guard: wfo.fn_assignable_roles() does not exist.'; end if;
  if v_md5 <> '61ce12c260fc7abe8cf73a098fae4d1c' and v_md5 <> 'b131ebf31062f55a97bea31a4dce4b5c' then
    raise exception 'Rollback guard: wfo.fn_assignable_roles has been changed since 20260930304000 (current md5 %). Restoring the pre-fix body would overwrite that change.', v_md5;
  end if;
end $$;

-- The exact pre-fix body, captured live via pg_get_functiondef before 20260930304000 was written.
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
    and r.role_code <> 'ADMIN'
    and (r.organization_id = v_org or (r.organization_id is null and r.org_assignable))
    and admin.fn_role_within_caller_authority(r.role_id, v_org)
  order by a.application_name, (r.organization_id is null) desc, r.role_name;
end;
$function$;

do $$
declare v_md5 text;
begin
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_assignable_roles()');
  if v_md5 <> 'b131ebf31062f55a97bea31a4dce4b5c' then
    raise exception 'Rollback post-condition failed: wfo.fn_assignable_roles is not back at its pre-fix body (md5 %).', v_md5;
  end if;
end $$;

commit;
