-- Rollback for 17 (PAYROLL_ADMIN only). Deletes ONLY PAYROLL_ADMIN's grants on Monthly Payroll, its organization_role rows, its
-- role_application rows and the role itself. Refuses while anyone holds the role (remove the assignments in the app first). Touches no other role.
begin;
do $g$
begin
  if exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id where r.role_code = 'PAYROLL_ADMIN') then
    raise exception 'PAYROLL_ADMIN still has holders; remove the assignments in the app first.';
  end if;
end $g$;
delete from admin.role_interface_privilege
 where role_id in (select role_id from admin.role where role_code = 'PAYROLL_ADMIN');
delete from admin.organization_role where role_id in (select role_id from admin.role where role_code = 'PAYROLL_ADMIN');
delete from admin.role_application where role_id in (select role_id from admin.role where role_code = 'PAYROLL_ADMIN');
delete from admin.role where role_code = 'PAYROLL_ADMIN';
notify pgrst, 'reload schema';
commit;
