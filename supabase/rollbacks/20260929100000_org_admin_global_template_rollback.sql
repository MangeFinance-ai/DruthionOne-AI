-- Rollback for 20260929100000_org_admin_global_template.sql
--
-- Removes the ORG_ADMIN template and the IMPERSONATION interface, and restores the ORG_ADMIN
-- code to role_id 2.
--
-- ⚠️ RUNNING THIS RE-BREAKS IMPERSONATION FOR EVERYONE. The IMPERSONATION interface row is what
--    makes fn_start_impersonation_session's grant check satisfiable at all; deleting it returns
--    the platform to refusing every impersonation attempt. Only run this if the template itself
--    needs backing out.
--
-- ⚠️ REFUSES TO RUN IF ANYONE HOLDS ORG_ADMIN. Deleting a role out from under live user_role
--    rows would strip access from real tenant administrators silently. Revoke the assignments
--    first, deliberately, then run this.

begin;

do $$
declare
  v_role_id bigint;
  v_holders integer;
begin
  select role_id into v_role_id from admin.role where role_code = 'ORG_ADMIN' and organization_id is null;
  if v_role_id is null then
    raise notice 'No global ORG_ADMIN template present -- nothing to remove.';
    return;
  end if;

  select count(*) into v_holders from admin.user_role where role_id = v_role_id;
  if v_holders > 0 then
    raise exception 'ORG_ADMIN (role_id %) has % user_role rows. Revoke them before rolling back.', v_role_id, v_holders;
  end if;

  delete from admin.role_interface_privilege where role_id = v_role_id;
  delete from admin.role_application where role_id = v_role_id;
  delete from admin.organization_role where role_id = v_role_id;
  delete from admin.role where role_id = v_role_id;
end $$;

-- The IMPERSONATION interface, and any grant naming it (PLATFORM_ADMINISTRATOR or a tenant role may have
-- been granted it after 20260929100000 ran).
delete from admin.role_interface_privilege rip
using admin.application_interface ai
where ai.interface_id = rip.interface_id and ai.interface_code = 'IMPERSONATION';

delete from admin.user_role ur
using admin.application_interface ai
where ai.interface_id = ur.interface_id and ai.interface_code = 'IMPERSONATION';

delete from admin.application_interface where interface_code = 'IMPERSONATION';

-- Restore the name on role 2. Its grants and user_role rows were never touched going forward,
-- so nothing else needs undoing.
update admin.role
set role_code = 'ORG_ADMIN',
    role_name = 'Organization Admin',
    role_description = null,
    updated_at = now()
where role_id = 2 and role_code = 'PLATFORM_ADMINISTRATOR';

commit;

notify pgrst, 'reload schema';
