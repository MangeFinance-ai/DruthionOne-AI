-- Pilot role seed (owner-approved 2026-10-09, project ftvphmlllttgtpmmgzvp pilot/test only). Two things, both ADDITIVE and exactly keyed:
--  (1) make EMPLOYEE (92) and HRMANAGER (91) assignable for the WFO application. wfo.fn_assignable_roles offers a role only when ALL of these hold: role_application(role, app) is active,
--      organization_role(organization, role) is active, and the role is a global org_assignable role. role_application alone is NOT enough, so each active organization is enabled too.
--  (2) give HRMANAGER explicit READ + APPROVE on WFO_TEAM_TIMESHEET. APPROVE is granted explicitly (documented rule: FULL_ACCESS never implies APPROVE); no evaluator is changed.
-- Codes are resolved by stable role/application/interface/privilege CODES, never by display name. Every precondition must hold or nothing changes.
begin;

do $pre$ declare v_n int; begin
  select count(*) into v_n from admin.role where role_code in ('EMPLOYEE', 'HRMANAGER') and organization_id is null and status and org_assignable;
  if v_n <> 2 then raise exception 'PRECONDITION: EMPLOYEE and HRMANAGER must both be active, global and org_assignable (found %). Nothing was changed.', v_n; end if;
  if not exists (select 1 from admin.application where application_code = 'WFO' and status) then raise exception 'PRECONDITION: WFO application missing. Nothing was changed.'; end if;
  if exists (select 1 from admin.role_application ra join admin.role r on r.role_id = ra.role_id where r.role_code in ('EMPLOYEE', 'HRMANAGER')) then raise exception 'PRECONDITION: role_application rows already exist for these roles. Nothing was changed.'; end if;
  if exists (select 1 from admin.role_interface_privilege rip join admin.role r on r.role_id = rip.role_id where r.role_code = 'HRMANAGER') then raise exception 'PRECONDITION: HRMANAGER already has privilege rows. Nothing was changed.'; end if;
  if (select count(*) from admin.privilege where privilege_code in ('READ', 'APPROVE')) <> 2 then raise exception 'PRECONDITION: READ/APPROVE privileges missing. Nothing was changed.'; end if;
  if (select count(*) from admin.application_interface i join admin.application a on a.application_id = i.application_id where i.interface_code = 'WFO_TEAM_TIMESHEET' and a.application_code = 'WFO' and i.status) <> 1 then raise exception 'PRECONDITION: WFO_TEAM_TIMESHEET missing or ambiguous. Nothing was changed.'; end if;
end $pre$;

insert into admin.role_application (role_id, application_id, status)
select r.role_id, a.application_id, true from admin.role r cross join admin.application a
 where r.role_code in ('EMPLOYEE', 'HRMANAGER') and r.organization_id is null and a.application_code = 'WFO';

insert into admin.organization_role (organization_id, role_id, status)
select o.organization_id, r.role_id, true from admin.organization o cross join admin.role r
 where o.status and r.role_code in ('EMPLOYEE', 'HRMANAGER') and r.organization_id is null
   and exists (select 1 from admin.organization_application oa join admin.application a on a.application_id = oa.application_id and a.application_code = 'WFO' where oa.organization_id = o.organization_id and oa.status)
   and not exists (select 1 from admin.organization_role x where x.organization_id = o.organization_id and x.role_id = r.role_id);

insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, i.interface_id, p.privilege_id, 'ALLOW', true
  from admin.role r join admin.application a on a.application_code = 'WFO' join admin.application_interface i on i.application_id = a.application_id and i.interface_code = 'WFO_TEAM_TIMESHEET'
  join admin.privilege p on p.privilege_code in ('READ', 'APPROVE')
 where r.role_code = 'HRMANAGER' and r.organization_id is null;

do $post$ begin
  if (select count(*) from admin.role_application ra join admin.role r on r.role_id = ra.role_id where r.role_code in ('EMPLOYEE', 'HRMANAGER') and ra.status) <> 2 then raise exception 'POSTCHECK: role_application rows wrong. Rolling back.'; end if;
  if (select count(*) from admin.role_interface_privilege rip join admin.role r on r.role_id = rip.role_id where r.role_code = 'HRMANAGER' and rip.status and rip.effect = 'ALLOW') <> 2 then raise exception 'POSTCHECK: HRMANAGER must hold exactly 2 privilege rows. Rolling back.'; end if;
  if exists (select 1 from admin.role_interface_privilege rip join admin.role r on r.role_id = rip.role_id join admin.privilege p on p.privilege_id = rip.privilege_id where r.role_code = 'EMPLOYEE' and p.privilege_code = 'APPROVE') then raise exception 'POSTCHECK: EMPLOYEE must not hold APPROVE. Rolling back.'; end if;
end $post$;
notify pgrst, 'reload schema';
commit;
