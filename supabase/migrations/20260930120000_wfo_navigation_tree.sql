-- Druthion One -- WFO sidebar/navigation tree rebuild. Reuses every existing module and
-- interface row it can (renamed/moved in place, same interface_id, so existing
-- role_interface_privilege grants keep working with zero re-grant); creates only what is
-- genuinely absent. No table, RLS policy or CRUD function is touched by this migration.
--
-- Schema: admin (metadata only). Reversible: supabase/rollbacks/20260930120000_wfo_navigation_tree_rollback.sql

begin;

set local check_function_bodies = off;

do $$
declare
  v_application_id bigint;
  v_team_module_id bigint;
  v_talent_module_id bigint;
  v_reports_module_id bigint;
  v_grp_time_id bigint;
  v_grp_lifecycle_id bigint;
  v_grp_content_id bigint;
begin
  select application_id into v_application_id from admin.application where application_code = 'WFO';
  if v_application_id is null then
    raise exception 'WFO application row not found -- nothing changed.';
  end if;

  -- ══════════════════════════════════════════════════════════════════════
  -- PART 1 -- reorder / rename existing modules in place (same module_id)
  -- ══════════════════════════════════════════════════════════════════════
  update admin.application_module set display_order = 40 where module_code = 'WFO_PEOPLE' and application_id = v_application_id;
  update admin.application_module set module_code = 'WFO_RESOURCING', module_name = 'Resourcing', display_order = 50
    where module_code = 'WFO_PROJECTS' and application_id = v_application_id;

  -- ══════════════════════════════════════════════════════════════════════
  -- PART 2 -- new top-level modules (My Team / Talent Acquisition / Reports)
  -- ══════════════════════════════════════════════════════════════════════
  if not exists (select 1 from admin.application_module where module_code = 'WFO_TEAM' and application_id = v_application_id) then
    insert into admin.application_module (application_id, module_code, module_name, display_order, is_navigable)
    values (v_application_id, 'WFO_TEAM', 'My Team', 30, true);
  end if;
  select module_id into v_team_module_id from admin.application_module where module_code = 'WFO_TEAM' and application_id = v_application_id;

  if not exists (select 1 from admin.application_module where module_code = 'WFO_TALENT' and application_id = v_application_id) then
    insert into admin.application_module (application_id, module_code, module_name, display_order, is_navigable)
    values (v_application_id, 'WFO_TALENT', 'Talent Acquisition', 60, true);
  end if;
  select module_id into v_talent_module_id from admin.application_module where module_code = 'WFO_TALENT' and application_id = v_application_id;

  if not exists (select 1 from admin.application_module where module_code = 'WFO_REPORTS' and application_id = v_application_id) then
    insert into admin.application_module (application_id, module_code, module_name, display_order, is_navigable)
    values (v_application_id, 'WFO_REPORTS', 'Reports', 70, true);
  end if;
  select module_id into v_reports_module_id from admin.application_module where module_code = 'WFO_REPORTS' and application_id = v_application_id;

  -- ══════════════════════════════════════════════════════════════════════
  -- PART 3 -- rename/move existing interfaces in place (same interface_id --
  -- existing role_interface_privilege grants on these ids survive unchanged,
  -- same ♻ convention used by the P1 foundation migration).
  -- ══════════════════════════════════════════════════════════════════════
  update admin.application_interface set interface_code = 'WFO_HR_EMPLOYEE', interface_name = 'Employees', route = '/wfo/people/employees', display_order = 10
    where interface_code = 'WFO_RESOURCES';
  update admin.application_interface set interface_code = 'WFO_HR_LEAVE', interface_name = 'Leave Administration', route = '/wfo/people/leave', display_order = 40
    where interface_code = 'WFO_LEAVE';
  update admin.application_interface set interface_code = 'WFO_HR_TIMESHEET', interface_name = 'Timesheet Administration', route = '/wfo/people/timesheets', display_order = 50
    where interface_code = 'WFO_TIMESHEETS';
  -- WFO_ONBOARDING moves module (was under the now-orphaned WFO_OPERATIONS module).
  update admin.application_interface i set
    interface_code = 'WFO_HR_LIFECYCLE', interface_name = 'Onboarding & Offboarding', route = '/wfo/people/lifecycle',
    module_id = (select module_id from admin.application_module where module_code = 'WFO_PEOPLE' and application_id = v_application_id),
    display_order = 30
  where i.interface_code = 'WFO_ONBOARDING';

  update admin.application_interface set interface_code = 'WFO_RES_PROJECT', interface_name = 'Projects', route = '/wfo/resourcing/projects', display_order = 10
    where interface_code = 'WFO_PROJECTS';
  update admin.application_interface set interface_code = 'WFO_RES_REQUIREMENT', interface_name = 'Staffing Requirements', route = '/wfo/resourcing/requirements', display_order = 40
    where interface_code = 'WFO_REQUIREMENTS';
  -- Not in the target sidebar tree -- hidden, not deleted (data and grants untouched).
  update admin.application_interface set is_navigable = false where interface_code = 'WFO_TASKS';

  -- WFO_CFG_GRP_CONTENT is created below; WFO_KNOWLEDGE is reassigned under it afterward.

  -- ══════════════════════════════════════════════════════════════════════
  -- PART 4 -- My Team (all new, all "coming soon" until their own build slice)
  -- ══════════════════════════════════════════════════════════════════════
  insert into admin.application_interface (application_id, module_id, interface_code, interface_name, interface_type, route, component_key, is_navigable, display_order)
  select v_application_id, v_team_module_id, code, name, 'PAGE', route, 'wfo.coming-soon', true, ord
  from (values
    ('WFO_TEAM_OVERVIEW', 'Team Overview', '/wfo/team', 10),
    ('WFO_TEAM_APPROVAL', 'Approvals', '/wfo/team/approvals', 20),
    ('WFO_TEAM_TIMESHEET', 'Team Timesheets', '/wfo/team/timesheets', 30),
    ('WFO_TEAM_LEAVE', 'Team Leave Calendar', '/wfo/team/leave', 40),
    ('WFO_TEAM_AVAILABILITY', 'Team Skills & Availability', '/wfo/team/availability', 50)
  ) as v(code, name, route, ord)
  where not exists (select 1 from admin.application_interface where interface_code = v.code);

  -- ══════════════════════════════════════════════════════════════════════
  -- PART 5 -- People: two genuinely new pages (Org Chart, Document Compliance)
  -- ══════════════════════════════════════════════════════════════════════
  insert into admin.application_interface (application_id, module_id, interface_code, interface_name, interface_type, route, component_key, is_navigable, display_order)
  select v_application_id, (select module_id from admin.application_module where module_code = 'WFO_PEOPLE' and application_id = v_application_id),
    code, name, 'PAGE', route, 'wfo.coming-soon', true, ord
  from (values
    ('WFO_HR_ORG_CHART', 'Org Chart', '/wfo/people/org-chart', 20),
    ('WFO_HR_DOC_COMPLIANCE', 'Document Compliance', '/wfo/people/compliance', 60)
  ) as v(code, name, route, ord)
  where not exists (select 1 from admin.application_interface where interface_code = v.code);

  -- ══════════════════════════════════════════════════════════════════════
  -- PART 6 -- Resourcing: three genuinely new pages (Bench, Assignments, Matching)
  -- ══════════════════════════════════════════════════════════════════════
  insert into admin.application_interface (application_id, module_id, interface_code, interface_name, interface_type, route, component_key, is_navigable, display_order)
  select v_application_id, (select module_id from admin.application_module where module_code = 'WFO_RESOURCING' and application_id = v_application_id),
    code, name, 'PAGE', route, 'wfo.coming-soon', true, ord
  from (values
    ('WFO_RES_BENCH', 'Bench & Availability', '/wfo/resourcing/bench', 20),
    ('WFO_RES_ASSIGNMENT', 'Project Assignments', '/wfo/resourcing/assignments', 30),
    ('WFO_RES_MATCH', 'Matching', '/wfo/resourcing/matching', 50)
  ) as v(code, name, route, ord)
  where not exists (select 1 from admin.application_interface where interface_code = v.code);

  -- ══════════════════════════════════════════════════════════════════════
  -- PART 7 -- Talent Acquisition (all new)
  -- ══════════════════════════════════════════════════════════════════════
  insert into admin.application_interface (application_id, module_id, interface_code, interface_name, interface_type, route, component_key, is_navigable, display_order)
  select v_application_id, v_talent_module_id, code, name, 'PAGE', route, 'wfo.coming-soon', true, ord
  from (values
    ('WFO_ATS_OPENING', 'Job Openings', '/wfo/talent/openings', 10),
    ('WFO_ATS_CANDIDATE', 'Candidates', '/wfo/talent/candidates', 20),
    ('WFO_ATS_PIPELINE', 'Pipeline', '/wfo/talent/pipeline', 30),
    ('WFO_ATS_INTERVIEW', 'Interviews', '/wfo/talent/interviews', 40),
    ('WFO_ATS_OFFER', 'Offers', '/wfo/talent/offers', 50)
  ) as v(code, name, route, ord)
  where not exists (select 1 from admin.application_interface where interface_code = v.code);

  -- ══════════════════════════════════════════════════════════════════════
  -- PART 8 -- Reports (all new)
  -- ══════════════════════════════════════════════════════════════════════
  insert into admin.application_interface (application_id, module_id, interface_code, interface_name, interface_type, route, component_key, is_navigable, display_order)
  select v_application_id, v_reports_module_id, code, name, 'PAGE', route, 'wfo.coming-soon', true, ord
  from (values
    ('WFO_RPT_HEADCOUNT', 'Headcount & Movement', '/wfo/reports/headcount', 10),
    ('WFO_RPT_UTILIZATION', 'Bench & Utilization', '/wfo/reports/utilization', 20),
    ('WFO_RPT_LEAVE', 'Leave Liability', '/wfo/reports/leave', 30),
    ('WFO_RPT_TIMESHEET', 'Timesheet Compliance', '/wfo/reports/timesheets', 40)
  ) as v(code, name, route, ord)
  where not exists (select 1 from admin.application_interface where interface_code = v.code);

  -- ══════════════════════════════════════════════════════════════════════
  -- PART 9 -- HR Settings: three new GROUPs (Time & Leave / Lifecycle / Content & Lists),
  -- reusing the same non-navigable GROUP pattern already live for Organization
  -- Structure (WFO_CFG_GRP_ORG) and Talent Catalog (WFO_CFG_GRP_TALENT).
  -- ══════════════════════════════════════════════════════════════════════
  if not exists (select 1 from admin.application_interface where interface_code = 'WFO_CFG_GRP_TIME') then
    insert into admin.application_interface (application_id, module_id, interface_code, interface_name, interface_type, is_navigable, display_order)
    values (v_application_id, (select module_id from admin.application_module where module_code = 'HRADMIN' and application_id = v_application_id), 'WFO_CFG_GRP_TIME', 'Time & Leave', 'GROUP', false, 30);
  end if;
  select interface_id into v_grp_time_id from admin.application_interface where interface_code = 'WFO_CFG_GRP_TIME';

  if not exists (select 1 from admin.application_interface where interface_code = 'WFO_CFG_GRP_LIFECYCLE') then
    insert into admin.application_interface (application_id, module_id, interface_code, interface_name, interface_type, is_navigable, display_order)
    values (v_application_id, (select module_id from admin.application_module where module_code = 'HRADMIN' and application_id = v_application_id), 'WFO_CFG_GRP_LIFECYCLE', 'Lifecycle', 'GROUP', false, 40);
  end if;
  select interface_id into v_grp_lifecycle_id from admin.application_interface where interface_code = 'WFO_CFG_GRP_LIFECYCLE';

  if not exists (select 1 from admin.application_interface where interface_code = 'WFO_CFG_GRP_CONTENT') then
    insert into admin.application_interface (application_id, module_id, interface_code, interface_name, interface_type, is_navigable, display_order)
    values (v_application_id, (select module_id from admin.application_module where module_code = 'HRADMIN' and application_id = v_application_id), 'WFO_CFG_GRP_CONTENT', 'Content & Lists', 'GROUP', false, 50);
  end if;
  select interface_id into v_grp_content_id from admin.application_interface where interface_code = 'WFO_CFG_GRP_CONTENT';

  -- Move the existing Knowledge page under the new Content & Lists group -- reused in
  -- place (same interface_id 's grants survive), same convention as PART 3 above.
  update admin.application_interface set
    interface_code = 'WFO_CFG_KNOWLEDGE', interface_name = 'Knowledge Authoring', route = '/wfo/settings/knowledge',
    module_id = (select module_id from admin.application_module where module_code = 'HRADMIN' and application_id = v_application_id),
    parent_interface_id = v_grp_content_id, display_order = 20
  where interface_code = 'WFO_KNOWLEDGE';

  insert into admin.application_interface (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_type, route, component_key, is_navigable, display_order)
  select v_application_id, (select module_id from admin.application_module where module_code = 'HRADMIN' and application_id = v_application_id), v_grp_time_id,
    code, name, 'PAGE', route, 'wfo.coming-soon', true, ord
  from (values
    ('WFO_CFG_LEAVE_TYPE', 'Leave Types & Policies', '/wfo/settings/leave-types', 10),
    ('WFO_CFG_HOLIDAY', 'Holiday Calendars', '/wfo/settings/holidays', 20)
  ) as v(code, name, route, ord)
  where not exists (select 1 from admin.application_interface where interface_code = v.code);

  insert into admin.application_interface (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_type, route, component_key, is_navigable, display_order)
  select v_application_id, (select module_id from admin.application_module where module_code = 'HRADMIN' and application_id = v_application_id), v_grp_lifecycle_id,
    'WFO_CFG_PROCESS_TEMPLATE', 'Process Templates', 'PAGE', '/wfo/settings/process-templates', 'wfo.coming-soon', true, 10
  where not exists (select 1 from admin.application_interface where interface_code = 'WFO_CFG_PROCESS_TEMPLATE');

  insert into admin.application_interface (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_type, route, component_key, is_navigable, display_order)
  select v_application_id, (select module_id from admin.application_module where module_code = 'HRADMIN' and application_id = v_application_id), v_grp_content_id,
    code, name, 'PAGE', route, 'wfo.coming-soon', true, ord
  from (values
    ('WFO_CFG_CODELIST', 'Code Lists', '/wfo/settings/code-lists', 10),
    ('WFO_CFG_AUDIT', 'HR Audit Log', '/wfo/settings/audit', 30)
  ) as v(code, name, route, ord)
  where not exists (select 1 from admin.application_interface where interface_code = v.code);

  -- ══════════════════════════════════════════════════════════════════════
  -- PART 10 -- grant CREATE/READ/UPDATE/DELETE on every brand-new interface to
  -- whichever roles already hold WFO access. Only ADMIN and PLATFORM_ADMINISTRATOR
  -- currently hold any WFO grant at all (verified live), each with full CRUD on
  -- every existing WFO interface -- this mirrors that exact shape for the new ones
  -- so nobody who could already reach Workforce Ops loses visibility of the tree.
  -- Renamed/moved interfaces (PART 3, PART 9's Knowledge move) need no new grant --
  -- reusing the interface_id kept their existing role_interface_privilege rows intact.
  -- ══════════════════════════════════════════════════════════════════════
  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  select r.role_id, i.interface_id, p.privilege_id, 'ALLOW', true
  from admin.application_interface i
  join admin.application_module m on m.module_id = i.module_id and m.application_id = v_application_id
  cross join (select role_id from admin.role where role_code in ('ADMIN', 'PLATFORM_ADMINISTRATOR')) r
  cross join (select privilege_id from admin.privilege where privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')) p
  where i.interface_code = any(array[
    'WFO_TEAM_OVERVIEW','WFO_TEAM_APPROVAL','WFO_TEAM_TIMESHEET','WFO_TEAM_LEAVE','WFO_TEAM_AVAILABILITY',
    'WFO_HR_ORG_CHART','WFO_HR_DOC_COMPLIANCE',
    'WFO_RES_BENCH','WFO_RES_ASSIGNMENT','WFO_RES_MATCH',
    'WFO_ATS_OPENING','WFO_ATS_CANDIDATE','WFO_ATS_PIPELINE','WFO_ATS_INTERVIEW','WFO_ATS_OFFER',
    'WFO_RPT_HEADCOUNT','WFO_RPT_UTILIZATION','WFO_RPT_LEAVE','WFO_RPT_TIMESHEET',
    'WFO_CFG_GRP_TIME','WFO_CFG_LEAVE_TYPE','WFO_CFG_HOLIDAY',
    'WFO_CFG_GRP_LIFECYCLE','WFO_CFG_PROCESS_TEMPLATE',
    'WFO_CFG_GRP_CONTENT','WFO_CFG_CODELIST','WFO_CFG_AUDIT'
  ])
  and not exists (
    select 1 from admin.role_interface_privilege rip
    where rip.role_id = r.role_id and rip.interface_id = i.interface_id and rip.privilege_id = p.privilege_id
  );

  raise notice 'WFO navigation tree migrated: % new interfaces granted to ADMIN/PLATFORM_ADMINISTRATOR.',
    (select count(*) from admin.application_interface i join admin.application_module m on m.module_id = i.module_id
     where m.application_id = v_application_id and i.interface_code like any(array['WFO_TEAM%','WFO_HR_ORG_CHART','WFO_HR_DOC_COMPLIANCE','WFO_RES_BENCH','WFO_RES_ASSIGNMENT','WFO_RES_MATCH','WFO_ATS%','WFO_RPT%','WFO_CFG_GRP_TIME','WFO_CFG_LEAVE_TYPE','WFO_CFG_HOLIDAY','WFO_CFG_GRP_LIFECYCLE','WFO_CFG_PROCESS_TEMPLATE','WFO_CFG_GRP_CONTENT','WFO_CFG_CODELIST','WFO_CFG_AUDIT']));
end $$;

commit;

notify pgrst, 'reload schema';
