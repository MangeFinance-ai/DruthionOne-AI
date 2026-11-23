-- Rollback for 20261007214000_app_users_interface_route.sql: restore the stored route. (The retired pages are not restored by the database -- only the route string.)
begin;
update admin.application_interface
   set route = '/admin/app-users'
 where interface_code = 'APP_USERS' and route = '/admin/employees';
commit;
notify pgrst, 'reload schema';
