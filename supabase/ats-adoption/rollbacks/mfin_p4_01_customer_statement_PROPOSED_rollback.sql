-- Rollback for mfin_p4_01_customer_statement_PROPOSED.sql
begin;

delete from admin.role_interface_privilege rip
using admin.application_interface ai
where ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_MI_STATEMENT';

delete from admin.application_interface where interface_code = 'MFIN_MI_STATEMENT';

drop function if exists mfin.fn_mfin_customer_statement(uuid, date, date);

notify pgrst, 'reload schema';

commit;
