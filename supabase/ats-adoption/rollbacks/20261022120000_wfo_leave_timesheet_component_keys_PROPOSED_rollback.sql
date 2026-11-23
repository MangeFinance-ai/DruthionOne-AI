-- Rollback for proposed 20261022120000 interface-key mapping; never run unless its proposal was applied.
begin;
do $guard$
begin
  if exists (
    select 1 from (values
      ('WFO_MY_LEAVE','wfo.me.leave'),
      ('WFO_TEAM_LEAVE','wfo.team.leave'),
      ('WFO_TEAM_TIMESHEET','wfo.team.timesheets'),
      ('WFO_CFG_LEAVE_TYPE','wfo.settings.leave-types'),
      ('WFO_CFG_HOLIDAY','wfo.settings.holidays'),
      ('WFO_RPT_TIMESHEET','wfo.reports.timesheets')
    ) v(interface_code, component_key)
    where not exists (select 1 from admin.application_interface ai
      where ai.interface_code = v.interface_code and ai.component_key = v.component_key)
  ) then
    raise exception 'WFO_INTERFACE_COMPONENT_ROLLBACK_DRIFT: expected mapped component key changed';
  end if;
end $guard$;
update admin.application_interface set component_key = 'wfo.coming-soon'
where (interface_code, component_key) in (
  ('WFO_MY_LEAVE','wfo.me.leave'),
  ('WFO_TEAM_LEAVE','wfo.team.leave'),
  ('WFO_TEAM_TIMESHEET','wfo.team.timesheets'),
  ('WFO_CFG_LEAVE_TYPE','wfo.settings.leave-types'),
  ('WFO_CFG_HOLIDAY','wfo.settings.holidays'),
  ('WFO_RPT_TIMESHEET','wfo.reports.timesheets')
);
notify pgrst, 'reload schema';
commit;
