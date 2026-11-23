-- TEMPLATE ONLY -- DO NOT RUN THIS FILE AS-IS.
--
-- MFIN currently has zero application_interface rows for application_id
-- resolved by application_code = 'MFIN' (confirmed via direct read: the MFIN
-- application and its Money In / Money Out / Administration / Chart of
-- Accounts modules all exist, but not one interface/screen has been
-- registered under any of them). This file is a ready-to-fill-in, idempotent
-- shape for registering the real MFIN screens once they are named and
-- approved -- it intentionally contains no invented screen names.
--
-- To use this file:
--   1. Replace every <PLACEHOLDER_...> below with a real, approved screen.
--   2. Delete this warning header and rename the file with a real timestamp
--      (e.g. 20260907090000_mfin_interfaces.sql) so it sorts after every
--      migration that exists at the time you apply it.
--   3. Apply it the same way as every other migration in this project (paste
--      into the Supabase SQL editor for the confirmed admin project,
--      or `psql -f`), and write its paired rollback file first.
--
-- Do not apply this file with placeholder values -- it will create interfaces
-- named "PLACEHOLDER" that show up in the real navigation.

begin;

-- Repeat this VALUES row once per approved screen. code/name/description are
-- the only three things that should ever change per screen; the join below
-- resolves application_id/module_id dynamically by code, exactly like every
-- other interface registration in this project (never a hardcoded id).
insert into admin.application_interface
  (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description, status)
select app.application_id, mod.module_id, null, v.code, v.name, v.description, true
from admin.application app
join admin.application_module mod
  on mod.application_id = app.application_id and mod.module_code = v.module_code
cross join (values
  -- ('MIN_<PLACEHOLDER_SCREEN_CODE>', '<Placeholder Screen Name>', '<one-line description>', 'MIN00001'),
  -- ('MOUT_<PLACEHOLDER_SCREEN_CODE>', '<Placeholder Screen Name>', '<one-line description>', 'MOUT00001'),
  -- ('COA_<PLACEHOLDER_SCREEN_CODE>', '<Placeholder Screen Name>', '<one-line description>', 'COA'),
  ('__PLACEHOLDER_DO_NOT_APPLY__', '__PLACEHOLDER__', '__PLACEHOLDER__', '__PLACEHOLDER__')
) as v(code, name, description, module_code)
where app.application_code = 'MFIN'
  and not exists (
    select 1 from admin.application_interface ai where ai.interface_code = v.code
  );

-- Grants Finance Admin (role_code = 'FINADMIN') READ on every newly-registered
-- MFIN interface above. Adjust the privilege_code per screen if a given
-- screen needs CREATE/UPDATE/DELETE too -- do not default to FULL_ACCESS
-- without an explicit decision per screen.
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r
join admin.application_interface ai on ai.interface_code like '__PLACEHOLDER%'
join admin.privilege p on p.privilege_code = 'READ'
where r.role_code = 'FINADMIN'
  and not exists (
    select 1 from admin.role_interface_privilege rip
    where rip.role_id = r.role_id and rip.interface_id = ai.interface_id and rip.privilege_id = p.privilege_id
  );

commit;
