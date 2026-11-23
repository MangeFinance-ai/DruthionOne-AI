-- Platform-wide Themes administration: registers the THEMES interface (the
-- "Themes" table under /admin/themes), adds the three theme-specific
-- privileges, grants the System Administrator (role_code = 'ADMIN' --
-- role_name 'System Administrator', per 20260909020000's own header, never
-- identified by display name in policy or app code) full cross-organization
-- access, and extends RLS on the tables 20260915000000 created so a System
-- Administrator can see and manage every organization's themes, not just
-- their own.
--
-- Deliberately does NOT touch the self-service Appearance page
-- (ORGANIZATION_THEME_SETTINGS, /admin/appearance) or its policies -- that
-- stays exactly as 20260915000000 left it, for an organization admin to
-- theme their own org without System Administrator access. THEMES is a
-- separate, additional grant of authority, not a replacement.
--
-- Idempotent. Reversible:
--   supabase/rollbacks/20260916000000_themes_admin_interface_rollback.sql

begin;

do $$
begin
  if to_regprocedure('admin.fn_is_confirmed_administrator()') is null then
    raise exception 'fn_is_confirmed_administrator() is missing -- apply 20260906150000 first.';
  end if;
  if to_regclass('admin.themes') is null then
    raise exception 'admin.themes is missing -- apply 20260915000000 first.';
  end if;
end $$;

-- ============================================================================
-- 1. Three theme-specific privileges. FULL_ACCESS expands only to
--    CREATE/READ/UPDATE/DELETE (fn_effective_interface_privileges,
--    20260904120000) -- it does NOT expand to these, so PART 3 grants them to
--    ADMIN explicitly. That is the "system administrator gets these
--    automatically" mechanism this schema actually has; there is no
--    privilege-hierarchy column anywhere in this catalog to hang a new
--    parent/child expansion off of, and adding one would change how every
--    other interface's FULL_ACCESS resolves. RLS below authorizes the
--    system-tier operations these privileges name via
--    fn_is_confirmed_administrator() directly, which is the codebase's
--    existing "holds the ADMIN role, any organization" primitive
--    (PART 2 of 20260906150000) -- these three rows exist so the intent is
--    recorded in the privilege catalog, not because a policy branches on them.
-- ============================================================================
insert into admin.privilege (privilege_code, privilege_name, privilege_description, status)
select v.code, v.name, v.description, true
from (values
  ('ASSIGN_THEME', 'Assign Theme', 'Grants the ability to set an organization''s active theme.'),
  ('ACTIVATE_THEME', 'Activate Theme', 'Grants the ability to activate or deactivate a theme.'),
  ('MANAGE_SYSTEM_THEMES', 'Manage System Themes', 'Grants the ability to create or edit the built-in system theme presets.')
) as v(code, name, description)
where not exists (select 1 from admin.privilege p where p.privilege_code = v.code);

-- ============================================================================
-- 2. Register THEMES under Administration, immediately after Application
--    Interfaces (50) and before App Users (60) -- no Platform
--    Configuration/Appearance GROUP interface exists to nest it under
--    (ORGANIZATION_THEME_SETTINGS is itself a standalone PAGE, not a group),
--    so per the fallback instruction this is a direct Administration item.
-- ============================================================================
do $$
declare
  v_application_id bigint;
  v_module_id bigint;
begin
  select application_id into v_application_id
  from admin.application where application_code = 'ROOT' and status = true;

  select module_id into v_module_id
  from admin.application_module
  where application_id = v_application_id and module_code = 'ADMIN' and status = true;

  insert into admin.application_interface
    (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description,
     interface_type, route, component_key, is_navigable, display_order, status)
  select v_application_id, v_module_id, null, 'THEMES', 'Themes',
         'Manage system and organization appearance themes.', 'PAGE', '/admin/themes',
         'admin.themes', true, 55, true
  where not exists (
    select 1 from admin.application_interface
    where application_id = v_application_id and module_id = v_module_id and interface_code = 'THEMES'
  );

  update admin.application_interface
  set parent_interface_id = null, interface_name = 'Themes',
      interface_description = 'Manage system and organization appearance themes.', interface_type = 'PAGE',
      route = '/admin/themes', component_key = 'admin.themes', is_navigable = true, display_order = 55, status = true
  where application_id = v_application_id and module_id = v_module_id and interface_code = 'THEMES';
end $$;

-- ============================================================================
-- 3. Grant the System Administrator role FULL_ACCESS (-> CREATE/READ/UPDATE/
--    DELETE) plus the three custom privileges on THEMES, found by role_code,
--    never by role_name.
-- ============================================================================
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r
join admin.application_interface ai on ai.interface_code = 'THEMES'
cross join admin.privilege p
where r.role_code = 'ADMIN' and r.status = true
  and p.privilege_code in ('FULL_ACCESS', 'ASSIGN_THEME', 'ACTIVATE_THEME', 'MANAGE_SYSTEM_THEMES')
  and not exists (
    select 1 from admin.role_interface_privilege rip
    where rip.role_id = r.role_id and rip.interface_id = ai.interface_id and rip.privilege_id = p.privilege_id
  );

-- ============================================================================
-- 4. RLS. ADDITIVE ONLY -- every policy 20260915000000 created stays exactly
--    as it was (an organization admin's own-org rights, and any member's
--    read of their org's active theme, are untouched). These add the
--    System-Administrator tier: every organization, including creating and
--    editing system presets (organization_id null), which no existing
--    policy permitted. Postgres OR's multiple permissive policies for the
--    same command together, so this can only widen access, never narrow it.
-- ============================================================================
grant delete on admin.themes to authenticated;

drop policy if exists themes_admin_select on admin.themes;
create policy themes_admin_select on admin.themes
  for select to authenticated
  using (admin.fn_is_confirmed_administrator());

drop policy if exists themes_admin_insert on admin.themes;
create policy themes_admin_insert on admin.themes
  for insert to authenticated
  with check (admin.fn_is_confirmed_administrator());

drop policy if exists themes_admin_update on admin.themes;
create policy themes_admin_update on admin.themes
  for update to authenticated
  using (admin.fn_is_confirmed_administrator())
  with check (admin.fn_is_confirmed_administrator());

-- Delete: System Administrator only. Two safeguards are enforced below this
-- policy, not by it, so they apply no matter which policy admitted the row:
--   1. Theme A (THEME_A_TEAL_NIGHT) can never be deleted -- it is the
--      hardcoded application fallback (THEME_A_FALLBACK_COLORS in the
--      frontend), not a flag this schema tracks per-row.
--   2. A theme referenced by any organization_theme_settings row cannot be
--      deleted -- already guaranteed by that table's plain foreign key
--      (no ON DELETE clause = RESTRICT), not reimplemented here.
drop policy if exists themes_admin_delete on admin.themes;
create policy themes_admin_delete on admin.themes
  for delete to authenticated
  using (admin.fn_is_confirmed_administrator());

create or replace function admin.fn_protect_fallback_theme()
returns trigger
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
begin
  if old.theme_code = 'THEME_A_TEAL_NIGHT' then
    raise exception 'Theme A (%) is the required application fallback and cannot be deleted.', old.theme_code
      using errcode = '23514';
  end if;
  return old;
end;
$$;
revoke all on function admin.fn_protect_fallback_theme() from public, anon, authenticated;

drop trigger if exists trg_protect_fallback_theme on admin.themes;
create trigger trg_protect_fallback_theme
  before delete on admin.themes
  for each row execute function admin.fn_protect_fallback_theme();

-- organization_theme_settings: a System Administrator may assign any theme
-- to any organization (the existing org-scoped policies from 20260915000000
-- already cover an org admin assigning within their own organization).
drop policy if exists org_theme_settings_admin_select on admin.organization_theme_settings;
create policy org_theme_settings_admin_select on admin.organization_theme_settings
  for select to authenticated
  using (admin.fn_is_confirmed_administrator());

drop policy if exists org_theme_settings_admin_insert on admin.organization_theme_settings;
create policy org_theme_settings_admin_insert on admin.organization_theme_settings
  for insert to authenticated
  with check (admin.fn_is_confirmed_administrator());

drop policy if exists org_theme_settings_admin_update on admin.organization_theme_settings;
create policy org_theme_settings_admin_update on admin.organization_theme_settings
  for update to authenticated
  using (admin.fn_is_confirmed_administrator())
  with check (admin.fn_is_confirmed_administrator());

do $$
begin
  if to_regprocedure('admin.fn_protect_fallback_theme()') is null then
    raise exception 'fn_protect_fallback_theme() failed to create.';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'THEMES') then
    raise exception 'THEMES interface failed to register.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
