-- EMPLOYEE (global role 92) gains the self-service "My ..." interfaces and the Dashboard shell: 18 rows.
-- Every interface is WFO_MY_* except WFO_DASHBOARD, whose widgets are each gated by their OWN interface+privilege (wfo-home-widgets.tsx), so for EMPLOYEE it can only show My timesheet and My tasks.
-- Privileges are CREATE/READ/UPDATE only (no DELETE, FULL_ACCESS or APPROVE). Not applied to any login: assigning EMPLOYEE to people is a separate decision.
begin;
do $pre$ begin
  if not exists (select 1 from admin.role where role_code = 'EMPLOYEE' and organization_id is null and status) then raise exception 'PRECONDITION: global EMPLOYEE role not found. Nothing was changed.'; end if;
  if exists (select 1 from admin.role_interface_privilege rip join admin.role r using (role_id) join admin.application_interface i using (interface_id)
              where r.role_code = 'EMPLOYEE' and r.organization_id is null
                and i.interface_code in ('WFO_DASHBOARD','WFO_MY_PROFILE','WFO_MY_PERSONAL','WFO_MY_CONTACT','WFO_MY_SKILL','WFO_MY_CERTIFICATION','WFO_MY_RESUME','WFO_MY_TASK')) then
    raise exception 'PRECONDITION: EMPLOYEE already has rows on these interfaces (already applied?). Nothing was changed.'; end if;
end $pre$;

create temp table _emp_rows (interface_code text, privilege_code text) on commit drop;
insert into _emp_rows values
  ('WFO_DASHBOARD','READ'),
  ('WFO_MY_PROFILE','READ'),('WFO_MY_PROFILE','UPDATE'),
  ('WFO_MY_PERSONAL','READ'),('WFO_MY_PERSONAL','UPDATE'),
  ('WFO_MY_CONTACT','READ'),('WFO_MY_CONTACT','UPDATE'),
  ('WFO_MY_SKILL','CREATE'),('WFO_MY_SKILL','READ'),('WFO_MY_SKILL','UPDATE'),
  ('WFO_MY_CERTIFICATION','CREATE'),('WFO_MY_CERTIFICATION','READ'),('WFO_MY_CERTIFICATION','UPDATE'),
  ('WFO_MY_RESUME','CREATE'),('WFO_MY_RESUME','READ'),('WFO_MY_RESUME','UPDATE'),
  ('WFO_MY_TASK','CREATE'),('WFO_MY_TASK','READ');

insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, i.interface_id, p.privilege_id, 'ALLOW', true
  from _emp_rows e
  join admin.role r on r.role_code = 'EMPLOYEE' and r.organization_id is null
  join admin.application a on a.application_code = 'WFO'
  join admin.application_interface i on i.application_id = a.application_id and i.interface_code = e.interface_code
  join admin.privilege p on p.privilege_code = e.privilege_code;

do $post$ begin
  if (select count(*) from admin.role_interface_privilege rip join admin.role r using (role_id) join admin.application_interface i using (interface_id)
       where r.role_code = 'EMPLOYEE' and r.organization_id is null and rip.status and i.interface_code in (select interface_code from _emp_rows)) <> 18 then
    raise exception 'POSTCHECK: expected exactly 18 new EMPLOYEE rows. Rolling back.'; end if;
  if exists (select 1 from admin.role_interface_privilege rip join admin.role r using (role_id) join admin.privilege p using (privilege_id)
              where r.role_code = 'EMPLOYEE' and r.organization_id is null and p.privilege_code in ('APPROVE','DELETE','FULL_ACCESS')) then
    raise exception 'POSTCHECK: EMPLOYEE must not hold APPROVE, DELETE or FULL_ACCESS. Rolling back.'; end if;
end $post$;
notify pgrst, 'reload schema';
commit;
