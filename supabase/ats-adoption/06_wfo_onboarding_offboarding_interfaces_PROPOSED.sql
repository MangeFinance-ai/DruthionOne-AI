-- PROPOSED -- NOT APPLIED. Splits the single combined "Onboarding & Offboarding" interface into
-- two, per the owner's decision (2026-10-18): separate top-level nav items under People, each its
-- own route, so each can be tracked and clicked into independently instead of toggling a shared
-- page's direction. Lives outside supabase/migrations/ on purpose so nothing auto-applies it. On
-- approval it is promoted to a timestamped migration with its rollback in
-- supabase/ats-adoption/rollbacks/.
--
-- 1. Adds WFO_HR_ONBOARDING (/wfo/people/onboarding) and WFO_HR_OFFBOARDING
--    (/wfo/people/offboarding) to admin.application_interface -- same application_id (5), module_id
--    (11, People) and interface_type ('PAGE') as the row they replace, component_key left as the
--    existing shared host 'wfo.onboarding' so nothing is wired to a missing component the moment
--    this applies. The frontend change that follows maps both new interface_codes to the (now
--    direction-fixed) board component through wfo-component-registry.ts's WFO_INTERFACE_SCREENS map
--    -- the same mechanism WFO_HR_LIFECYCLE already uses, never a new component_key value.
-- 2. Sets WFO_HR_LIFECYCLE (interface_id 68) status = false. Soft-retire, not delete: the row, its
--    route and its existing admin.role_interface_privilege grants are untouched and recoverable:
--    migrations are forward-only (CLAUDE.md rule 6) and this never deletes a role/grant row
--    (docs/wfo-specs/WFO-RULES.md: "Never change roles, grants..."). The preflight checks the row
--    is still the live header name/route before touching it.
-- 3. Does NOT touch admin.role_interface_privilege. The two new rows start with no role can see
--    them -- granting WFO_HR_ONBOARDING / WFO_HR_OFFBOARDING to whichever roles held
--    WFO_HR_LIFECYCLE is a manual step for the owner, same caveat as every earlier interface change
--    here.
-- 4. Records itself in supabase_migrations.schema_migrations as 20261018110000 inside the same
--    transaction. Its copy in
--    supabase/migrations/20261018110000_wfo_onboarding_offboarding_interfaces.sql is identical.

begin;

do $preflight$
begin
  if not exists (
    select 1 from admin.application_interface
    where interface_id = 68 and interface_code = 'WFO_HR_LIFECYCLE'
      and route = '/wfo/people/lifecycle' and status = true
  ) then
    raise exception 'WFO_HR_LIFECYCLE (interface_id 68) is not in the expected live state. Nothing was changed.';
  end if;
  if exists (select 1 from admin.application_interface where interface_code in ('WFO_HR_ONBOARDING', 'WFO_HR_OFFBOARDING')) then
    raise exception 'WFO_HR_ONBOARDING or WFO_HR_OFFBOARDING already exists. Nothing was changed.';
  end if;
end $preflight$;

INSERT INTO admin.application_interface
  (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description,
   status, interface_type, route, component_key, is_navigable, display_order)
VALUES
  (5, 11, NULL, 'WFO_HR_ONBOARDING', 'Onboarding', 'People currently onboarding and their task boards.',
   true, 'PAGE', '/wfo/people/onboarding', 'wfo.onboarding', true, 30),
  (5, 11, NULL, 'WFO_HR_OFFBOARDING', 'Offboarding', 'People currently offboarding and their task boards.',
   true, 'PAGE', '/wfo/people/offboarding', 'wfo.onboarding', true, 31);

UPDATE admin.application_interface
SET status = false, updated_at = now()
WHERE interface_id = 68 AND interface_code = 'WFO_HR_LIFECYCLE';

do $postcheck$
begin
  if (select count(*) from admin.application_interface
      where interface_code in ('WFO_HR_ONBOARDING', 'WFO_HR_OFFBOARDING') and status = true) <> 2 then
    raise exception 'Postcondition failed: the two new interface rows are not both active.';
  end if;
  if (select status from admin.application_interface where interface_id = 68) <> false then
    raise exception 'Postcondition failed: WFO_HR_LIFECYCLE was not retired.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name)
values ('20261018110000', 'wfo_onboarding_offboarding_interfaces');

commit;

-- ── Read-only verify script (run after applying) ──────────────────────────────
-- select interface_id, interface_code, interface_name, route, status, display_order
-- from admin.application_interface
-- where interface_code in ('WFO_HR_LIFECYCLE','WFO_HR_ONBOARDING','WFO_HR_OFFBOARDING')
-- order by interface_code;
--
-- Manual step for the owner, outside this script (role grants are off limits here):
-- for every role that currently holds WFO_HR_LIFECYCLE in admin.role_interface_privilege,
-- add the same privilege rows for WFO_HR_ONBOARDING and WFO_HR_OFFBOARDING, e.g.:
-- select role_id, privilege_code from admin.role_interface_privilege
-- where interface_id = 68;
