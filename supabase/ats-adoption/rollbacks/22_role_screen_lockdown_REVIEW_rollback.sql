-- Rollback for 22. The forward file prints the exact reversal (second result set, column rollback_sql) as literal
-- (role_id, interface_id, privilege_id) values. Paste that statement here, inside this transaction, and run it.
-- Fallback if you did not save it: re-enable every row on the four screens for the legacy roles below (ADMIN is not touched by file 22)
-- (this also re-enables any row that was already off before file 22; check first).
begin;
-- <paste rollback_sql here>
-- Fallback:
-- update admin.role_interface_privilege rip set status = true
-- from admin.role r, admin.application_interface ai
-- where r.role_id = rip.role_id and ai.interface_id = rip.interface_id
--   and ai.interface_code in ('USER_ROLES','ACCESS_ASSIGNMENTS','ACCESS_USER_ASSIGNMENTS','ACCESS_ROLE_PERMISSIONS')
--   and r.role_code in ('CREATE001', 'ROLL001', 'READ01');
notify pgrst, 'reload schema';
commit;
