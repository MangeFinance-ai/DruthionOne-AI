-- ROLLBACK for 60g (a REVIEW file, not a migration). Removes the HRADMIN READ row and the four explicit MFIN_ADMIN rows (READ, CREATE, UPDATE, APPROVE) on MFIN_PAYROLL_STATUTORY.
-- MFIN_ADMIN's FULL_ACCESS, PUBLISH, DOWNLOAD, IMPORT and EXPORT rows are not touched. If MFIN_ADMIN held READ, CREATE or UPDATE there BEFORE 60g (the SNAPSHOT shows it: it listed only the five above) they are gone with this.
-- Then save the role grants in the app.
begin;
delete from admin.role_interface_privilege rip using admin.role r, admin.application_interface ai, admin.privilege p
 where rip.role_id = r.role_id and rip.interface_id = ai.interface_id and rip.privilege_id = p.privilege_id and ai.interface_code = 'MFIN_PAYROLL_STATUTORY'
   and ((r.role_code = 'MFIN_ADMIN' and p.privilege_code in ('READ', 'CREATE', 'UPDATE', 'APPROVE')) or (r.role_code = 'HRADMIN' and p.privilege_code = 'READ'));
commit;
