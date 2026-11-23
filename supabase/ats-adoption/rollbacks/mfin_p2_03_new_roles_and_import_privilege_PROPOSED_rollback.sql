-- Rollback for mfin_p2_03_new_roles_and_import_privilege_PROPOSED.sql
--
-- Safe only if mfin_p2_04 (the interface-grant matrix) has NOT been applied
-- yet, and no user_role row references any of these four roles. The DELETEs
-- below refuse (via the preflight) if either is true, rather than silently
-- orphaning a grant or a user assignment.
begin;

do $$
declare v_grant_count int; v_assignment_count int;
begin
  select count(*) into v_grant_count from admin.role_interface_privilege rip
  join admin.role r on r.role_id = rip.role_id
  where r.role_code in ('ACCOUNTANT', 'CONTROLLER', 'OWNER', 'AUDITOR');
  if v_grant_count > 0 then
    raise exception 'These roles already have % interface-privilege grant(s). Roll back mfin_p2_04 first.', v_grant_count;
  end if;

  select count(*) into v_assignment_count from admin.user_role ur
  join admin.role r on r.role_id = ur.role_id
  where r.role_code in ('ACCOUNTANT', 'CONTROLLER', 'OWNER', 'AUDITOR');
  if v_assignment_count > 0 then
    raise exception '% user(s) are already assigned one of these roles. Reassign or remove those first.', v_assignment_count;
  end if;
end $$;

delete from admin.role where role_code in ('ACCOUNTANT', 'CONTROLLER', 'OWNER', 'AUDITOR');
delete from admin.privilege where privilege_code = 'IMPORT';

notify pgrst, 'reload schema';

commit;
