-- ROLLBACK for 82g_wfo_my_bank_grants_REVIEW.sql: removes the EMPLOYEE CREATE, UPDATE and DELETE grants on WFO_MY_BANK (READ stays). Then press Role Permissions Save for Employee so the per-person rows follow.
begin;
delete from admin.role_interface_privilege x
 using admin.role r, admin.application_interface ai, admin.privilege p
 where x.role_id = r.role_id and r.role_code = 'EMPLOYEE'
   and x.interface_id = ai.interface_id and ai.interface_code = 'WFO_MY_BANK'
   and x.privilege_id = p.privilege_id and p.privilege_code in ('CREATE', 'UPDATE', 'DELETE');
commit;
