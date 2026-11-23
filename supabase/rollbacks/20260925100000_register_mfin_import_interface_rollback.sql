-- Rollback for 20260925100000_register_mfin_import_interface.sql
--
-- ⚠️ DEACTIVATES, DOES NOT DELETE.
--
--    An `application_interface` row is referenced by `role_interface_privilege`
--    and by anything that has ever recorded a grant against it. Deleting it
--    would either cascade those grants away or fail, and a re-registration would
--    then come back with a new interface_id that no existing grant names.
--    Setting `status = false` is what "this page is not available" means in this
--    schema: buildMfinNavigation drops it from the sidebar and the route guard
--    fails closed, while the history of who was granted what survives.
--
--    To remove it permanently, delete the grants first and the row second, by
--    hand, having decided that the audit trail is not wanted.

begin;

update admin.role_interface_privilege rip
set status = false
from admin.application_interface ai
where ai.interface_id = rip.interface_id
  and ai.interface_code = 'MFIN_ADM_IMPORT';

update admin.application_interface
set status = false, is_navigable = false
where interface_code = 'MFIN_ADM_IMPORT';

commit;
