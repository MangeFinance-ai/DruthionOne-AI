-- Rollback for 20261007195000_wfo_admin_template_completion.sql: removes exactly the grant rows and holder rows it logged.
begin;
delete from admin.user_role where user_role_id::text in (select row_id from admin.identity_cutover_log where migration = '20261007195000' and kind = 'user_role' and action = 'INSERTED');
delete from admin.role_interface_privilege where role_interface_privilege_id::text in (select row_id from admin.identity_cutover_log where migration = '20261007195000' and kind = 'role_interface_privilege' and action = 'INSERTED');
delete from admin.identity_cutover_log where migration = '20261007195000';
commit;
