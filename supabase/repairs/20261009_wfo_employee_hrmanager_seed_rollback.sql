-- Rollback: removes exactly the rows the seed added (the forward preconditions guarantee they did not exist before).
begin;
delete from admin.role_interface_privilege rip using admin.role r where r.role_id = rip.role_id and r.role_code = 'HRMANAGER' and r.organization_id is null;
delete from admin.organization_role o using admin.role r where r.role_id = o.role_id and r.role_code in ('EMPLOYEE', 'HRMANAGER') and r.organization_id is null;
delete from admin.role_application ra using admin.role r where r.role_id = ra.role_id and r.role_code in ('EMPLOYEE', 'HRMANAGER') and r.organization_id is null;
notify pgrst, 'reload schema';
commit;
