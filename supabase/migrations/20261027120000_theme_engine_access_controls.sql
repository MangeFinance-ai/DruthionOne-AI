-- Unified theme engine, part 3 of 3: access controls. Policies, triggers and one CHECK; creates no table.
--
-- WHY: a read-only audit of the live DruthionOne catalog (2026-10-27) found the System Administrator tier of
-- 20260916000000 absent -- admin.themes had only the three organization policies (select / insert / update) and
-- admin.organization_theme_settings the same. That left:
--   * no System Administrator write path to the built-in presets (the Themes screen's saveSystemTheme would be refused),
--   * nothing but "no DELETE policy" standing between an API caller and the system presets, and no guard on the
--     columns that identify a system row (is_system, organization_id, theme_code) -- the default-theme resolver finds
--     DTS_CORE_BLACK_DARK by theme_code, so that code must be immutable,
--   * anon holding SELECT grants on both tables (no policy admits it, so no rows -- but a grant that is not needed).
-- This migration does not touch the organization policies or 20260916000000's objects (it uses its own policy names, so
-- applying 20260916000000 later only adds an equivalent policy: permissive policies are OR'ed).
--
-- Organization isolation is unchanged and is what the existing policies already enforce: an organization reads the
-- system presets plus its own rows (themes_select), writes only its own non-system rows (themes_insert / themes_update),
-- and reads and writes only its own assignments, only to a system theme or one of its own (org_theme_settings_*).
--
-- Reversible: supabase/rollbacks/20261027120000_theme_engine_access_controls_rollback.sql
-- Verified by: supabase/verification/theme_engine_verify.sql (checks 13-17).

begin;

do $$
begin
  if to_regprocedure('admin.fn_is_confirmed_administrator()') is null then
    raise exception 'fn_is_confirmed_administrator() is missing -- apply 20260906150000 first.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'themes' and column_name = 'style_variant') then
    raise exception 'Apply 20261027100000_theme_engine_columns.sql first.';
  end if;
end $$;

-- ============================================================================
-- 1. A system row and an organization row are the two kinds of theme; nothing in between.
--    (Live: 2 system rows with organization_id null, 1 organization row -- already consistent.)
-- ============================================================================
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'themes_system_scope_check' and conrelid = 'admin.themes'::regclass) then
    alter table admin.themes add constraint themes_system_scope_check check (is_system = (organization_id is null));
  end if;
end $$;

-- ============================================================================
-- 2. System Administrator tier (any organization; creates and edits the system presets). Additive.
--    DELETE is deliberately not granted by a policy: a system theme can never be deleted through the API (section 3),
--    and an organization theme is retired by deactivating it (is_active), exactly as today.
-- ============================================================================
drop policy if exists themes_sysadmin_select on admin.themes;
create policy themes_sysadmin_select on admin.themes
  for select to authenticated using (admin.fn_is_confirmed_administrator());

drop policy if exists themes_sysadmin_insert on admin.themes;
create policy themes_sysadmin_insert on admin.themes
  for insert to authenticated with check (admin.fn_is_confirmed_administrator());

drop policy if exists themes_sysadmin_update on admin.themes;
create policy themes_sysadmin_update on admin.themes
  for update to authenticated
  using (admin.fn_is_confirmed_administrator())
  with check (admin.fn_is_confirmed_administrator());

drop policy if exists org_theme_settings_sysadmin_select on admin.organization_theme_settings;
create policy org_theme_settings_sysadmin_select on admin.organization_theme_settings
  for select to authenticated using (admin.fn_is_confirmed_administrator());

drop policy if exists org_theme_settings_sysadmin_insert on admin.organization_theme_settings;
create policy org_theme_settings_sysadmin_insert on admin.organization_theme_settings
  for insert to authenticated with check (admin.fn_is_confirmed_administrator());

drop policy if exists org_theme_settings_sysadmin_update on admin.organization_theme_settings;
create policy org_theme_settings_sysadmin_update on admin.organization_theme_settings
  for update to authenticated
  using (admin.fn_is_confirmed_administrator())
  with check (admin.fn_is_confirmed_administrator());

-- ============================================================================
-- 3. System rows are protected from the API, whoever the caller is (including a System Administrator):
--      * a system theme cannot be deleted;
--      * is_system, organization_id and theme_code cannot be changed on any row (a system row cannot be re-owned or
--        renamed -- the default resolver keys on its code; an organization row cannot be promoted to a system row).
--    Only the API roles are constrained: migrations and the SQL Editor run as postgres and can still maintain
--    system rows deliberately. SECURITY INVOKER on purpose, so current_user is the caller's role.
-- ============================================================================
create or replace function admin.fn_guard_system_themes()
returns trigger
language plpgsql
set search_path = admin, pg_temp
as $$
begin
  if current_user not in ('authenticated', 'anon', 'service_role') then
    return coalesce(new, old);
  end if;
  if tg_op = 'DELETE' then
    if old.is_system then
      raise exception 'System theme % cannot be deleted.', old.theme_code using errcode = '23514';
    end if;
    return old;
  end if;
  if new.is_system is distinct from old.is_system
     or new.organization_id is distinct from old.organization_id
     or new.theme_code is distinct from old.theme_code then
    raise exception 'A theme''s scope (is_system, organization_id) and code cannot be changed.' using errcode = '23514';
  end if;
  return new;
end;
$$;
revoke all on function admin.fn_guard_system_themes() from public, anon, authenticated;

drop trigger if exists trg_guard_system_themes on admin.themes;
create trigger trg_guard_system_themes
  before update or delete on admin.themes
  for each row execute function admin.fn_guard_system_themes();

-- ============================================================================
-- 4. anon needs no access to either table (no policy admits it; the grant only widens the attack surface).
-- ============================================================================
revoke all on admin.themes from anon;
revoke all on admin.organization_theme_settings from anon;

do $$
begin
  if to_regprocedure('admin.fn_guard_system_themes()') is null then
    raise exception 'fn_guard_system_themes() failed to create.';
  end if;
end $$;

commit;
