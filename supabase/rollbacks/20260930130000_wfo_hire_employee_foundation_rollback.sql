-- Rollback for 20260930130000_wfo_hire_employee_foundation.sql
begin;

drop function if exists wfo.fn_link_employee_login(uuid, bigint);
drop function if exists wfo.fn_request_employee_login(uuid, bigint, bigint);
drop function if exists wfo.fn_hire_employee(jsonb);
drop function if exists wfo.fn_current_employee_id();

drop policy if exists wfo_job_pay_band_delete on wfo.wfo_job_pay_band;
drop policy if exists wfo_job_pay_band_update on wfo.wfo_job_pay_band;
drop policy if exists wfo_job_pay_band_insert on wfo.wfo_job_pay_band;
drop policy if exists wfo_job_pay_band_select on wfo.wfo_job_pay_band;
drop policy if exists wfo_employee_compensation_delete on wfo.wfo_employee_compensation;
drop policy if exists wfo_employee_compensation_update on wfo.wfo_employee_compensation;
drop policy if exists wfo_employee_compensation_insert on wfo.wfo_employee_compensation;
drop policy if exists wfo_employee_compensation_select on wfo.wfo_employee_compensation;

delete from admin.role_interface_privilege where interface_id in (
  select interface_id from admin.application_interface
  where interface_code in ('WFO_HR_EMP_PERSONAL','WFO_HR_EMP_CONTACT','WFO_HR_EMP_HISTORY','WFO_HR_EMP_COMPENSATION','WFO_HR_EMP_SKILL','WFO_HR_EMP_LOGIN')
);
delete from admin.application_interface
  where interface_code in ('WFO_HR_EMP_PERSONAL','WFO_HR_EMP_CONTACT','WFO_HR_EMP_HISTORY','WFO_HR_EMP_COMPENSATION','WFO_HR_EMP_SKILL','WFO_HR_EMP_LOGIN');

drop trigger if exists wfo_job_pay_band_stamp_audit on wfo.wfo_job_pay_band;
drop trigger if exists wfo_employee_compensation_stamp_audit on wfo.wfo_employee_compensation;
drop table if exists wfo.wfo_job_pay_band;
drop table if exists wfo.wfo_employee_compensation;

alter table wfo.wfo_employee
  drop column if exists last_working_date,
  drop column if exists hire_date,
  drop column if exists work_location,
  drop column if exists work_phone,
  drop column if exists preferred_name,
  drop column if exists middle_name;

-- Restores the linkage guard to its pre-migration form (status-only, no same-org check).
create or replace function wfo.fn_wfo_employee_validate_linkage()
returns trigger
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_active boolean;
  v_cursor uuid;
  v_depth  integer := 0;
begin
  if new.department_id is not null
     and (tg_op = 'INSERT' or new.department_id is distinct from old.department_id) then
    select d.status into v_active from wfo.wfo_department d where d.department_id = new.department_id;
    if v_active is false then
      raise exception 'Department % is inactive and cannot receive new assignments.', new.department_id
        using errcode = '23514';
    end if;
  end if;

  if new.job_id is not null
     and (tg_op = 'INSERT' or new.job_id is distinct from old.job_id) then
    select j.status into v_active from wfo.wfo_job j where j.job_id = new.job_id;
    if v_active is false then
      raise exception 'Job % is inactive and cannot receive new assignments.', new.job_id
        using errcode = '23514';
    end if;
  end if;

  if new.manager_employee_id is not null
     and (tg_op = 'INSERT' or new.manager_employee_id is distinct from old.manager_employee_id) then
    perform pg_advisory_xact_lock(hashtextextended('wfo.wfo_employee.manager:' || new.organization_id::text, 0));
    v_cursor := new.manager_employee_id;
    while v_cursor is not null loop
      if v_cursor = new.employee_id then
        raise exception 'Manager cycle refused: employee % would end up managing themselves through the chain.', new.employee_id
          using errcode = '23514';
      end if;
      v_depth := v_depth + 1;
      if v_depth > 1000 then
        raise exception 'Manager chain above % is deeper than 1000 levels; refusing (existing data may already contain a cycle).', new.employee_id
          using errcode = '23514';
      end if;
      select e.manager_employee_id into v_cursor from wfo.wfo_employee e where e.employee_id = v_cursor;
    end loop;
  end if;

  return new;
end;
$function$;

-- ⚠️ Restores the RETIRED code -- only correct if applied together with rolling back
-- 20260930120000 (which renamed WFO_RESOURCES -> WFO_HR_EMPLOYEE). Run that rollback first.
drop policy if exists wfo_employee_resources_select on wfo.wfo_employee;
create policy wfo_employee_resources_select on wfo.wfo_employee for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'READ'));
drop policy if exists wfo_employee_insert on wfo.wfo_employee;
create policy wfo_employee_insert on wfo.wfo_employee for insert with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'CREATE'));
drop policy if exists wfo_employee_update on wfo.wfo_employee;
create policy wfo_employee_update on wfo.wfo_employee for update using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'UPDATE')) with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'UPDATE'));
drop policy if exists wfo_employee_delete on wfo.wfo_employee;
create policy wfo_employee_delete on wfo.wfo_employee for delete using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'DELETE'));

drop policy if exists wfo_employee_job_history_select on wfo.wfo_employee_job_history;
create policy wfo_employee_job_history_select on wfo.wfo_employee_job_history for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'READ'));
drop policy if exists wfo_employee_job_history_update on wfo.wfo_employee_job_history;
create policy wfo_employee_job_history_update on wfo.wfo_employee_job_history for update using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'UPDATE')) with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'UPDATE'));

drop policy if exists wfo_employee_manager_history_select on wfo.wfo_employee_manager_history;
create policy wfo_employee_manager_history_select on wfo.wfo_employee_manager_history for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'READ'));
drop policy if exists wfo_employee_manager_history_update on wfo.wfo_employee_manager_history;
create policy wfo_employee_manager_history_update on wfo.wfo_employee_manager_history for update using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'UPDATE')) with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'UPDATE'));

drop policy if exists wfo_employee_project_select on wfo.wfo_employee_project;
create policy wfo_employee_project_select on wfo.wfo_employee_project for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'READ'));
drop policy if exists wfo_employee_project_insert on wfo.wfo_employee_project;
create policy wfo_employee_project_insert on wfo.wfo_employee_project for insert with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'CREATE'));
drop policy if exists wfo_employee_project_update on wfo.wfo_employee_project;
create policy wfo_employee_project_update on wfo.wfo_employee_project for update using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'UPDATE')) with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'UPDATE'));
drop policy if exists wfo_employee_project_delete on wfo.wfo_employee_project;
create policy wfo_employee_project_delete on wfo.wfo_employee_project for delete using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'DELETE'));

drop policy if exists wfo_employee_skill_select on wfo.wfo_employee_skill;
create policy wfo_employee_skill_select on wfo.wfo_employee_skill for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'READ'));
drop policy if exists wfo_employee_skill_insert on wfo.wfo_employee_skill;
create policy wfo_employee_skill_insert on wfo.wfo_employee_skill for insert with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'CREATE'));
drop policy if exists wfo_employee_skill_update on wfo.wfo_employee_skill;
create policy wfo_employee_skill_update on wfo.wfo_employee_skill for update using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'UPDATE')) with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'UPDATE'));
drop policy if exists wfo_employee_skill_delete on wfo.wfo_employee_skill;
create policy wfo_employee_skill_delete on wfo.wfo_employee_skill for delete using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'DELETE'));

drop policy if exists wfo_employee_document_select on wfo.wfo_employee_document;
create policy wfo_employee_document_select on wfo.wfo_employee_document for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'READ'));
drop policy if exists wfo_employee_document_delete on wfo.wfo_employee_document;
create policy wfo_employee_document_delete on wfo.wfo_employee_document for delete using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'DELETE'));

drop policy if exists wfo_employee_personal_select on wfo.wfo_employee_personal;
create policy wfo_employee_personal_select on wfo.wfo_employee_personal for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'READ'));
drop policy if exists wfo_employee_personal_insert on wfo.wfo_employee_personal;
create policy wfo_employee_personal_insert on wfo.wfo_employee_personal for insert with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'CREATE'));
drop policy if exists wfo_employee_personal_update on wfo.wfo_employee_personal;
create policy wfo_employee_personal_update on wfo.wfo_employee_personal for update using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'UPDATE')) with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'UPDATE'));
drop policy if exists wfo_employee_personal_delete on wfo.wfo_employee_personal;
create policy wfo_employee_personal_delete on wfo.wfo_employee_personal for delete using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'DELETE'));

drop policy if exists wfo_employee_certification_select on wfo.wfo_employee_certification;
create policy wfo_employee_certification_select on wfo.wfo_employee_certification for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'READ'));
drop policy if exists wfo_employee_certification_self_insert on wfo.wfo_employee_certification;
create policy wfo_employee_certification_self_insert on wfo.wfo_employee_certification for insert with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'CREATE'));
drop policy if exists wfo_employee_certification_self_update on wfo.wfo_employee_certification;
create policy wfo_employee_certification_self_update on wfo.wfo_employee_certification for update using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'UPDATE')) with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'UPDATE'));
drop policy if exists wfo_employee_certification_delete on wfo.wfo_employee_certification;
create policy wfo_employee_certification_delete on wfo.wfo_employee_certification for delete using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'DELETE'));

commit;

notify pgrst, 'reload schema';
