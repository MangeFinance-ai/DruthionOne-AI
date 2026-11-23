-- Druthion One -- register the five Access Control child interfaces the workspace page has
-- always required, and parent IMPERSONATION under it.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Reported live: Platform Root opens /admin/access-control and the page renders its header and
-- then "You don't have access to any Access Control section."
--
-- The outer ACCESS_CONTROL interface exists (interface_id 16), which is why the page renders at
-- all -- RequireInterface passes. But every TAB on that page is gated on a SEPARATE child
-- interface, and none of the five exists in this database:
--
--   ACCESS_ASSIGNMENTS        Assign Access (READ) / Remove Access (DELETE)
--   ACCESS_ROLE_PERMISSIONS   Role Permissions
--   ACCESS_USER_ASSIGNMENTS   User Assignments
--   ACCESS_EFFECTIVE_ACCESS   Preview Access
--   ACCESS_DATA_ACCESS        Data Access
--
-- src/features/access-control/pages/AccessControlPage.tsx builds its tab list by filtering on
-- hasPrivilege(<child code>, …); with no rows, the filter returns empty, `tab` resolves to null,
-- and the empty state is shown. Correctly -- it is failing closed on interfaces that do not exist.
--
-- ⚠️ THIS IS WHY PLATFORM ROOT'S BYPASS DID NOT HELP, AND THE REASON IS WORTH STATING. Root's
--    implicit authority comes from fn_effective_interface_privileges arm 3 and
--    fn_all_active_interfaces_as_grants, and BOTH are defined as "every ACTIVE INTERFACE of every
--    active application" -- they iterate admin.application_interface. An interface with no row is
--    not an interface Root is missing a grant for; it is an interface that does not exist, so
--    there is nothing to iterate. No amount of role or privilege fixing reaches this. The row is
--    the fix.
--
-- ============================================================================
-- WHY THE ORIGINAL MIGRATION DID NOT DO THIS, THOUGH IT WAS WRITTEN TO
-- ============================================================================
-- 20260906150000_access_control_workspace.sql creates exactly these five rows. Verified live:
--
--   * it is NOT in supabase_migrations.schema_migrations (never recorded as applied here), yet
--   * its FUNCTIONS and RLS POLICIES ARE live -- admin.fn_can_view_app_user, the app_user_select
--     policy and fn_assign_access all name ACCESS_ASSIGNMENTS / ACCESS_USER_ASSIGNMENTS today.
--
-- So the backend half of that migration reached this database through the schema reseed while
-- its DATA half did not. And re-running it as-is would fail: its DO block opens with
--
--     select privilege_id into strict v_full_access_privilege_id
--       from admin.privilege where privilege_code = 'FULL_ACCESS';
--
-- and admin.privilege on this database holds only CREATE(2), READ(3), UPDATE(4), DELETE(5).
-- There is no FULL_ACCESS row, so that STRICT select raises NO_DATA_FOUND and aborts the whole
-- block before the first interface is inserted.
--
-- ⚠️ THIS MIGRATION THEREFORE GRANTS EXPLICIT CRUD, NOT FULL_ACCESS, AND DOES NOT CREATE THE
--    MISSING PRIVILEGE. Inventing a FULL_ACCESS row to satisfy a lookup would introduce a
--    privilege this database has never had into every privilege picker, every role-permission
--    screen and fn_effective_interface_privileges' arm-2 expansion, to grant something explicit
--    CRUD already grants. The absent FULL_ACCESS privilege is real and is reported separately;
--    it is not repaired by sneaking it in here.
--
-- ⚠️ IDEMPOTENT, AND SAFE ALONGSIDE 20260906150000. Every insert is guarded by NOT EXISTS on the
--    interface_code, so if that migration is ever applied properly it will find these rows
--    present and skip them, exactly as its own `where not exists` clause intends.
--
-- Schema: admin. Reversible:
--   supabase/rollbacks/20260929100500_access_control_child_interfaces_rollback.sql

begin;

-- ============================================================================
-- PART 0 -- Preflight.
-- ============================================================================
do $$
begin
  if not exists (select 1 from admin.application_interface where interface_code = 'ACCESS_CONTROL' and status = true) then
    raise exception 'The parent ACCESS_CONTROL interface is missing or inactive. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application where application_id = 2 and application_code = 'ROOT' and status = true) then
    raise exception 'The ROOT application is missing or inactive. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_module where module_id = 2 and application_id = 2 and status = true) then
    raise exception 'The Administration module is missing or inactive. Nothing was changed.';
  end if;
  if (select count(*) from admin.privilege where privilege_code in ('CREATE','READ','UPDATE','DELETE') and status = true) <> 4 then
    raise exception 'CREATE/READ/UPDATE/DELETE are not all present and active. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 1 -- The five child interfaces.
-- ============================================================================
-- Names and descriptions are taken verbatim from 20260906150000 so the two definitions cannot
-- drift. is_navigable = false: these are tabs inside the Access Control workspace, not sidebar
-- destinations -- AdminLayout already drops child interfaces that own no path.
insert into admin.application_interface
  (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description, status, is_navigable, route, display_order)
select 2, 2,
       (select interface_id from admin.application_interface where interface_code = 'ACCESS_CONTROL'),
       v.code, v.name, v.description, true, false, null, v.ord
from (values
  ('ACCESS_ASSIGNMENTS', 'Assign Access', 'Guided bulk workflow: assign one role to one or more app users across one or more organizations.', 121),
  ('ACCESS_ROLE_PERMISSIONS', 'Role Permissions', 'Configure what a role grants -- affects every user currently assigned that role, in every organization.', 122),
  ('ACCESS_USER_ASSIGNMENTS', 'User Assignments', 'Per-user view of organization/role assignments, with Scan Access diagnostics and deep links to Role Permissions and Preview Access.', 123),
  ('ACCESS_EFFECTIVE_ACCESS', 'Preview Access', 'Read-only, persisted User -> Organization -> Roles -> Applications -> Modules -> Interfaces -> Actions view.', 124),
  ('ACCESS_DATA_ACCESS', 'Data Access', 'Read-only status page for per-table RLS/enforcement state. Never claims Active/Enforced without a verified policy.', 125)
) as v(code, name, description, ord)
where not exists (
  select 1 from admin.application_interface ai where ai.interface_code = v.code
);

-- ============================================================================
-- PART 2 -- Parent IMPERSONATION under Access Control.
-- ============================================================================
-- 20260906150000 does exactly this, for the same reason: Impersonation belongs to the Access
-- Control family. 20260929100000 created the row without a parent because that migration's job
-- was to make the interface exist at all; this is where it takes its place in the tree.
update admin.application_interface
set parent_interface_id = (select interface_id from admin.application_interface where interface_code = 'ACCESS_CONTROL'),
    updated_at = now()
where interface_code = 'IMPERSONATION'
  and parent_interface_id is distinct from (select interface_id from admin.application_interface where interface_code = 'ACCESS_CONTROL');

-- ============================================================================
-- PART 3 -- ORG_ADMIN's grants on the new children.
-- ============================================================================
-- ⚠️ WITHOUT THIS, ORG_ADMIN's ACCESS_CONTROL GRANT MEANS NOTHING. 20260929100000 gave the
--    template CREATE/READ/UPDATE on ACCESS_CONTROL, which opens the page -- and the page's tabs
--    are gated on these children, so a tenant administrator would land on the same empty state
--    Platform Root just hit. Platform Root needs no rows here (arm 3 covers it once the
--    interfaces exist); ORG_ADMIN does.
--
-- ⚠️ ACCESS_ASSIGNMENTS ALSO GETS DELETE, AND IT IS THE ONLY CHILD THAT DOES. "Remove Access" is
--    the DELETE action on that same interface (see AccessControlPage's TABS table). An
--    administrator who can grant a role and cannot revoke it is not an administrator -- access
--    would only ever accrete. The other four children are read/configure surfaces where DELETE
--    has no tab behind it, so granting it would widen the role for nothing.
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r
join (values
  ('ACCESS_ASSIGNMENTS',      'CREATE'), ('ACCESS_ASSIGNMENTS',      'READ'), ('ACCESS_ASSIGNMENTS',      'UPDATE'), ('ACCESS_ASSIGNMENTS', 'DELETE'),
  ('ACCESS_ROLE_PERMISSIONS', 'CREATE'), ('ACCESS_ROLE_PERMISSIONS', 'READ'), ('ACCESS_ROLE_PERMISSIONS', 'UPDATE'),
  ('ACCESS_USER_ASSIGNMENTS', 'CREATE'), ('ACCESS_USER_ASSIGNMENTS', 'READ'), ('ACCESS_USER_ASSIGNMENTS', 'UPDATE'),
  ('ACCESS_EFFECTIVE_ACCESS', 'READ'),
  ('ACCESS_DATA_ACCESS',      'READ')
) as want(interface_code, privilege_code) on true
join admin.application_interface ai on ai.interface_code = want.interface_code and ai.status = true
join admin.privilege p on p.privilege_code = want.privilege_code and p.status = true
where r.role_code = 'ORG_ADMIN' and r.organization_id is null
  and not exists (
    select 1 from admin.role_interface_privilege rip
    where rip.role_id = r.role_id and rip.interface_id = ai.interface_id and rip.privilege_id = p.privilege_id
  );

-- ============================================================================
-- PART 4 -- Closing assertions.
-- ============================================================================
do $$
declare
  v_missing text;
  v_parent bigint;
  v_org_admin bigint;
  v_grants integer;
begin
  select string_agg(c, ', ') into v_missing
  from unnest(array['ACCESS_ASSIGNMENTS','ACCESS_ROLE_PERMISSIONS','ACCESS_USER_ASSIGNMENTS','ACCESS_EFFECTIVE_ACCESS','ACCESS_DATA_ACCESS']) as c
  where not exists (select 1 from admin.application_interface where interface_code = c and status = true);
  if v_missing is not null then
    raise exception 'POST-CONDITION FAILED: these child interfaces are still missing: %', v_missing;
  end if;

  select interface_id into v_parent from admin.application_interface where interface_code = 'ACCESS_CONTROL';
  if exists (
    select 1 from admin.application_interface
    where interface_code in ('ACCESS_ASSIGNMENTS','ACCESS_ROLE_PERMISSIONS','ACCESS_USER_ASSIGNMENTS','ACCESS_EFFECTIVE_ACCESS','ACCESS_DATA_ACCESS','IMPERSONATION')
      and parent_interface_id is distinct from v_parent
  ) then
    raise exception 'POST-CONDITION FAILED: an Access Control child is not parented to ACCESS_CONTROL.';
  end if;

  select role_id into v_org_admin from admin.role where role_code = 'ORG_ADMIN' and organization_id is null;
  if v_org_admin is not null then
    select count(*) into v_grants
    from admin.role_interface_privilege rip
    join admin.application_interface ai on ai.interface_id = rip.interface_id
    where rip.role_id = v_org_admin and rip.status and rip.effect = 'ALLOW'
      and ai.interface_code in ('ACCESS_ASSIGNMENTS','ACCESS_ROLE_PERMISSIONS','ACCESS_USER_ASSIGNMENTS','ACCESS_EFFECTIVE_ACCESS','ACCESS_DATA_ACCESS');
    if v_grants <> 12 then
      raise exception 'POST-CONDITION FAILED: ORG_ADMIN carries % of the 12 expected child grants.', v_grants;
    end if;
  end if;

  raise notice 'Access Control children registered and parented. Platform Root gains all six tabs through fn_effective_interface_privileges arm 3; ORG_ADMIN through 12 explicit grants.';
end $$;

commit;

notify pgrst, 'reload schema';
