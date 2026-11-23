-- PROPOSED -- NOT APPLIED. Round 4, item H1 (file 68): who may write project assignments. Records itself as 20261112280000 (name employee_project_policies). Independent of files 41 to 67; apply any time.
-- THE DEFECT: the Project Assignments screen sits under WFO_RES_ASSIGNMENT, but the four RLS policies on wfo.wfo_employee_project check WFO_HR_EMPLOYEE (SELECT READ, INSERT CREATE, UPDATE UPDATE, DELETE DELETE). A user who holds the screen's privilege
--   and not the HR employee one sees the screen and is refused. FIX: each policy accepts the SAME privilege on EITHER interface (WFO_RES_ASSIGNMENT or WFO_HR_EMPLOYEE). Nothing is widened for anyone who holds neither; nobody loses access.
-- Replaces the four policies (their text, read 11 Nov, is checked by the preflight and saved in wfo.c68_backup for the rollback). The two other policies on the table (active_organization_only, must_change_password_guard) are untouched.
begin;
do $preflight$
declare v_n integer; v_c text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112280000') then raise exception 'EMPPOL_DRIFT: ledger row 20261112280000 already exists; this file is already applied. Nothing was changed.'; end if;
  if to_regclass('wfo.c68_backup') is not null then raise exception 'EMPPOL_DRIFT: wfo.c68_backup already exists. Nothing was changed.'; end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'WFO_RES_ASSIGNMENT' and status) then raise exception 'EMPPOL_DRIFT: interface WFO_RES_ASSIGNMENT is missing. Nothing was changed.'; end if;
  select count(*) into v_n from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_project' and policyname in ('wfo_employee_project_select', 'wfo_employee_project_insert', 'wfo_employee_project_update', 'wfo_employee_project_delete');
  if v_n <> 4 then raise exception 'EMPPOL_DRIFT: expected the four policies on wfo_employee_project, found %. Nothing was changed.', v_n; end if;
  for v_c in select coalesce(qual, '') || coalesce(with_check, '') from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_project' and policyname like 'wfo_employee_project\_%' loop
    if v_c not like '%WFO_HR_EMPLOYEE%' or v_c like '%WFO_RES_ASSIGNMENT%' then raise exception 'EMPPOL_DRIFT: a policy is not the text this file was written against. Nothing was changed.'; end if;
  end loop;
end $preflight$;

create table wfo.c68_backup (policyname text primary key, cmd text not null, qual text, with_check text);
revoke all on table wfo.c68_backup from public, anon, authenticated;
insert into wfo.c68_backup select policyname, cmd, qual, with_check from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_project' and policyname like 'wfo_employee_project\_%';

drop policy wfo_employee_project_select on wfo.wfo_employee_project;
drop policy wfo_employee_project_insert on wfo.wfo_employee_project;
drop policy wfo_employee_project_update on wfo.wfo_employee_project;
drop policy wfo_employee_project_delete on wfo.wfo_employee_project;
create policy wfo_employee_project_select on wfo.wfo_employee_project for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RES_ASSIGNMENT', 'WFO_HR_EMPLOYEE'], 'READ'));
create policy wfo_employee_project_insert on wfo.wfo_employee_project for insert with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RES_ASSIGNMENT', 'WFO_HR_EMPLOYEE'], 'CREATE'));
create policy wfo_employee_project_update on wfo.wfo_employee_project for update using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RES_ASSIGNMENT', 'WFO_HR_EMPLOYEE'], 'UPDATE')) with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RES_ASSIGNMENT', 'WFO_HR_EMPLOYEE'], 'UPDATE'));
create policy wfo_employee_project_delete on wfo.wfo_employee_project for delete using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RES_ASSIGNMENT', 'WFO_HR_EMPLOYEE'], 'DELETE'));

do $postcheck$
begin
  if (select count(*) from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_project' and policyname like 'wfo_employee_project\_%' and (coalesce(qual, '') || coalesce(with_check, '')) like '%WFO_RES_ASSIGNMENT%' and (coalesce(qual, '') || coalesce(with_check, '')) like '%WFO_HR_EMPLOYEE%') <> 4 then
    raise exception 'EMPPOL_POSTCHECK: the four policies do not accept both interfaces. Rolling back.'; end if;
end $postcheck$;
notify pgrst, 'reload schema';
insert into supabase_migrations.schema_migrations (version, name) values ('20261112280000', 'employee_project_policies');
commit;
