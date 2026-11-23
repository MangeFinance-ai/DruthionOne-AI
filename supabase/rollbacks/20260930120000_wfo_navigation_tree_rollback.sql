-- Rollback for 20260930120000_wfo_navigation_tree.sql
begin;

do $$
declare
  v_application_id bigint;
  v_new_codes text[] := array[
    'WFO_TEAM_OVERVIEW','WFO_TEAM_APPROVAL','WFO_TEAM_TIMESHEET','WFO_TEAM_LEAVE','WFO_TEAM_AVAILABILITY',
    'WFO_HR_ORG_CHART','WFO_HR_DOC_COMPLIANCE',
    'WFO_RES_BENCH','WFO_RES_ASSIGNMENT','WFO_RES_MATCH',
    'WFO_ATS_OPENING','WFO_ATS_CANDIDATE','WFO_ATS_PIPELINE','WFO_ATS_INTERVIEW','WFO_ATS_OFFER',
    'WFO_RPT_HEADCOUNT','WFO_RPT_UTILIZATION','WFO_RPT_LEAVE','WFO_RPT_TIMESHEET',
    'WFO_CFG_GRP_TIME','WFO_CFG_LEAVE_TYPE','WFO_CFG_HOLIDAY',
    'WFO_CFG_GRP_LIFECYCLE','WFO_CFG_PROCESS_TEMPLATE',
    'WFO_CFG_GRP_CONTENT','WFO_CFG_CODELIST','WFO_CFG_AUDIT'
  ];
begin
  select application_id into v_application_id from admin.application where application_code = 'WFO';

  -- Undo the renamed/moved reuse-in-place interfaces first.
  update admin.application_interface set interface_code = 'WFO_RESOURCES', interface_name = 'Resources', route = '/wfo/resources', display_order = 10 where interface_code = 'WFO_HR_EMPLOYEE';
  update admin.application_interface set interface_code = 'WFO_LEAVE', interface_name = 'Leave', route = '/wfo/leave', display_order = 30 where interface_code = 'WFO_HR_LEAVE';
  update admin.application_interface set interface_code = 'WFO_TIMESHEETS', interface_name = 'Timesheets', route = '/wfo/timesheets', display_order = 40 where interface_code = 'WFO_HR_TIMESHEET';
  update admin.application_interface set interface_code = 'WFO_ONBOARDING', interface_name = 'Onboarding', route = '/wfo/onboarding',
    module_id = (select module_id from admin.application_module where module_code = 'WFO_OPERATIONS' and application_id = v_application_id), display_order = 10
    where interface_code = 'WFO_HR_LIFECYCLE';
  update admin.application_interface set interface_code = 'WFO_PROJECTS', interface_name = 'Projects', route = '/wfo/projects', display_order = 10 where interface_code = 'WFO_RES_PROJECT';
  update admin.application_interface set interface_code = 'WFO_REQUIREMENTS', interface_name = 'Requirements', route = '/wfo/requirements', display_order = 20 where interface_code = 'WFO_RES_REQUIREMENT';
  update admin.application_interface set is_navigable = true where interface_code = 'WFO_TASKS';
  update admin.application_interface set interface_code = 'WFO_KNOWLEDGE', interface_name = 'Knowledge', route = '/wfo/knowledge',
    module_id = (select module_id from admin.application_module where module_code = 'WFO_OPERATIONS' and application_id = v_application_id), parent_interface_id = null, display_order = 20
    where interface_code = 'WFO_CFG_KNOWLEDGE';

  -- Grants and interfaces created by the migration.
  delete from admin.role_interface_privilege where interface_id in (select interface_id from admin.application_interface where interface_code = any(v_new_codes));
  delete from admin.application_interface where interface_code = any(v_new_codes);

  -- New modules.
  delete from admin.application_module where module_code in ('WFO_TEAM', 'WFO_TALENT', 'WFO_REPORTS') and application_id = v_application_id;

  -- Module renames/reorders.
  update admin.application_module set module_code = 'WFO_PROJECTS', module_name = 'Projects', display_order = 30 where module_code = 'WFO_RESOURCING' and application_id = v_application_id;
  update admin.application_module set display_order = 20 where module_code = 'WFO_PEOPLE' and application_id = v_application_id;
end $$;

commit;

notify pgrst, 'reload schema';
