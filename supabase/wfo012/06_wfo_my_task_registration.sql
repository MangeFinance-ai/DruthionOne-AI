-- WFO-012 / 06 -- Minimal early registration of WFO_MY_TASK (My Tasks) under My Workspace (WFO_SELF).
-- NOT APPLIED. User-run. Independent of 01-05 (can run before or after them).
-- Does NOT grant any privilege. Full registry reconciliation stays in Phase 5.
--
-- Verified live (read-only, 2026-10-01):
--   * admin.application_module has NO unique constraint on (application_id, module_code) and
--     admin.application_interface has NO unique constraint on (application_id, interface_code).
--     Uniqueness is therefore asserted here, and the script refuses to run on duplicates.
--   * WFO application_id 5; WFO_SELF 'My Workspace' module_id 19 (created by 20260930110000).
--   * Columns: interface_code/interface_name varchar NOT NULL, module_id bigint NOT NULL,
--     route text (CHECK length <= 2000), component_key text, interface_type text, is_navigable bool,
--     display_order int, status bool.
--   * component_key 'wfo.coming-soon' is the existing registry key for registered-but-unbuilt WFO pages.
--     The real screen key is introduced with the screen in Phase 2+, not here (rule 5: component_key
--     resolves only through the frozen allowlist; an unknown key fails closed).
--
-- Behaviour: inserts the row if absent. If a WFO_MY_TASK row exists it must match exactly
-- (module WFO_SELF, PAGE, route /wfo/me/tasks, component key in the allowlisted set, navigable, active);
-- any mismatch raises and nothing changes. Existing IDs and codes are never rewritten.
begin;

do $$
declare
  v_app_id bigint; v_n int; v_mod_id bigint; v_row admin.application_interface;
begin
  select count(*), min(application_id) into v_n, v_app_id from admin.application where application_code = 'WFO';
  if v_n <> 1 then raise exception 'Expected exactly one WFO application, found %. Nothing changed.', v_n; end if;

  select count(*), min(module_id) into v_n, v_mod_id from admin.application_module
   where application_id = v_app_id and module_code = 'WFO_SELF';
  if v_n <> 1 then raise exception 'Expected exactly one WFO_SELF module, found %. Nothing changed.', v_n; end if;

  select count(*) into v_n from admin.application_interface where application_id = v_app_id and interface_code = 'WFO_MY_TASK';
  if v_n > 1 then raise exception 'Found % WFO_MY_TASK rows; resolve duplicates first. Nothing changed.', v_n; end if;
  if exists (select 1 from admin.application_interface where application_id = v_app_id and route = '/wfo/me/tasks'
             and interface_code <> 'WFO_MY_TASK') then
    raise exception 'Route /wfo/me/tasks is already used by another interface. Nothing changed.';
  end if;

  if v_n = 1 then
    select * into v_row from admin.application_interface where application_id = v_app_id and interface_code = 'WFO_MY_TASK';
    if v_row.module_id <> v_mod_id or v_row.interface_type is distinct from 'PAGE' or v_row.route is distinct from '/wfo/me/tasks'
       or coalesce(v_row.component_key, '') not in ('wfo.coming-soon', 'wfo.my-tasks')
       or v_row.parent_interface_id is not null or not v_row.is_navigable or not v_row.status then
      raise exception 'WFO_MY_TASK exists (interface_id %) with incompatible metadata: module %, type %, route %, key %, parent %, navigable %, status %. Nothing changed.',
        v_row.interface_id, v_row.module_id, v_row.interface_type, v_row.route, v_row.component_key,
        v_row.parent_interface_id, v_row.is_navigable, v_row.status;
    end if;
    raise notice 'WFO_MY_TASK already registered correctly (interface_id %). Nothing changed.', v_row.interface_id;
    return;
  end if;

  insert into admin.application_interface (application_id, module_id, parent_interface_id, interface_code, interface_name,
    interface_description, interface_type, route, component_key, is_navigable, display_order, status)
  values (v_app_id, v_mod_id, null, 'WFO_MY_TASK', 'My Tasks',
    'Employee lifecycle tasks and required document evidence upload.', 'PAGE', '/wfo/me/tasks', 'wfo.coming-soon', true, 20, true);
  raise notice 'WFO_MY_TASK registered under WFO_SELF (module_id %).', v_mod_id;
end $$;

commit;
