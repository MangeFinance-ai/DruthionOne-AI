-- Read-only interface component mapping verification. WFO_RPT_LEAVE has no
-- registered screen and should remain wfo.coming-soon.
select interface_id, interface_code, route, component_key, status, display_order
from admin.application_interface
where interface_code in ('WFO_MY_LEAVE','WFO_TEAM_LEAVE','WFO_TEAM_TIMESHEET',
                         'WFO_CFG_LEAVE_TYPE','WFO_CFG_HOLIDAY','WFO_RPT_LEAVE','WFO_RPT_TIMESHEET')
order by interface_code;
