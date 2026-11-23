-- Rollback for mfin_p5_01_bank_transfer_PROPOSED.sql
begin;

delete from admin.role_interface_privilege rip
using admin.application_interface ai
where ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_ACC_TRANSFER';

delete from admin.application_interface where interface_code = 'MFIN_ACC_TRANSFER';

drop function if exists mfin.fn_mfin_create_bank_transfer(jsonb);

notify pgrst, 'reload schema';

commit;
