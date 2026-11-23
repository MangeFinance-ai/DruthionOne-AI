-- Organization-level, database-driven theme system: two built-in dark presets
-- (Theme A -- Teal Night, Theme B -- Cobalt Night) plus per-organization custom
-- themes, with the currently-applied theme tracked per organization.
--
-- Follows the RLS-on-plain-tables pattern from 20260911133000/20260913100000
-- (grant the table to `authenticated`, put all authorization in RLS via
-- fn_has_interface_privilege_in_org) rather than a wrapper RPC -- the pattern
-- 20260913190000 flagged as broken for fn_save_organization_application.
--
-- Idempotent. Reversible:
--   supabase/rollbacks/20260915000000_organization_theme_system_rollback.sql

begin;

do $$
begin
  if to_regprocedure('admin.fn_caller_organization_id()') is null then
    raise exception 'fn_caller_organization_id() is missing -- apply 20260910100000 first.';
  end if;
  if to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null then
    raise exception 'fn_has_interface_privilege_in_org(...) is missing -- apply 20260906150000 first.';
  end if;
end $$;

-- ============================================================================
-- 1. Hex color domain, reused by all fifteen semantic color columns.
-- ============================================================================
do $$
begin
  if not exists (
    select 1 from pg_type t join pg_namespace n on n.oid = t.typnamespace
    where t.typname = 'hex_color' and n.nspname = 'admin'
  ) then
    create domain admin.hex_color as text
      check (value ~ '^#[0-9A-Fa-f]{6}$');
  end if;
end $$;

-- ============================================================================
-- 2. themes -- two system presets (organization_id null) plus organization-
--    owned custom themes. is_system is derived, not independently settable:
--    a row is a system preset iff it has no owning organization.
-- ============================================================================
create table if not exists admin.themes (
  theme_id           uuid primary key default gen_random_uuid(),
  organization_id    bigint references admin.organization(organization_id),
  theme_code         text not null,
  theme_name         text not null,
  description        text,
  theme_mode         text not null default 'dark' check (theme_mode in ('dark', 'light')),
  sidebar_background admin.hex_color not null,
  sidebar_hover      admin.hex_color not null,
  sidebar_selected   admin.hex_color not null,
  page_background    admin.hex_color not null,
  surface_background admin.hex_color not null,
  elevated_surface   admin.hex_color not null,
  table_header       admin.hex_color not null,
  border_color       admin.hex_color not null,
  primary_color      admin.hex_color not null,
  primary_hover      admin.hex_color not null,
  primary_active     admin.hex_color not null,
  focus_ring         admin.hex_color not null,
  text_primary       admin.hex_color not null,
  text_secondary     admin.hex_color not null,
  danger_color       admin.hex_color not null,
  is_system          boolean not null default false,
  is_active          boolean not null default true,
  created_by         bigint references admin.app_user(user_id),
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now(),
  constraint themes_system_has_no_org check (is_system = (organization_id is null))
);

create unique index if not exists themes_system_code_key
  on admin.themes (theme_code) where organization_id is null;
create unique index if not exists themes_org_code_key
  on admin.themes (organization_id, theme_code) where organization_id is not null;

comment on table admin.themes is
  'Built-in and organization-owned theme presets. System presets (organization_id null, is_system true) are seeded and read-only; customizing one creates an organization-owned copy.';

-- ============================================================================
-- 3. organization_theme_settings -- the one theme each organization has
--    applied. Belongs to the organization, not to any one user.
-- ============================================================================
create table if not exists admin.organization_theme_settings (
  organization_id bigint primary key references admin.organization(organization_id),
  theme_id        uuid not null references admin.themes(theme_id),
  updated_by      bigint references admin.app_user(user_id),
  updated_at      timestamptz not null default now()
);

comment on table admin.organization_theme_settings is
  'The theme each organization currently has applied. Absence of a row means the organization has never applied one -- the frontend falls back to Theme A.';

-- ============================================================================
-- 4. Audit stamping -- resolved server-side from auth.uid(), never trusted
--    from the client payload. Firing a trigger does not need caller EXECUTE
--    (measurement 4 of 20260913190000), so these are revoked from every role.
-- ============================================================================
create or replace function admin.fn_stamp_theme_audit()
returns trigger
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare v_user_id bigint;
begin
  select au.user_id into v_user_id from admin.app_user au where au.auth_user_id = auth.uid();
  if tg_op = 'INSERT' then
    new.created_by := v_user_id;
  end if;
  new.updated_at := now();
  return new;
end;
$$;
revoke all on function admin.fn_stamp_theme_audit() from public, anon, authenticated;

drop trigger if exists trg_themes_stamp_audit on admin.themes;
create trigger trg_themes_stamp_audit
  before insert or update on admin.themes
  for each row execute function admin.fn_stamp_theme_audit();

create or replace function admin.fn_stamp_org_theme_settings_audit()
returns trigger
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare v_user_id bigint;
begin
  select au.user_id into v_user_id from admin.app_user au where au.auth_user_id = auth.uid();
  new.updated_by := v_user_id;
  new.updated_at := now();
  return new;
end;
$$;
revoke all on function admin.fn_stamp_org_theme_settings_audit() from public, anon, authenticated;

drop trigger if exists trg_org_theme_settings_audit on admin.organization_theme_settings;
create trigger trg_org_theme_settings_audit
  before insert or update on admin.organization_theme_settings
  for each row execute function admin.fn_stamp_org_theme_settings_audit();

-- ============================================================================
-- 5. RLS. Direct table grants to `authenticated`; every authorization
--    decision lives in policy, not in a wrapper function -- see the header.
-- ============================================================================
alter table admin.themes enable row level security;
alter table admin.organization_theme_settings enable row level security;

grant select, insert, update on admin.themes to authenticated;
grant select, insert, update on admin.organization_theme_settings to authenticated;

-- Read: system presets, plus your own organization's custom themes.
drop policy if exists themes_select on admin.themes;
create policy themes_select on admin.themes
  for select to authenticated
  using (is_system or organization_id = admin.fn_caller_organization_id());

-- Create: only organization-owned rows, only with the theme-management
-- privilege, and never marked is_system.
drop policy if exists themes_insert on admin.themes;
create policy themes_insert on admin.themes
  for insert to authenticated
  with check (
    is_system = false
    and organization_id = admin.fn_caller_organization_id()
    and admin.fn_has_interface_privilege_in_org(organization_id, array['ORGANIZATION_THEME_SETTINGS'], 'CREATE')
  );

-- Update: only your own organization's non-system rows. System rows
-- (organization_id is null) match neither USING clause, so they are
-- structurally un-editable regardless of privilege -- "System themes must
-- be readable but cannot be edited or deleted" is enforced here, not in app code.
drop policy if exists themes_update on admin.themes;
create policy themes_update on admin.themes
  for update to authenticated
  using (
    is_system = false
    and organization_id = admin.fn_caller_organization_id()
    and admin.fn_has_interface_privilege_in_org(organization_id, array['ORGANIZATION_THEME_SETTINGS'], 'UPDATE')
  )
  with check (
    is_system = false
    and organization_id = admin.fn_caller_organization_id()
  );

-- Read: your organization's own applied-theme row.
drop policy if exists org_theme_settings_select on admin.organization_theme_settings;
create policy org_theme_settings_select on admin.organization_theme_settings
  for select to authenticated
  using (organization_id = admin.fn_caller_organization_id());

-- Apply a theme: only with the theme-management privilege, only for your own
-- organization, and only to a theme your organization may use (a system
-- preset, or a custom theme your own organization owns).
drop policy if exists org_theme_settings_insert on admin.organization_theme_settings;
create policy org_theme_settings_insert on admin.organization_theme_settings
  for insert to authenticated
  with check (
    organization_id = admin.fn_caller_organization_id()
    and admin.fn_has_interface_privilege_in_org(organization_id, array['ORGANIZATION_THEME_SETTINGS'], 'UPDATE')
    and exists (
      select 1 from admin.themes t
      where t.theme_id = organization_theme_settings.theme_id
        and (t.is_system or t.organization_id = organization_theme_settings.organization_id)
    )
  );

drop policy if exists org_theme_settings_update on admin.organization_theme_settings;
create policy org_theme_settings_update on admin.organization_theme_settings
  for update to authenticated
  using (organization_id = admin.fn_caller_organization_id())
  with check (
    organization_id = admin.fn_caller_organization_id()
    and admin.fn_has_interface_privilege_in_org(organization_id, array['ORGANIZATION_THEME_SETTINGS'], 'UPDATE')
    and exists (
      select 1 from admin.themes t
      where t.theme_id = organization_theme_settings.theme_id
        and (t.is_system or t.organization_id = organization_theme_settings.organization_id)
    )
  );

-- ============================================================================
-- 6. Register the Appearance interface under Administration, and grant the
--    ADMIN role FULL_ACCESS on it -- the same seeding shape every other
--    admin-only interface uses (see 20260911100000, 20260904120000).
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
  select v_application_id, v_module_id, null, 'ORGANIZATION_THEME_SETTINGS', 'Appearance',
         'Choose and customize the organization''s theme.', 'PAGE', '/admin/appearance',
         'admin.appearance', true, 35, true
  where not exists (
    select 1 from admin.application_interface
    where application_id = v_application_id and module_id = v_module_id and interface_code = 'ORGANIZATION_THEME_SETTINGS'
  );
end $$;

insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r
join admin.application_interface ai on ai.interface_code = 'ORGANIZATION_THEME_SETTINGS'
join admin.privilege p on p.privilege_code = 'FULL_ACCESS'
where r.role_code = 'ADMIN'
  and not exists (
    select 1 from admin.role_interface_privilege rip
    where rip.role_id = r.role_id and rip.interface_id = ai.interface_id and rip.privilege_id = p.privilege_id
  );

-- ============================================================================
-- 7. Seed the two system presets. Values from the Theme A / Theme B design
--    reference tables.
-- ============================================================================
insert into admin.themes (
  organization_id, theme_code, theme_name, description, theme_mode,
  sidebar_background, sidebar_hover, sidebar_selected, page_background, surface_background,
  elevated_surface, table_header, border_color, primary_color, primary_hover, primary_active,
  focus_ring, text_primary, text_secondary, danger_color, is_system, is_active
)
select null, 'THEME_A_TEAL_NIGHT', 'Teal Night', 'Druthion''s default dark theme.', 'dark',
  '#0B1420', '#123039', '#16424A', '#0D1B1F', '#15262B', '#1B3036', '#192C31', '#284047',
  '#35B8B2', '#4CC9C2', '#249B96', '#68D8D2', '#F0F5F5', '#9EB0B3', '#E07168', true, true
where not exists (select 1 from admin.themes where theme_code = 'THEME_A_TEAL_NIGHT');

insert into admin.themes (
  organization_id, theme_code, theme_name, description, theme_mode,
  sidebar_background, sidebar_hover, sidebar_selected, page_background, surface_background,
  elevated_surface, table_header, border_color, primary_color, primary_hover, primary_active,
  focus_ring, text_primary, text_secondary, danger_color, is_system, is_active
)
select null, 'THEME_B_COBALT_NIGHT', 'Cobalt Night', 'A cooler, blue dark theme alternative.', 'dark',
  '#102A56', '#173A72', '#1C4787', '#090C10', '#11161D', '#1C242E', '#151C25', '#29323D',
  '#2F80ED', '#4E9BFF', '#2167C7', '#72B2FF', '#FFFFFF', '#9CA8B6', '#E07168', true, true
where not exists (select 1 from admin.themes where theme_code = 'THEME_B_COBALT_NIGHT');

do $$
declare v_count int;
begin
  select count(*) into v_count from admin.themes where is_system;
  if v_count <> 2 then
    raise exception 'Expected exactly two system themes after seeding, found %', v_count;
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
