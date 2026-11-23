-- Druthion One -- the reusable ORG_ADMIN template, and the IMPERSONATION interface it needs.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Audited live against ftvphmlllttgtpmmgzvp. Two facts drive everything below.
--
-- 1. THE ROLE NAMED ORG_ADMIN TODAY IS NOT A TEMPLATE. role_id 2 was renamed from
--    PLATFORM_OPS_FULL_ACCESS to ORG_ADMIN by hand, but it is organization-owned
--    (organization_id = 2, DRUTHI-ROOT) and carries ~91 live admin.user_role rows granting
--    admin@druthion.com full CRUD across every MFIN, Workforce Ops and Dhruti.ai interface.
--    It holds ZERO grants on APP_USERS, ACCESS_CONTROL, ORGANIZATIONS or USER_ROLES -- none of
--    the five interfaces a tenant administrator actually needs.
--
--    ⚠️ SO "COMPLETING IT IN PLACE" WAS THE ONE THING NOT TO DO. NULLing its organization_id
--       would turn a Platform-Operations operational role into a global template that hands
--       every tenant administrator full finance and workforce access the moment their
--       organization enables it. Stripping its 91 grants instead would revoke Platform Root's
--       own explicit MFIN/WFO entitlement -- the exact grant
--       20260928100000_switch_application_explicit_grant.sql exists to honour.
--
--    This migration therefore RENAMES role 2 to PLATFORM_ADMINISTRATOR -- a name that describes
--    what it actually is, Platform Root's operational override role -- and creates ORG_ADMIN as a
--    genuinely new, genuinely global row. admin.role.role_code carries a UNIQUE index, so the
--    rename is not cosmetic: it is what frees the name for the template.
--
-- 2. THE IMPERSONATION INTERFACE DOES NOT EXIST. The entire impersonation feature is already
--    built and wired (fn_start_impersonation_session / fn_impersonation_scope /
--    fn_end_impersonation_session in this schema; ImpersonationContext, the banner, the picker
--    page and two entry points in src/). Every one of them gates on the IMPERSONATION interface,
--    and admin.application_interface has no such row -- so fn_start_impersonation_session's
--    grant check is unsatisfiable and impersonation is universally refused. One missing row is
--    the whole outage.
--
-- ⚠️ application_id IS 2 (ROOT), NOT NULL, AND THAT IS DELIBERATE. admin.role.application_id is
--    NOT NULL, so a literally-NULL value is not available without altering a core RBAC column.
--    It would also be meaningless: all five interfaces below belong to the ROOT application. The
--    property that makes a role a reusable template here is organization_id IS NULL -- which is
--    exactly the shape the only other global role, ADMIN (role_id 1), already has.
--
-- Schema: admin. Reversible:
--   supabase/rollbacks/20260929100000_org_admin_global_template_rollback.sql

begin;

-- ============================================================================
-- PART 0 -- Preflight. Everything this migration names must already be true.
-- ============================================================================
do $$
begin
  if not exists (select 1 from admin.application where application_id = 2 and application_code = 'ROOT' and status = true) then
    raise exception 'The ROOT application (application_id 2) is missing or inactive. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_module where module_id = 2 and application_id = 2 and status = true) then
    raise exception 'The Administration module (module_id 2) is missing or inactive. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.role where role_id = 2) then
    raise exception 'role_id 2 does not exist -- this database is not the one that was audited. Nothing was changed.';
  end if;
  -- The five privilege codes this migration grants.
  if (select count(*) from admin.privilege where privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE') and status = true) <> 4 then
    raise exception 'The CREATE/READ/UPDATE/DELETE privileges are not all present and active. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 1 -- Register IMPERSONATION as a real interface.
-- ============================================================================
-- ⚠️ is_navigable = false, route = NULL. Impersonation is not a destination in the sidebar; it
--    is reached from an App User's profile and from the Access Control preview tab, both of
--    which already gate on hasInterface('IMPERSONATION'). It is modelled on COUNTRIES/STATES/
--    CITIES: a genuine authorization boundary that owns no menu entry. The picker page keeps
--    working at /admin/impersonation because App.tsx routes it directly and
--    RequireInterface code="IMPERSONATION" is what authorizes it.
insert into admin.application_interface
  (application_id, module_id, interface_code, interface_name, interface_description, status, is_navigable, route, display_order)
select 2, 2, 'IMPERSONATION', 'Impersonation',
       'Authority to act as another app user for support and diagnosis. Every session is recorded in app_audit.impersonation_audit.',
       true, false, null, 160
where not exists (select 1 from admin.application_interface where interface_code = 'IMPERSONATION');

-- ============================================================================
-- PART 2 -- Free the ORG_ADMIN name. role 2 becomes PLATFORM_ADMINISTRATOR, unchanged otherwise.
-- ============================================================================
-- Only the name moves. organization_id, application_id, every role_interface_privilege row and
-- every user_role row stay exactly as they are -- Platform Root's explicit MFIN/Workforce Ops
-- entitlement is untouched by this migration.
update admin.role
set role_code = 'PLATFORM_ADMINISTRATOR',
    role_name = 'Platform Administrator',
    role_description = 'Platform Root''s operational override role: full CRUD across the MFIN, Workforce Ops and Dhruti.ai interfaces, held at Druthion Platform Operations. Organization-owned, NOT a template -- see ORG_ADMIN for the reusable tenant-administrator role.',
    updated_at = now()
where role_id = 2 and role_code = 'ORG_ADMIN';

-- ============================================================================
-- PART 3 -- The ORG_ADMIN template itself.
-- ============================================================================
insert into admin.role (role_code, role_name, role_description, organization_id, application_id, status)
select 'ORG_ADMIN', 'Organization Admin',
       'Reusable tenant-administrator template. organization_id IS NULL so it is never cloned per tenant -- an organization opts in through admin.organization_role, and holders are assigned through admin.fn_assign_access.',
       null, 2, true
where not exists (select 1 from admin.role where role_code = 'ORG_ADMIN');

-- The application this role carries, so fn_assign_access's role_application join and
-- fn_switch_application's ordinary path both resolve.
insert into admin.role_application (role_id, application_id, status)
select r.role_id, 2, true
from admin.role r
where r.role_code = 'ORG_ADMIN'
  and not exists (
    select 1 from admin.role_application ra where ra.role_id = r.role_id and ra.application_id = 2
  );

-- ============================================================================
-- PART 4 -- The grant set. Exactly the five interfaces, exactly the stated privileges.
-- ============================================================================
-- ⚠️ ORGANIZATIONS, ACCESS_CONTROL, USER_ROLES and IMPERSONATION get CREATE/READ/UPDATE and
--    NOT DELETE. A tenant administrator provisions and adjusts; destroying an organization, an
--    access assignment or an audit-bearing capability is not theirs. APP_USERS carries DELETE
--    because retiring a user is ordinary tenant administration.
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r
join (values
  ('APP_USERS',      'CREATE'), ('APP_USERS',      'READ'), ('APP_USERS',      'UPDATE'), ('APP_USERS', 'DELETE'),
  ('ACCESS_CONTROL', 'CREATE'), ('ACCESS_CONTROL', 'READ'), ('ACCESS_CONTROL', 'UPDATE'),
  ('ORGANIZATIONS',  'CREATE'), ('ORGANIZATIONS',  'READ'), ('ORGANIZATIONS',  'UPDATE'),
  ('USER_ROLES',     'CREATE'), ('USER_ROLES',     'READ'), ('USER_ROLES',     'UPDATE'),
  ('IMPERSONATION',  'CREATE'), ('IMPERSONATION',  'READ'), ('IMPERSONATION',  'UPDATE')
) as want(interface_code, privilege_code) on true
join admin.application_interface ai on ai.interface_code = want.interface_code and ai.status = true
join admin.privilege p on p.privilege_code = want.privilege_code and p.status = true
where r.role_code = 'ORG_ADMIN'
  and not exists (
    select 1 from admin.role_interface_privilege rip
    where rip.role_id = r.role_id and rip.interface_id = ai.interface_id and rip.privilege_id = p.privilege_id
  );

-- ============================================================================
-- PART 5 -- Closing assertions.
-- ============================================================================
do $$
declare
  v_role_id bigint;
  v_grants integer;
begin
  if not exists (select 1 from admin.application_interface where interface_code = 'IMPERSONATION' and status = true) then
    raise exception 'POST-CONDITION FAILED: the IMPERSONATION interface was not registered.';
  end if;

  if exists (select 1 from admin.role where role_id = 2 and role_code = 'ORG_ADMIN') then
    raise exception 'POST-CONDITION FAILED: role_id 2 still holds the ORG_ADMIN code.';
  end if;

  select role_id into v_role_id from admin.role where role_code = 'ORG_ADMIN';
  if v_role_id is null then
    raise exception 'POST-CONDITION FAILED: the ORG_ADMIN template was not created.';
  end if;
  if v_role_id = 2 then
    raise exception 'POST-CONDITION FAILED: ORG_ADMIN resolved to role_id 2 -- the rename did not take.';
  end if;

  -- ⚠️ THE TEMPLATE PROPERTY, ASSERTED. A per-tenant clone would carry an organization_id.
  if (select organization_id from admin.role where role_id = v_role_id) is not null then
    raise exception 'POST-CONDITION FAILED: ORG_ADMIN is organization-owned and is therefore not a template.';
  end if;

  select count(*) into v_grants
  from admin.role_interface_privilege rip
  join admin.application_interface ai on ai.interface_id = rip.interface_id
  where rip.role_id = v_role_id and rip.status = true and rip.effect = 'ALLOW'
    and ai.interface_code in ('APP_USERS', 'ACCESS_CONTROL', 'ORGANIZATIONS', 'USER_ROLES', 'IMPERSONATION');
  if v_grants <> 16 then
    raise exception 'POST-CONDITION FAILED: ORG_ADMIN carries % of the 16 required grants.', v_grants;
  end if;

  -- Platform Root's own entitlement must be exactly as it was.
  if not exists (select 1 from admin.role where role_id = 2 and role_code = 'PLATFORM_ADMINISTRATOR' and organization_id = 2) then
    raise exception 'POST-CONDITION FAILED: role 2 is not the organization-owned PLATFORM_ADMINISTRATOR role it must remain.';
  end if;

  raise notice 'ORG_ADMIN template created as role_id %, with 16 grants across 5 interfaces. role_id 2 renamed to PLATFORM_ADMINISTRATOR, grants untouched.', v_role_id;
end $$;

commit;

notify pgrst, 'reload schema';
