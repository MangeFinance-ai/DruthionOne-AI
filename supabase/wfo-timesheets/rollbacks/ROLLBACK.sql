-- WFO timesheets -- GUARDED teardown of 01. NEVER run automatically. Refuses once real data exists (fix forward instead).
-- Does NOT remove the WFO_MY_TIMESHEET interface row (harmless without privileges; it may have pre-existed) and does
-- NOT touch 00_prerequisite (the APPROVE privilege code is shared with WFO-012).
-- Restores the pre-01 state of wfo_timesheet exactly as audited: the four WFO_TIMESHEETS policies and
-- INSERT/UPDATE/DELETE grants to authenticated (they authorize nobody: that interface does not exist).
begin;
do $$
begin
  if to_regclass('wfo.wfo_timesheet_entry') is null then raise exception 'Not applied. Nothing changed.'; end if;
  if exists (select 1 from wfo.wfo_timesheet_entry) then raise exception 'Entries exist; teardown refused. Fix forward.'; end if;
  if exists (select 1 from wfo.wfo_timesheet_history) then raise exception 'History rows exist (audit trail); teardown refused. Fix forward.'; end if;
  if exists (select 1 from wfo.wfo_timesheet where submitted_by is not null or decided_by is not null or revision_number <> 1) then
    raise exception 'wfo_timesheet rows use the new columns; teardown refused. Fix forward.';
  end if;
  if exists (select 1 from admin.role_interface_privilege r join admin.application_interface i on i.interface_id = r.interface_id
             where i.interface_code in ('WFO_MY_TIMESHEET')) then
    raise exception 'Roles hold WFO_MY_TIMESHEET privileges; revoke them in Admin first. Nothing changed.';
  end if;
end $$;

drop trigger trg_wfo_timesheet_record_history on wfo.wfo_timesheet;
drop trigger trg_wfo_timesheet_guard on wfo.wfo_timesheet;
drop table wfo.wfo_timesheet_entry;
drop table wfo.wfo_timesheet_history;
drop function wfo.fn_my_timesheet(date), wfo.fn_save_my_timesheet(date, jsonb, text), wfo.fn_submit_my_timesheet(date),
  wfo.fn_team_timesheets(date, text), wfo.fn_review_timesheet(uuid, text, text),
  wfo.fn_wfo_timesheet_guard(), wfo.fn_wfo_timesheet_record_history(), wfo.fn_wfo_timesheet_history_immutable(),
  wfo.fn_wfo_timesheet_entry_guard(), wfo.fn_wfo_timesheet_entry_total();

drop policy wfo_timesheet_self_select on wfo.wfo_timesheet;
drop policy wfo_timesheet_hr_select on wfo.wfo_timesheet;
drop policy wfo_timesheet_rpt_select on wfo.wfo_timesheet;
alter table wfo.wfo_timesheet
  drop constraint wfo_timesheet_state_data, drop constraint wfo_timesheet_org_ts_emp_key,
  drop constraint wfo_timesheet_employee_week_key, drop constraint wfo_timesheet_week_is_monday,
  drop column revision_number, drop column decided_by, drop column submitted_by;
alter table wfo.wfo_timesheet rename column rejection_reason to decision_note;

grant insert, update, delete on wfo.wfo_timesheet to authenticated;
create policy wfo_timesheet_select on wfo.wfo_timesheet for select
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_TIMESHEETS'], 'READ'));
create policy wfo_timesheet_insert on wfo.wfo_timesheet for insert
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_TIMESHEETS'], 'CREATE'));
create policy wfo_timesheet_update on wfo.wfo_timesheet for update
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_TIMESHEETS'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_TIMESHEETS'], 'UPDATE'));
create policy wfo_timesheet_delete on wfo.wfo_timesheet for delete
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_TIMESHEETS'], 'DELETE'));
commit;
notify pgrst, 'reload schema';
