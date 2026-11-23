-- Registers Workforce Ops as a Druthion product. The frontend contains the
-- closed wfo.* component allowlist; this migration contains the complementary
-- application/module/interface navigation data. Neither side can make a page
-- reachable without the other and a READ grant.
--
-- Source reference: MangeFinance-ai/DTS-WFO, branch Lovable, commit
-- 96b62fa4e42233322c300855eff4de6a03d899b6. Its domain schema is deliberately
-- NOT imported here: it was authored for a separate Supabase project and needs
-- a reviewed Druthion migration before operational data is connected.
--
-- Idempotent and reversible by:
-- supabase/rollbacks/20260916142000_register_workforce_ops_navigation_rollback.sql

begin;

create temporary table tmp_wfo_module (
  module_code text primary key, module_name text not null, module_description text not null, display_order integer not null
) on commit drop;
insert into tmp_wfo_module values
  ('WFO_OPERATIONS', 'Operations', 'Workforce visibility and daily operations.', 10),
  ('WFO_DELIVERY', 'Delivery', 'Projects, resourcing and requirements.', 20),
  ('WFO_PEOPLE', 'People', 'Employee lifecycle and self service.', 30);

create temporary table tmp_wfo_interface (
  module_code text not null, interface_code text primary key, interface_name text not null,
  interface_description text not null, route text not null, component_key text not null, display_order integer not null
) on commit drop;
insert into tmp_wfo_interface values
  ('WFO_OPERATIONS', 'WFO_DASHBOARD', 'Dashboard', 'Workforce operations overview.', '/wfo/dashboard', 'wfo.dashboard', 10),
  ('WFO_OPERATIONS', 'WFO_TIMESHEETS', 'Timesheets', 'Weekly time entry and approvals.', '/wfo/timesheets', 'wfo.timesheets', 20),
  ('WFO_OPERATIONS', 'WFO_LEAVE', 'Leave', 'Leave requests and decisions.', '/wfo/leave', 'wfo.leave', 30),
  ('WFO_OPERATIONS', 'WFO_TASKS', 'Task Queue', 'Operational task tracking.', '/wfo/tasks', 'wfo.tasks', 40),
  ('WFO_DELIVERY', 'WFO_RESOURCES', 'Resources & Bench', 'Workforce resources and availability.', '/wfo/resources', 'wfo.resources', 10),
  ('WFO_DELIVERY', 'WFO_REQUIREMENTS', 'Requirements', 'Hiring and staffing requirements.', '/wfo/requirements', 'wfo.requirements', 20),
  ('WFO_DELIVERY', 'WFO_PROJECTS', 'Projects', 'Project delivery and assignments.', '/wfo/projects', 'wfo.projects', 30),
  ('WFO_PEOPLE', 'WFO_ONBOARDING', 'Onboarding', 'Employee onboarding workflows.', '/wfo/onboarding', 'wfo.onboarding', 10),
  ('WFO_PEOPLE', 'WFO_KNOWLEDGE', 'Knowledge Base', 'Workforce knowledge and guidance.', '/wfo/knowledge', 'wfo.knowledge', 20),
  ('WFO_PEOPLE', 'WFO_PROFILE', 'My Profile', 'Personal workforce profile.', '/wfo/profile', 'wfo.profile', 30);

-- Identity must be unambiguous before any writes. Codes are not assumed to be
-- globally unique: every interface below is addressed by WFO application +
-- resolved module id + interface code.
do $$
declare v_count integer; v_conflicts text;
begin
  select count(*) into v_count from admin.application where application_code = 'WFO';
  if v_count > 1 then raise exception 'Found % WFO applications; identity is ambiguous. Nothing was changed.', v_count; end if;

  select string_agg(format('%s/%s', ai.interface_code, coalesce(m.module_code, '<unresolved>')), ', ')
    into v_conflicts
  from admin.application_interface ai
  join admin.application app on app.application_id = ai.application_id and app.application_code = 'WFO'
  left join admin.application_module m on m.module_id = ai.module_id
  join tmp_wfo_interface wanted on wanted.interface_code = ai.interface_code
  where m.module_code is distinct from wanted.module_code;
  if v_conflicts is not null then raise exception 'WFO interface(s) exist under an unexpected module: %. Nothing was changed.', v_conflicts; end if;
end $$;

insert into admin.application
  (parent_application_id, application_code, application_name, application_description, route, display_order, is_navigable, status)
select null, 'WFO', 'Workforce Ops', 'People, resourcing, timesheets and workforce operations.', '/wfo', 30, true, true
where not exists (select 1 from admin.application where application_code = 'WFO');

update admin.application
set application_name = 'Workforce Ops', application_description = 'People, resourcing, timesheets and workforce operations.',
    route = '/wfo', display_order = 30, is_navigable = true, status = true, updated_at = now()
where application_code = 'WFO';

insert into admin.application_module
  (application_id, module_code, module_name, module_description, parent_module_id, route, display_order, is_navigable, status)
select app.application_id, wanted.module_code, wanted.module_name, wanted.module_description, null, null, wanted.display_order, true, true
from tmp_wfo_module wanted join admin.application app on app.application_code = 'WFO'
where not exists (select 1 from admin.application_module existing where existing.application_id = app.application_id and existing.module_code = wanted.module_code);

update admin.application_module module
set module_name = wanted.module_name, module_description = wanted.module_description, display_order = wanted.display_order,
    is_navigable = true, status = true, updated_at = now()
from tmp_wfo_module wanted join admin.application app on app.application_code = 'WFO'
where module.application_id = app.application_id and module.module_code = wanted.module_code;

-- Each insertion activates the existing ADMIN auto-provision trigger. That is
-- intentionally the only automatic grant: no non-admin role is widened here.
insert into admin.application_interface
  (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description,
   interface_type, route, component_key, is_navigable, display_order, status)
select app.application_id, module.module_id, null, wanted.interface_code, wanted.interface_name, wanted.interface_description,
       'PAGE', wanted.route, wanted.component_key, true, wanted.display_order, true
from tmp_wfo_interface wanted
join admin.application app on app.application_code = 'WFO'
join admin.application_module module on module.application_id = app.application_id and module.module_code = wanted.module_code
where not exists (select 1 from admin.application_interface existing where existing.application_id = app.application_id and existing.module_id = module.module_id and existing.interface_code = wanted.interface_code);

update admin.application_interface ai
set interface_name = wanted.interface_name, interface_description = wanted.interface_description, interface_type = 'PAGE',
    route = wanted.route, component_key = wanted.component_key, is_navigable = true, display_order = wanted.display_order,
    parent_interface_id = null, status = true, updated_at = now()
from tmp_wfo_interface wanted
join admin.application app on app.application_code = 'WFO'
join admin.application_module module on module.application_id = app.application_id and module.module_code = wanted.module_code
where ai.application_id = app.application_id and ai.module_id = module.module_id and ai.interface_code = wanted.interface_code;

commit;
