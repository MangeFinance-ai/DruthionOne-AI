-- ROLLBACK for file 73 (wfo_reports_foundation, ledger 20261112285000). PROPOSED, NOT APPLIED.
-- Removes the six report interface rows (and every grant and user_role row that points at them), the export log (its rows are LOST), the snapshot table (its frozen history is LOST), the helper and public functions, and the ledger row.
-- The six indexes are left in place (they are harmless and shared with other queries); drop them by hand if wanted: ix_wfo_employee_org_dept_status, ix_wfo_employee_org_hire, ix_wfo_employee_org_last_working, ix_wfo_timesheet_org_week_status, ix_wfo_timesheet_entry_org_date, ix_wfo_ats_application_org_applied.
-- Roll back files 81 to 74 FIRST (they call these helpers; plpgsql does not track that, so the drop would succeed and the reports would then fail at run time). Deploy the app without the report pages first, or the menu entries error.
begin;
do $preflight$
declare v_v text;
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112285000') then raise exception 'RPT_FOUNDATION_ROLLBACK_DRIFT: ledger row 20261112285000 is not there; file 73 is not applied. Nothing was changed.'; end if;
  foreach v_v in array array['20261112286000', '20261112287000', '20261112288000', '20261112289000', '20261112290000', '20261112291000', '20261112292000', '20261112293000'] loop
    if exists (select 1 from supabase_migrations.schema_migrations where version = v_v) then raise exception 'RPT_FOUNDATION_ROLLBACK_DRIFT: ledger row % (a report file that needs file 73) is still applied; roll it back first. Nothing was changed.', v_v; end if;
  end loop;
end $preflight$;

delete from admin.user_role where interface_id in (select interface_id from admin.application_interface where interface_code in ('WFO_RPT_ATTRITION', 'WFO_RPT_ATTENDANCE', 'WFO_RPT_COMPENSATION', 'WFO_RPT_RECRUITMENT', 'WFO_RPT_DIVERSITY', 'WFO_RPT_COMPLIANCE'));
delete from admin.role_interface_privilege where interface_id in (select interface_id from admin.application_interface where interface_code in ('WFO_RPT_ATTRITION', 'WFO_RPT_ATTENDANCE', 'WFO_RPT_COMPENSATION', 'WFO_RPT_RECRUITMENT', 'WFO_RPT_DIVERSITY', 'WFO_RPT_COMPLIANCE'));
delete from admin.application_interface where interface_code in ('WFO_RPT_ATTRITION', 'WFO_RPT_ATTENDANCE', 'WFO_RPT_COMPENSATION', 'WFO_RPT_RECRUITMENT', 'WFO_RPT_DIVERSITY', 'WFO_RPT_COMPLIANCE');

drop function wfo.fn_rpt_log_export(text, jsonb, integer);
drop function wfo.fn_rpt_filter_options();
drop function wfo.fn_rpt_chart(text, text, text, text, jsonb, text, integer, integer, integer, text, text);
drop function wfo.fn_rpt_kpi(text, text, numeric, text, numeric, text, text, text);
drop function wfo.fn_rpt_group_people(jsonb, integer);
drop function wfo.fn_rpt_group(jsonb, integer);
drop function wfo.fn_rpt_period(jsonb);
drop function wfo.fn_rpt_people(bigint, text, uuid, jsonb);
drop function wfo.fn_rpt_begin(text);
drop function wfo.fn_rpt_filter_date(jsonb, text);
drop function wfo.fn_rpt_filter_uuid(jsonb, text);
drop function wfo.fn_rpt_working_at(date, date, text, date);
drop function wfo.fn_rpt_current_statuses();
drop table wfo.wfo_headcount_snapshot;
drop table wfo.wfo_report_export_log;

notify pgrst, 'reload schema';
delete from supabase_migrations.schema_migrations where version = '20261112285000';
commit;
