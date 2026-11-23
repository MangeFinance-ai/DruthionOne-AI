-- Rollback for mfin_p3_01_register_setup_interface_PROPOSED.sql
begin;

delete from admin.role_interface_privilege rip
using admin.application_interface ai
where ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_ADM_SETUP';

delete from admin.application_interface where interface_code = 'MFIN_ADM_SETUP';

notify pgrst, 'reload schema';

commit;
