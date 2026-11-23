-- Rollback for mfin_p2_05_new_role_interface_grants_PROPOSED.sql
begin;

delete from admin.role_interface_privilege rip
using admin.role r
where r.role_id = rip.role_id
  and r.role_code in ('ACCOUNTANT','CONTROLLER','OWNER','AUDITOR');

notify pgrst, 'reload schema';

commit;
