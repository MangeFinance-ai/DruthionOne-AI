-- Druthion One -- STAGE 5d of the admin.app_user decommissioning: the APP_USERS interface now lands on the Employees directory. (docs/APP-USER-DECOMMISSION-PLAN.md)
--
-- The interface row (and every role grant on it) is UNCHANGED -- access to the screen is still decided by the same grants. Only the route stored for it moves from the retired
-- "/admin/app-users" pages to "/admin/employees". Nothing is granted, widened or created here.
begin;
update admin.application_interface
   set route = '/admin/employees'
 where interface_code = 'APP_USERS' and route = '/admin/app-users';
commit;
notify pgrst, 'reload schema';
