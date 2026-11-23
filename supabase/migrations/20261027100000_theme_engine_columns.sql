-- Unified theme engine, part 1 of 2: schema only. Extends the two existing tables; creates no table.
--
--   admin.themes                      + 16 design-token columns, application_codes, style_variant
--   admin.organization_theme_settings + application_code, primary key (organization_id, application_code)
--
-- Every new themes column is nullable or defaulted, so every existing row keeps working untouched.
-- Existing organization_theme_settings rows become application_code = 'ALL' (the default).
--
-- NOT APPLIED AUTOMATICALLY. Apply by hand in the SQL Editor, then run the seed
-- (20261027110000_theme_engine_dts_presets.sql) and supabase/verification/theme_engine_verify.sql.
-- Reversible: supabase/rollbacks/20261027100000_theme_engine_columns_rollback.sql

begin;

do $$
begin
  if to_regclass('admin.themes') is null or to_regclass('admin.organization_theme_settings') is null then
    raise exception 'admin.themes / admin.organization_theme_settings missing -- apply 20260915000000 first.';
  end if;
  -- The primary key is about to change; refuse if anything references it.
  if exists (select 1 from pg_constraint where contype = 'f' and confrelid = 'admin.organization_theme_settings'::regclass) then
    raise exception 'A foreign key references admin.organization_theme_settings; review it before changing the primary key.';
  end if;
end $$;

-- ============================================================================
-- 1. admin.themes -- the 16 approved design tokens.
--    ⚠️ Colour columns are plain text + a CHECK, NOT the admin.hex_color domain: 20260915000000 declares that domain
--    but the live DruthionOne has no such domain and its existing colour columns are plain text (read-only catalog
--    query, 2026-10-27). Depending on it would abort this migration on the real database.
-- ============================================================================
alter table admin.themes
  add column if not exists theme_family_code     text,
  add column if not exists primary_foreground    text,
  add column if not exists sidebar_text          text,
  add column if not exists sidebar_selected_text text,
  add column if not exists link_color            text,
  add column if not exists input_background      text,
  add column if not exists success_color         text,
  add column if not exists success_background    text,
  add column if not exists warning_color         text,
  add column if not exists warning_background    text,
  add column if not exists info_color            text,
  add column if not exists info_background       text,
  add column if not exists danger_foreground     text,
  add column if not exists disabled_text         text,
  add column if not exists disabled_background   text,
  -- SET NULL, not CASCADE: deleting an original preset must never delete an organization's copy.
  add column if not exists based_on_theme_id     uuid references admin.themes(theme_id) on delete set null;

-- Where the theme may be offered. Empty = every supported application.
-- Codes are admin.application.application_code values: ROOT (Administration), WFO, MFIN.
alter table admin.themes
  add column if not exists application_codes text[] not null default '{}',
  add column if not exists style_variant     text   not null default 'standard';

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'themes_style_variant_check' and conrelid = 'admin.themes'::regclass) then
    -- A new style is one more value here + one CSS block + one entry in style-variants.ts.
    alter table admin.themes add constraint themes_style_variant_check
      check (style_variant in ('standard', 'glass', 'elevated', 'outline', 'tonal', 'aurora'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'themes_application_codes_check' and conrelid = 'admin.themes'::regclass) then
    alter table admin.themes add constraint themes_application_codes_check
      check (array_position(application_codes, null) is null and not ('' = any(application_codes)) and not ('ALL' = any(application_codes)));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'themes_token_hex_check' and conrelid = 'admin.themes'::regclass) then
    alter table admin.themes add constraint themes_token_hex_check check (
      (primary_foreground is null or primary_foreground ~ '^#[0-9A-Fa-f]{6}$') and (sidebar_text is null or sidebar_text ~ '^#[0-9A-Fa-f]{6}$')
      and (sidebar_selected_text is null or sidebar_selected_text ~ '^#[0-9A-Fa-f]{6}$') and (link_color is null or link_color ~ '^#[0-9A-Fa-f]{6}$')
      and (input_background is null or input_background ~ '^#[0-9A-Fa-f]{6}$') and (success_color is null or success_color ~ '^#[0-9A-Fa-f]{6}$')
      and (success_background is null or success_background ~ '^#[0-9A-Fa-f]{6}$') and (warning_color is null or warning_color ~ '^#[0-9A-Fa-f]{6}$')
      and (warning_background is null or warning_background ~ '^#[0-9A-Fa-f]{6}$') and (info_color is null or info_color ~ '^#[0-9A-Fa-f]{6}$')
      and (info_background is null or info_background ~ '^#[0-9A-Fa-f]{6}$') and (danger_foreground is null or danger_foreground ~ '^#[0-9A-Fa-f]{6}$')
      and (disabled_text is null or disabled_text ~ '^#[0-9A-Fa-f]{6}$') and (disabled_background is null or disabled_background ~ '^#[0-9A-Fa-f]{6}$')
    );
  end if;
  if not exists (select 1 from pg_constraint where conname = 'themes_family_code_check' and conrelid = 'admin.themes'::regclass) then
    alter table admin.themes add constraint themes_family_code_check
      check (theme_family_code is null or theme_family_code ~ '^[A-Z][A-Z0-9_]*$');
  end if;
end $$;

-- ============================================================================
-- 2. Uniqueness. 20260915000000 declares theme_code uniqueness per scope (themes_system_code_key for system rows,
--    themes_org_code_key per organization -- partial indexes, so NULL-safe), but the live DruthionOne has only
--    themes_pkey (read-only query, 2026-10-27): they are created here, idempotently. Then the new rule: one row per
--    (scope, family, mode), so a family lookup can never be ambiguous. NULLS NOT DISTINCT makes the system scope
--    (organization_id null) count. Both checks below refuse to proceed if existing rows would violate them.
-- ============================================================================
do $$
begin
  if exists (select 1 from admin.themes group by organization_id, theme_code having count(*) > 1) then
    raise exception 'Duplicate (organization, theme_code) rows exist; resolve before applying.';
  end if;
end $$;

create unique index if not exists themes_system_code_key on admin.themes (theme_code) where organization_id is null;
create unique index if not exists themes_org_code_key on admin.themes (organization_id, theme_code) where organization_id is not null;

do $$
begin
  if exists (
    select 1 from admin.themes where theme_family_code is not null
    group by organization_id, theme_family_code, theme_mode having count(*) > 1
  ) then
    raise exception 'Duplicate (organization, family, mode) rows exist; resolve before applying.';
  end if;
end $$;

create unique index if not exists themes_family_mode_key
  on admin.themes (organization_id, theme_family_code, theme_mode) nulls not distinct
  where theme_family_code is not null;

comment on column admin.themes.theme_family_code is 'Pairs a light and a dark theme (e.g. DTS_ORANGE). Lookup is (scope, family, mode).';
comment on column admin.themes.application_codes is 'Applications this theme may be assigned to. Empty = all supported applications. MFIN-only themes carry {MFIN}.';
comment on column admin.themes.style_variant is 'standard | glass | elevated | outline | tonal | aurora. Explicitly configured; never inferred from the page.';
comment on column admin.themes.based_on_theme_id is 'The preset this organization-owned copy was made from.';

-- ============================================================================
-- 3. admin.organization_theme_settings -- one assignment per (organization, application)
-- ============================================================================
alter table admin.organization_theme_settings
  add column if not exists application_code text not null default 'ALL';

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'organization_theme_settings_application_code_check' and conrelid = 'admin.organization_theme_settings'::regclass) then
    alter table admin.organization_theme_settings add constraint organization_theme_settings_application_code_check
      check (application_code = 'ALL' or application_code ~ '^[A-Z][A-Z0-9_]*$');
  end if;
  if exists (
    select 1 from pg_constraint
    where conrelid = 'admin.organization_theme_settings'::regclass and contype = 'p'
      and conkey = (select array_agg(attnum order by attnum) from pg_attribute where attrelid = 'admin.organization_theme_settings'::regclass and attname = 'organization_id')
  ) then
    alter table admin.organization_theme_settings drop constraint organization_theme_settings_pkey;
    alter table admin.organization_theme_settings add constraint organization_theme_settings_pkey primary key (organization_id, application_code);
  end if;
end $$;

-- ============================================================================
-- 4. An assignment must respect the theme's application_codes. A trigger, not a policy, because the
--    System Administrator policies of 20260916000000 bypass the organization policies and this rule
--    must hold for every writer.
--      specific application: the theme's list is empty or contains that application
--      'ALL':                the theme's list is empty or covers both Administration and WFO
--                            (an MFIN-only theme can therefore never be an ALL default)
-- ============================================================================
create or replace function admin.fn_validate_theme_assignment()
returns trigger
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare v_codes text[];
begin
  select t.application_codes into v_codes from admin.themes t where t.theme_id = new.theme_id;
  if v_codes is null then
    raise exception 'Theme % does not exist.', new.theme_id using errcode = '23503';
  end if;
  if cardinality(v_codes) = 0 then
    return new;
  end if;
  if new.application_code = 'ALL' then
    if not (v_codes @> array['ROOT', 'WFO']) then
      raise exception 'This theme is limited to % and cannot be the default for all applications.', v_codes using errcode = '23514';
    end if;
  elsif not (new.application_code = any(v_codes)) then
    raise exception 'This theme is not available for application %.', new.application_code using errcode = '23514';
  end if;
  return new;
end;
$$;
revoke all on function admin.fn_validate_theme_assignment() from public, anon, authenticated;

drop trigger if exists trg_org_theme_settings_validate on admin.organization_theme_settings;
create trigger trg_org_theme_settings_validate
  before insert or update on admin.organization_theme_settings
  for each row execute function admin.fn_validate_theme_assignment();

notify pgrst, 'reload schema';

commit;
