-- Druthion One -- day-zero platform baseline seed.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Every tracked migration in this repository, starting with
-- 20260904120000_add_impersonation_and_privilege_matrix.sql, assumes a platform that already has
-- a privilege catalog (FULL_ACCESS, CREATE/READ/UPDATE/DELETE), a ROOT application with an ADMIN
-- module and its core interfaces, and a global ADMIN role. None of that seed data exists as a
-- migration anywhere in this repository's tracked history -- it was created once, by hand, when
-- the original admin database was first stood up, and never captured. A database that
-- only ever runs this repo's migrations therefore has nowhere to start from.
--
-- This migration is that missing starting point, using the SAME application/module/interface
-- codes the real, later migrations already reference (verified by reading them, not guessed) --
-- so if the full tracked migration history is ever replayed on top of this seed, every one of
-- those migrations' own `where not exists (...)` guards sees its target already present and
-- skips it, rather than creating a duplicate. This migration does not attempt to replicate every
-- module and interface those later migrations eventually add (dozens per application) -- only
-- enough of ROOT, MFIN and WFO's real top-level shape for a fresh platform to sign up an
-- organization against and see a working, navigable result.
--
-- Schema: admin. Idempotent (every insert is `where not exists`). Reversible:
--   supabase/rollbacks/20260901000000_day_zero_platform_baseline_seed_rollback.sql
--
-- NOT APPLIED to any live project by the assistant that wrote it, except the disposable
-- ftvphmlllttgtpmmgzvp test project this session used for its own verification.

begin;

-- ============================================================================
-- PART 1 -- Privilege catalog.
-- ============================================================================
insert into admin.privilege (privilege_code, privilege_name, privilege_description, status)
select v.code, v.name, v.description, true
from (values
  ('FULL_ACCESS', 'Full Access', 'Shorthand for CREATE, READ, UPDATE and DELETE combined.'),
  ('CREATE', 'Create', 'Grants the ability to create (INSERT) new records for the interface.'),
  ('READ',   'Read',   'Grants the ability to view (SELECT) records for the interface.'),
  ('UPDATE', 'Update', 'Grants the ability to modify (UPDATE) existing records for the interface.'),
  ('DELETE', 'Delete', 'Grants the ability to remove (DELETE) records for the interface.')
) as v(code, name, description)
where not exists (select 1 from admin.privilege p where p.privilege_code = v.code);

-- ============================================================================
-- PART 2 -- Applications: ROOT (Administration), MFIN, WFO.
-- ============================================================================
insert into admin.application (application_code, application_name, route, status)
select v.code, v.name, v.route, true
from (values ('ROOT', 'Administration', '/admin'), ('MFIN', 'MFIN', '/mfin'), ('WFO', 'Workforce Operations', '/wfo')) as v(code, name, route)
where not exists (select 1 from admin.application a where a.application_code = v.code);

-- ============================================================================
-- PART 3 -- Modules. Codes match 20260906150000_access_control_workspace.sql (ADMIN),
-- 20260912100000_register_full_mfin_navigation.sql (MFIN_*), and
-- 20260916142000_register_workforce_ops_navigation.sql (WFO_*).
-- ============================================================================
insert into admin.application_module (application_id, module_code, module_name, display_order, is_navigable, status)
select app.application_id, v.code, v.name, v.display_order, true, true
from (values
  ('ROOT', 'ADMIN', 'Administration', 1),
  ('MFIN', 'MFIN_DASHBOARD', 'Dashboard', 1),
  ('MFIN', 'MFIN_MONEY_IN', 'Money In', 2),
  ('MFIN', 'MFIN_MONEY_OUT', 'Money Out', 3),
  ('MFIN', 'MFIN_ACCOUNTING', 'Accounting', 4),
  ('MFIN', 'MFIN_REPORTING', 'Reporting', 5),
  ('MFIN', 'MFIN_ADMIN', 'Administration', 6),
  ('WFO', 'WFO_DASHBOARD', 'Dashboard', 1),
  ('WFO', 'WFO_PEOPLE', 'People', 2),
  ('WFO', 'WFO_PROJECTS', 'Projects', 3),
  ('WFO', 'WFO_OPERATIONS', 'Operations', 4)
) as v(app_code, code, name, display_order)
join admin.application app on app.application_code = v.app_code
where not exists (
  select 1 from admin.application_module m where m.application_id = app.application_id and m.module_code = v.code
);

-- ============================================================================
-- PART 4 -- One representative, real interface per module -- enough for the
-- Administration shell and a demo organization to actually navigate into
-- something, not a full replica of the eventual real module trees.
-- ============================================================================
insert into admin.application_interface (application_id, module_id, interface_code, interface_name, interface_description, status)
select app.application_id, mod.module_id, v.interface_code, v.interface_name, v.interface_description, true
from (values
  ('ROOT', 'ADMIN', 'ORGANIZATIONS', 'Organizations', 'Manage organizations.'),
  ('ROOT', 'ADMIN', 'APP_USERS', 'App Users', 'Manage platform users.'),
  ('ROOT', 'ADMIN', 'APPLICATIONS', 'Applications', 'Manage the application catalog.'),
  ('ROOT', 'ADMIN', 'APPLICATION_MODULES', 'Application Modules', 'Manage application modules.'),
  ('ROOT', 'ADMIN', 'APPLICATION_INTERFACES', 'Application Interfaces', 'Manage application interfaces.'),
  ('ROOT', 'ADMIN', 'ROLES', 'Roles', 'Manage roles.'),
  ('ROOT', 'ADMIN', 'PRIVILEGES', 'Privileges', 'Manage the privilege catalog.'),
  ('ROOT', 'ADMIN', 'ROLE_INTERFACES', 'Application Grants', 'Manage role-to-interface grants.'),
  ('ROOT', 'ADMIN', 'USER_ROLES', 'User Roles', 'Manage user role assignments.'),
  ('ROOT', 'ADMIN', 'ACCESS_CONTROL', 'Access Control', 'Access Control workspace.'),
  ('ROOT', 'ADMIN', 'ORGANIZATION_APPLICATIONS', 'Organization Applications', 'Provision applications to organizations.'),
  ('MFIN', 'MFIN_DASHBOARD', 'MFIN_DASHBOARD', 'Dashboard', 'MFIN dashboard.'),
  ('MFIN', 'MFIN_MONEY_IN', 'MFIN_MI_CUSTOMER', 'Customers', 'Customer master data.'),
  ('MFIN', 'MFIN_MONEY_OUT', 'MFIN_MO_VENDOR', 'Vendors', 'Vendor master data.'),
  ('MFIN', 'MFIN_ACCOUNTING', 'MFIN_ACC_LEDGER', 'General Ledger', 'General ledger.'),
  ('MFIN', 'MFIN_REPORTING', 'MFIN_RPT_AR', 'AR Report', 'Accounts receivable report.'),
  ('MFIN', 'MFIN_ADMIN', 'MFIN_ADM_ENTITY', 'Legal Entities', 'MFIN legal entity configuration.'),
  ('WFO', 'WFO_DASHBOARD', 'WFO_DASHBOARD', 'Dashboard', 'WFO dashboard.'),
  ('WFO', 'WFO_PEOPLE', 'WFO_PEOPLE', 'People', 'People directory.'),
  ('WFO', 'WFO_PROJECTS', 'WFO_PROJECTS', 'Projects', 'Project directory.'),
  ('WFO', 'WFO_OPERATIONS', 'WFO_OPERATIONS', 'Operations', 'Operations overview.')
) as v(app_code, module_code, interface_code, interface_name, interface_description)
join admin.application app on app.application_code = v.app_code
join admin.application_module mod on mod.application_id = app.application_id and mod.module_code = v.module_code
where not exists (
  select 1 from admin.application_interface ai where ai.application_id = app.application_id and ai.interface_code = v.interface_code
);

-- ============================================================================
-- PART 5 -- The global ADMIN role, with FULL_ACCESS on every interface seeded
-- above -- matches the shape 20260904120000's own IMPERSONATION grant uses.
--
-- role.application_id is NOT NULL live but is not created or documented by any migration in
-- this repository -- confirmed by reading information_schema directly, not assumed. ADMIN's
-- grants already span every application via role_interface_privilege (which carries no
-- application_id of its own), so this column reads as "the application this role's admin screen
-- considers it to belong to" rather than a hard restriction on what it may be granted -- ROOT,
-- since ADMIN is fundamentally a platform/administration role.
-- ============================================================================
insert into admin.role (role_code, role_name, role_description, application_id, status)
select 'ADMIN', 'System Administrator', 'Platform-wide administrator.', app.application_id, true
from admin.application app
where app.application_code = 'ROOT'
  and not exists (select 1 from admin.role r where r.role_code = 'ADMIN');

insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r
cross join admin.application_interface ai
join admin.privilege p on p.privilege_code = 'FULL_ACCESS'
where r.role_code = 'ADMIN'
  and not exists (
    select 1 from admin.role_interface_privilege rip
    where rip.role_id = r.role_id and rip.interface_id = ai.interface_id and rip.privilege_id = p.privilege_id
  );

-- ============================================================================
-- PART 6 -- One country/state/city row. LookupField (Country/State/City on both
-- OrganizationForm and OrganizationSetupPage) has nothing to offer without at least one, and no
-- migration in this repository seeds these tables -- they are ordinarily populated once by an
-- administrator via the Locations screen.
-- ============================================================================
insert into admin.country (country_code, country_name, status)
select 'US', 'United States', true where not exists (select 1 from admin.country where country_code = 'US');

insert into admin.state (country_id, state_code, state_name, status)
select c.country_id, 'NY', 'New York', true from admin.country c where c.country_code = 'US'
  and not exists (select 1 from admin.state s where s.country_id = c.country_id and s.state_code = 'NY');

insert into admin.city (state_id, city_code, city_name, status)
select s.state_id, 'NYC', 'New York City', true from admin.state s where s.state_code = 'NY'
  and not exists (select 1 from admin.city ci where ci.state_id = s.state_id and ci.city_code = 'NYC');

commit;

notify pgrst, 'reload schema';
