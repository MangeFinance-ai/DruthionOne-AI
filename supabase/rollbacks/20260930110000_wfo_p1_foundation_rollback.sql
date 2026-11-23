-- Rollback for 20260930110000_wfo_p1_foundation.sql
--
-- ⚠️ RESTORES THE OLD INTERFACE CODES/ROUTES, NOT JUST DROPS NEW ONES. Departments/Jobs/Skills
--    and My Profile were RENAMED in place (same interface_id), not inserted fresh -- rolling back
--    means putting the old code/name/module/route back, or every existing grant silently points
--    at a WFO_CFG_DEPARTMENT that no longer exists. Newly inserted TAB/GROUP interfaces and the
--    two new tables are dropped outright since nothing depended on them before this migration.
--
-- ⚠️ DOES NOT DROP wfo_employee_personal's trigger FUNCTION (fn_wfo_employee_personal_stamp_audit)
--    -- that function pre-dated this migration and this migration did not create it.

begin;

set local check_function_bodies = off;

-- PART 13 -- functions
revoke all on function wfo.fn_eligible_app_users_for_employee(text) from authenticated;
drop function if exists wfo.fn_eligible_app_users_for_employee(text);
revoke all on function wfo.fn_update_my_profile_photo(text, timestamptz) from authenticated;
drop function if exists wfo.fn_update_my_profile_photo(text, timestamptz);

-- PART 12 -- storage
drop policy if exists "employee manages own documents" on storage.objects;
drop policy if exists "employee manages own profile photo" on storage.objects;
delete from storage.objects where bucket_id in ('employee-profile-images', 'employee-documents');
delete from storage.buckets where id in ('employee-profile-images', 'employee-documents');

-- PART 11 -- grants added for the new TAB interfaces (deleted with the interfaces below anyway,
-- but explicit for clarity/order).
delete from admin.role_interface_privilege rip
using admin.application_interface ai
where ai.interface_id = rip.interface_id
  and ai.interface_code in ('WFO_MY_PERSONAL', 'WFO_MY_CONTACT', 'WFO_MY_SKILL', 'WFO_MY_CERTIFICATION', 'WFO_MY_RESUME');

-- PART 10 -- metadata: restore reused rows, drop inserted rows.
update admin.application_interface
set interface_code = 'WFO_PROFILE', interface_name = 'Profile', module_id = 11, route = '/wfo/profile',
    interface_type = 'PAGE', is_navigable = true, display_order = null, component_key = 'wfo.profile', updated_at = now()
where interface_code = 'WFO_MY_PROFILE';

update admin.application_interface
set interface_code = 'WFO_DEPARTMENTS', interface_name = 'Departments', module_id = 11, parent_interface_id = null,
    route = null, interface_type = null, is_navigable = false, display_order = null, component_key = null, updated_at = now()
where interface_code = 'WFO_CFG_DEPARTMENT';

update admin.application_interface
set interface_code = 'WFO_JOBS', interface_name = 'Jobs', module_id = 11, parent_interface_id = null,
    route = null, interface_type = null, is_navigable = false, display_order = null, component_key = null, updated_at = now()
where interface_code = 'WFO_CFG_JOB';

update admin.application_interface
set interface_code = 'WFO_SKILLS', interface_name = 'Skills', module_id = 11, parent_interface_id = null,
    route = null, interface_type = null, is_navigable = false, display_order = null, component_key = null, updated_at = now()
where interface_code = 'WFO_CFG_SKILL';

delete from admin.application_interface where interface_code in
  ('WFO_MY_PERSONAL', 'WFO_MY_CONTACT', 'WFO_MY_SKILL', 'WFO_MY_CERTIFICATION', 'WFO_MY_RESUME', 'WFO_CFG_GRP_ORG', 'WFO_CFG_GRP_TALENT');

delete from admin.application_module where module_code = 'WFO_SELF';

update admin.application_module set module_name = 'HR Administration', display_order = 5, updated_at = now() where module_id = 18;

-- PART 9 -- RLS: restore the pre-migration policies exactly.
drop policy if exists wfo_employee_profile_select on wfo.wfo_employee;
create policy wfo_employee_profile_select on wfo.wfo_employee
  for select
  using (
    app_user_id is not null and app_user_id = admin.fn_caller_user_id()
    and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_PROFILE']::text[], 'READ')
  );

drop policy if exists wfo_employee_address_self_select on wfo.wfo_employee_address;
create policy wfo_employee_address_self_select on wfo.wfo_employee_address
  for select
  using (
    admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_PROFILE']::text[], 'READ')
    and exists (select 1 from wfo.wfo_employee e where e.organization_id = wfo_employee_address.organization_id and e.employee_id = wfo_employee_address.employee_id and e.app_user_id is not null and e.app_user_id = admin.fn_caller_user_id())
  );

drop policy if exists wfo_employee_contact_self_select on wfo.wfo_employee_contact;
create policy wfo_employee_contact_self_select on wfo.wfo_employee_contact
  for select
  using (
    admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_PROFILE']::text[], 'READ')
    and exists (select 1 from wfo.wfo_employee e where e.organization_id = wfo_employee_contact.organization_id and e.employee_id = wfo_employee_contact.employee_id and e.app_user_id is not null and e.app_user_id = admin.fn_caller_user_id())
  );

drop policy if exists wfo_employee_document_delete on wfo.wfo_employee_document;
drop policy if exists wfo_employee_document_self_update on wfo.wfo_employee_document;
drop policy if exists wfo_employee_document_self_insert on wfo.wfo_employee_document;
drop policy if exists wfo_employee_document_select on wfo.wfo_employee_document;

drop policy if exists wfo_employee_certification_delete on wfo.wfo_employee_certification;
drop policy if exists wfo_employee_certification_self_update on wfo.wfo_employee_certification;
drop policy if exists wfo_employee_certification_self_insert on wfo.wfo_employee_certification;
drop policy if exists wfo_employee_certification_select on wfo.wfo_employee_certification;

drop policy if exists wfo_employee_skill_self_update on wfo.wfo_employee_skill;
drop policy if exists wfo_employee_skill_self_insert on wfo.wfo_employee_skill;
drop policy if exists wfo_employee_skill_self_select on wfo.wfo_employee_skill;

drop policy if exists wfo_employee_personal_delete on wfo.wfo_employee_personal;
drop policy if exists wfo_employee_personal_update on wfo.wfo_employee_personal;
drop policy if exists wfo_employee_personal_insert on wfo.wfo_employee_personal;
drop policy if exists wfo_employee_personal_select on wfo.wfo_employee_personal;

-- PART 8, 7, 6 -- drop the new tables (RLS drops with them).
drop table if exists wfo.wfo_employee_document;
drop function if exists wfo.fn_wfo_employee_document_stamp_audit();
drop table if exists wfo.wfo_employee_certification;
drop function if exists wfo.fn_wfo_employee_certification_stamp_audit();
drop table if exists wfo.wfo_employee_personal;

-- PART 5
alter table wfo.wfo_employee_skill
  drop column if exists is_verified,
  drop column if exists verified_by,
  drop column if exists verified_at;

-- PART 4
drop index if exists wfo.wfo_employee_one_current_per_org_user;
alter table wfo.wfo_employee
  drop constraint if exists wfo_employee_not_own_previous,
  drop constraint if exists wfo_employee_previous_fkey,
  drop column if exists previous_employee_id,
  drop column if exists profile_image_path,
  drop column if exists profile_image_updated_at;

-- PART 1 -- location columns only (uniqueness indexes pre-dated this migration and are untouched).
alter table wfo.wfo_department
  drop column if exists country_id,
  drop column if exists state_id,
  drop column if exists city_id,
  drop column if exists address_line1,
  drop column if exists address_line2,
  drop column if exists building_name,
  drop column if exists building_number,
  drop column if exists floor_number,
  drop column if exists suite_number,
  drop column if exists block_number,
  drop column if exists postal_code;

commit;

notify pgrst, 'reload schema';
