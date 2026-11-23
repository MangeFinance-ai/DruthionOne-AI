-- Rollback for 20261015110000_wfo_project_rebaseline_and_repoint.sql
-- ⚠️ IRREVERSIBLE DATA NOTE: restores the SCHEMA (rename, FKs, function bodies). Repoints the 14 rows back to
-- wfo_project_old's original ids (recoverable -- this migration never deleted a wfo_project row). The new
-- mfin.project rows this migration created are NOT deleted (something may already reference them). Does NOT
-- restore wfo.fn_replace_timesheet_entries or its grants -- that function was a live security hole and this
-- rollback does not reintroduce it; fn_save_my_timesheet keeps the inlined body.
-- NOT APPLIED to any database.

begin;

do $$
begin
  if to_regclass('wfo.wfo_project') is null then raise exception 'Rollback preflight failed: wfo.wfo_project is missing.'; end if;
end $$;

alter table wfo.wfo_timesheet_entry disable trigger trg_wfo_timesheet_entry_guard;

update wfo.wfo_employee_project ep
   set project_id = m.wfo_project_id
  from (values
    ('ec508646-dc0b-4b8a-bf14-1f7ca8f2f681'::uuid, 2,   'MFIN'),
    ('36faf456-f7e3-4f7a-ae83-edf672662e11'::uuid, 3,   '0001'),
    ('58fc1df1-f756-489d-8dae-fef4d9e22cf5'::uuid, 158, 'MovieR')
  ) as m(wfo_project_id, organization_id, project_code)
  join mfin.project p on p.organization_id = m.organization_id and upper(p.project_code) = upper(m.project_code)
 where ep.project_id = p.id and ep.organization_id = m.organization_id;

update wfo.wfo_timesheet_entry te
   set project_id = m.wfo_project_id
  from (values
    ('ec508646-dc0b-4b8a-bf14-1f7ca8f2f681'::uuid, 2,   'MFIN'),
    ('36faf456-f7e3-4f7a-ae83-edf672662e11'::uuid, 3,   '0001'),
    ('58fc1df1-f756-489d-8dae-fef4d9e22cf5'::uuid, 158, 'MovieR')
  ) as m(wfo_project_id, organization_id, project_code)
  join mfin.project p on p.organization_id = m.organization_id and upper(p.project_code) = upper(m.project_code)
 where te.project_id = p.id and te.organization_id = m.organization_id;

alter table wfo.wfo_timesheet_entry enable trigger trg_wfo_timesheet_entry_guard;

alter table wfo.wfo_employee_project drop constraint if exists wfo_employee_project_project_fkey;
alter table wfo.wfo_employee_project
  add constraint wfo_employee_project_project_fkey foreign key (project_id) references mfin.project(id) on delete restrict not valid;

alter table wfo.wfo_timesheet_entry drop constraint if exists wfo_timesheet_entry_project_fkey;
alter table wfo.wfo_timesheet_entry
  add constraint wfo_timesheet_entry_project_fkey foreign key (project_id) references mfin.project(id) on delete restrict not valid;

alter table mfin.project drop constraint if exists mfin_project_organization_id_id_key;

drop function if exists wfo.fn_promote_pipeline_project(uuid, uuid, uuid);

alter table wfo.wfo_project drop constraint if exists wfo_project_pipeline_stage_check;
alter table wfo.wfo_project drop constraint if exists wfo_project_probability_pct_check;
-- pipeline_stage/expected_*/promoted_mfin_project_id columns are left in place (same posture as every other
-- rollback here that keeps audit-trail-shaped data rather than guessing it is safe to discard it).

alter table wfo.wfo_project rename to wfo_project_old;

commit;

notify pgrst, 'reload schema';
