-- Rollback for 20260930110300_wfo_settings_rls_code_fix.sql
-- Restores the (broken, post-rename) policies naming WFO_DEPARTMENTS/WFO_JOBS/WFO_SKILLS.
-- ⚠️ ONLY CORRECT IF THE 20260930110000 RENAME IS ALSO ROLLED BACK. Run that rollback first.
begin;
set local check_function_bodies = off;

drop policy if exists wfo_department_select on wfo.wfo_department;
create policy wfo_department_select on wfo.wfo_department for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_DEPARTMENTS']::text[], 'READ'));
drop policy if exists wfo_department_insert on wfo.wfo_department;
create policy wfo_department_insert on wfo.wfo_department for insert with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_DEPARTMENTS']::text[], 'CREATE'));
drop policy if exists wfo_department_update on wfo.wfo_department;
create policy wfo_department_update on wfo.wfo_department for update using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_DEPARTMENTS']::text[], 'UPDATE')) with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_DEPARTMENTS']::text[], 'UPDATE'));
drop policy if exists wfo_department_delete on wfo.wfo_department;
create policy wfo_department_delete on wfo.wfo_department for delete using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_DEPARTMENTS']::text[], 'DELETE'));

drop policy if exists wfo_job_select on wfo.wfo_job;
create policy wfo_job_select on wfo.wfo_job for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_JOBS']::text[], 'READ'));
drop policy if exists wfo_job_insert on wfo.wfo_job;
create policy wfo_job_insert on wfo.wfo_job for insert with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_JOBS']::text[], 'CREATE'));
drop policy if exists wfo_job_update on wfo.wfo_job;
create policy wfo_job_update on wfo.wfo_job for update using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_JOBS']::text[], 'UPDATE')) with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_JOBS']::text[], 'UPDATE'));
drop policy if exists wfo_job_delete on wfo.wfo_job;
create policy wfo_job_delete on wfo.wfo_job for delete using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_JOBS']::text[], 'DELETE'));

drop policy if exists wfo_skill_insert on wfo.wfo_skill;
create policy wfo_skill_insert on wfo.wfo_skill for insert with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_SKILLS']::text[], 'CREATE'));
drop policy if exists wfo_skill_update on wfo.wfo_skill;
create policy wfo_skill_update on wfo.wfo_skill for update using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_SKILLS']::text[], 'UPDATE')) with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_SKILLS']::text[], 'UPDATE'));
drop policy if exists wfo_skill_delete on wfo.wfo_skill;
create policy wfo_skill_delete on wfo.wfo_skill for delete using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_SKILLS']::text[], 'DELETE'));

commit;
notify pgrst, 'reload schema';
