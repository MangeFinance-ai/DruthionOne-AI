-- Reverses only the WFO navigation rows registered by the matching migration.
-- The WFO application itself is removed only after its interfaces, modules, and
-- their dependent grants/assignments are gone.
begin;

do $$ declare v_count integer; begin
  select count(*) into v_count from admin.application where application_code = 'WFO';
  if v_count > 1 then raise exception 'Found % WFO applications; refusing ambiguous rollback.', v_count; end if;
end $$;

create temporary table tmp_wfo_interfaces on commit drop as
select ai.interface_id
from admin.application_interface ai
join admin.application app on app.application_id = ai.application_id
where app.application_code = 'WFO'
  and ai.interface_code in ('WFO_DASHBOARD','WFO_TIMESHEETS','WFO_LEAVE','WFO_TASKS','WFO_RESOURCES','WFO_REQUIREMENTS','WFO_PROJECTS','WFO_ONBOARDING','WFO_KNOWLEDGE','WFO_PROFILE');

delete from admin.user_role where interface_id in (select interface_id from tmp_wfo_interfaces);
delete from admin.role_interface_privilege where interface_id in (select interface_id from tmp_wfo_interfaces);
delete from admin.application_interface where interface_id in (select interface_id from tmp_wfo_interfaces);

delete from admin.application_module module
using admin.application app
where module.application_id = app.application_id and app.application_code = 'WFO'
  and module.module_code in ('WFO_OPERATIONS','WFO_DELIVERY','WFO_PEOPLE');

delete from admin.application where application_code = 'WFO'
  and not exists (select 1 from admin.application_module module where module.application_id = application.application_id);

commit;
