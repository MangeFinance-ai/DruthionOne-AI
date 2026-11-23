-- Druthion One -- RBAC audit root-cause fix: the ORG_ADMIN role template (role_id 13,
-- "Organization Admin", organization_id NULL -- a global template assignable per-organization
-- via user_role) was seeded with grants on 10 interfaces (ACCESS_ASSIGNMENTS, ACCESS_CONTROL,
-- ACCESS_DATA_ACCESS, ACCESS_EFFECTIVE_ACCESS, ACCESS_ROLE_PERMISSIONS, ACCESS_USER_ASSIGNMENTS,
-- APP_USERS, IMPERSONATION, ORGANIZATIONS, USER_ROLES) but never given ROLES,
-- ORGANIZATION_APPLICATIONS, LOCATIONS, THEMES, ORGANIZATION_THEME_SETTINGS, COUNTRIES, STATES
-- or CITIES -- confirmed live (role_interface_privilege has zero rows for role_id 13 on any of
-- these) before writing this migration, not assumed.
--
-- This is the verified root cause of "Organization Administrators currently cannot reliably
-- create roles" (admin.fn_can_create_role requires ROLES/CREATE for a non-Root actor, and both
-- creation paths -- the New Role page's RLS INSERT policy and
-- admin.fn_create_role_and_assign -- call that same function), and of the related "cannot
-- delegate an application" / "cannot create locations or themes" / "Unable to create state"
-- symptoms, all the same shape of defect.
--
-- No DELETE is granted on ROLES: the Design Lock's own instruction is "used roles should
-- normally be deactivated rather than physically deleted", and role_delete's RLS
-- (admin.fn_can_manage_role(role_id, 'DELETE')) is a separate, narrower check this migration
-- does not touch.
--
-- Schema: admin (metadata only -- no table, RLS or function change, only missing grant rows).
-- Reversible: supabase/rollbacks/20260930170000_org_admin_role_grant_gaps_rollback.sql

begin;

insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select 13, i.interface_id, p.privilege_id, 'ALLOW', true
from admin.application_interface i
cross join (select privilege_id, privilege_code from admin.privilege where privilege_code in ('CREATE', 'READ', 'UPDATE')) p
where i.interface_code = any(array['ROLES', 'ORGANIZATION_APPLICATIONS', 'LOCATIONS', 'THEMES', 'ORGANIZATION_THEME_SETTINGS', 'COUNTRIES', 'STATES', 'CITIES'])
  and not exists (
    select 1 from admin.role_interface_privilege rip
    where rip.role_id = 13 and rip.interface_id = i.interface_id and rip.privilege_id = p.privilege_id
  );

do $$
declare
  v_missing text;
begin
  select string_agg(i.interface_code, ', ') into v_missing
  from admin.application_interface i
  where i.interface_code = any(array['ROLES', 'ORGANIZATION_APPLICATIONS', 'LOCATIONS', 'THEMES', 'ORGANIZATION_THEME_SETTINGS', 'COUNTRIES', 'STATES', 'CITIES'])
    and not exists (
      select 1 from admin.role_interface_privilege rip
      join admin.privilege p on p.privilege_id = rip.privilege_id
      where rip.role_id = 13 and rip.interface_id = i.interface_id and p.privilege_code = 'CREATE'
    );
  if v_missing is not null then
    raise exception 'POST-CONDITION FAILED: ORG_ADMIN still missing CREATE on: %', v_missing;
  end if;
end $$;

commit;

notify pgrst, 'reload schema';
