-- PROPOSED ONLY. Point existing interface rows at their built, registered WFO pages.
-- WFO_CFG_HOLIDAY has a registered Holidays screen and is included.
-- WFO_RPT_LEAVE has no screen in the component registry and remains wfo.coming-soon.
-- Rollback: supabase/ats-adoption/rollbacks/20261022120000_wfo_leave_timesheet_component_keys_PROPOSED_rollback.sql
begin;

do $preflight$
declare v_missing text[];
begin
  select array_agg(expected.interface_code order by expected.interface_code)
  into v_missing
  from (values
    ('WFO_MY_LEAVE', 139::bigint, '/wfo/me/leave'),
    ('WFO_TEAM_LEAVE', 101::bigint, '/wfo/team/leave'),
    ('WFO_TEAM_TIMESHEET', 105::bigint, '/wfo/team/timesheets'),
    ('WFO_CFG_LEAVE_TYPE', 124::bigint, '/wfo/settings/leave-types'),
    ('WFO_CFG_HOLIDAY', 123::bigint, '/wfo/settings/holidays'),
    ('WFO_RPT_TIMESHEET', 116::bigint, '/wfo/reports/timesheets')
  ) expected(interface_code, interface_id, route)
  where not exists (
    select 1 from admin.application_interface ai
    where ai.interface_id = expected.interface_id
      and ai.interface_code = expected.interface_code
      and ai.route = expected.route and ai.status = true
      and ai.component_key = 'wfo.coming-soon'
  );
  if v_missing is not null then
    raise exception 'WFO_INTERFACE_COMPONENT_DRIFT: expected live placeholder rows missing or changed: %', array_to_string(v_missing, ', ');
  end if;
  if not exists (select 1 from admin.application_interface where interface_id = 117
      and interface_code = 'WFO_RPT_LEAVE' and route = '/wfo/reports/leave'
      and status = true and component_key = 'wfo.coming-soon') then
    raise exception 'WFO_INTERFACE_COMPONENT_DRIFT: WFO_RPT_LEAVE changed; it has no registered screen and must remain a placeholder';
  end if;
end $preflight$;

update admin.application_interface ai set component_key = v.component_key
from (values
  ('WFO_MY_LEAVE', 'wfo.me.leave'),
  ('WFO_TEAM_LEAVE', 'wfo.team.leave'),
  ('WFO_TEAM_TIMESHEET', 'wfo.team.timesheets'),
  ('WFO_CFG_LEAVE_TYPE', 'wfo.settings.leave-types'),
  ('WFO_CFG_HOLIDAY', 'wfo.settings.holidays'),
  ('WFO_RPT_TIMESHEET', 'wfo.reports.timesheets')
) v(interface_code, component_key)
where ai.interface_code = v.interface_code and ai.component_key = 'wfo.coming-soon';

do $postcheck$
begin
  if exists (select 1 from admin.application_interface where interface_code in
      ('WFO_MY_LEAVE','WFO_TEAM_LEAVE','WFO_TEAM_TIMESHEET','WFO_CFG_LEAVE_TYPE','WFO_CFG_HOLIDAY','WFO_RPT_TIMESHEET')
      and component_key = 'wfo.coming-soon') then
    raise exception 'WFO_INTERFACE_COMPONENT_POSTCHECK_FAILED: placeholder remains';
  end if;
end $postcheck$;
notify pgrst, 'reload schema';
commit;
