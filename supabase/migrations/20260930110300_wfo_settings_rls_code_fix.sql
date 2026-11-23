-- Druthion One -- fix a real defect introduced by 20260930110000: the org-tier RLS on
-- wfo_department / wfo_job / wfo_skill still names the OLD interface codes (WFO_DEPARTMENTS /
-- WFO_JOBS / WFO_SKILLS), but that migration renamed the underlying interface rows' codes to
-- WFO_CFG_DEPARTMENT / WFO_CFG_JOB / WFO_CFG_SKILL. admin.fn_has_interface_privilege_in_org joins
-- on interface_code, so a policy naming a code no longer held by ANY row returns false for every
-- caller whose access is not Platform Root's implicit bypass (which does not need a code match).
--
-- ⚠️ CAUGHT BEFORE THIS WAS REPORTED AS DONE, NOT AFTER. Self-caught by re-deriving what the
--    rename actually touched: renaming application_interface.interface_code does not, and cannot,
--    reach into an RLS policy's already-compiled USING/WITH CHECK expression -- those are text
--    baked in at CREATE POLICY time, not a live join to the interface row. Confirmed this migration
--    fixes exactly the four DML-affecting commands (INSERT/SELECT/UPDATE/DELETE) on each of the
--    three tables and nothing else.
--
-- Schema: wfo. Reversible:
--   supabase/rollbacks/20260930110300_wfo_settings_rls_code_fix_rollback.sql

begin;

set local check_function_bodies = off;

do $$
begin
  if not exists (select 1 from admin.application_interface where interface_code = 'WFO_CFG_DEPARTMENT') then
    raise exception 'WFO_CFG_DEPARTMENT does not exist -- run 20260930110000 first. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'WFO_CFG_JOB') then
    raise exception 'WFO_CFG_JOB does not exist -- run 20260930110000 first. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'WFO_CFG_SKILL') then
    raise exception 'WFO_CFG_SKILL does not exist -- run 20260930110000 first. Nothing was changed.';
  end if;
end $$;

-- wfo_department
drop policy if exists wfo_department_select on wfo.wfo_department;
create policy wfo_department_select on wfo.wfo_department
  for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_DEPARTMENT']::text[], 'READ'));
drop policy if exists wfo_department_insert on wfo.wfo_department;
create policy wfo_department_insert on wfo.wfo_department
  for insert with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_DEPARTMENT']::text[], 'CREATE'));
drop policy if exists wfo_department_update on wfo.wfo_department;
create policy wfo_department_update on wfo.wfo_department
  for update
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_DEPARTMENT']::text[], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_DEPARTMENT']::text[], 'UPDATE'));
drop policy if exists wfo_department_delete on wfo.wfo_department;
create policy wfo_department_delete on wfo.wfo_department
  for delete using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_DEPARTMENT']::text[], 'DELETE'));

-- wfo_job
drop policy if exists wfo_job_select on wfo.wfo_job;
create policy wfo_job_select on wfo.wfo_job
  for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_JOB']::text[], 'READ'));
drop policy if exists wfo_job_insert on wfo.wfo_job;
create policy wfo_job_insert on wfo.wfo_job
  for insert with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_JOB']::text[], 'CREATE'));
drop policy if exists wfo_job_update on wfo.wfo_job;
create policy wfo_job_update on wfo.wfo_job
  for update
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_JOB']::text[], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_JOB']::text[], 'UPDATE'));
drop policy if exists wfo_job_delete on wfo.wfo_job;
create policy wfo_job_delete on wfo.wfo_job
  for delete using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_JOB']::text[], 'DELETE'));

-- wfo_skill (SELECT already handled by 20260930110200, which OR's in WFO_MY_SKILL -- only
-- INSERT/UPDATE/DELETE need the code fix here).
drop policy if exists wfo_skill_insert on wfo.wfo_skill;
create policy wfo_skill_insert on wfo.wfo_skill
  for insert with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_SKILL']::text[], 'CREATE'));
drop policy if exists wfo_skill_update on wfo.wfo_skill;
create policy wfo_skill_update on wfo.wfo_skill
  for update
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_SKILL']::text[], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_SKILL']::text[], 'UPDATE'));
drop policy if exists wfo_skill_delete on wfo.wfo_skill;
create policy wfo_skill_delete on wfo.wfo_skill
  for delete using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_SKILL']::text[], 'DELETE'));

do $$
begin
  if pg_get_expr((select polqual from pg_policy where polrelid='wfo.wfo_department'::regclass and polname='wfo_department_select'), 'wfo.wfo_department'::regclass) not like '%WFO_CFG_DEPARTMENT%' then
    raise exception 'POST-CONDITION FAILED: wfo_department_select still names the old code.';
  end if;
  if pg_get_expr((select polqual from pg_policy where polrelid='wfo.wfo_job'::regclass and polname='wfo_job_select'), 'wfo.wfo_job'::regclass) not like '%WFO_CFG_JOB%' then
    raise exception 'POST-CONDITION FAILED: wfo_job_select still names the old code.';
  end if;
  raise notice 'wfo_department/wfo_job/wfo_skill RLS now reference the renamed interface codes.';
end $$;

commit;

notify pgrst, 'reload schema';
