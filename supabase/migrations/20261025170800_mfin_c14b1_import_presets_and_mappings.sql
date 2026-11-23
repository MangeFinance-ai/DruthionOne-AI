-- Druthion One / MFin Build Playbook C14b-1 — import presets, saved column mappings, and the field-spec template.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c14b1_01_import_presets_and_mappings_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c14b1_01_import_presets_and_mappings_VERIFY.sql
-- Rolled-back test: supabase/ats-adoption/mfin_c14b1_01_import_presets_and_mappings_TEST.sql
--
-- ⚠️ SQL EDITOR: this file creates two tables and enables RLS on them itself; either "Run" choice is fine.
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. It writes no business record and no journal.
-- ⚠️ Applies after C14 (live). Changes no existing function, grant or table.
--
-- ============================================================================
-- WHY THIS EXISTS (P9 §1–2, C14b item 1 and the template of item 4)
-- ============================================================================
-- The Import screen maps a file's columns to a record type's fields in the browser (import-etl.ts autoMap), by
-- header name only, and nothing is remembered. P9 wants presets for the common source systems, saved
-- mappings per organization, and a template per record type. Owner decisions (C14b, 2026-10-24):
--   - Transforms run in the browser (import-etl.ts) BEFORE staging. The server stores presets and mappings as
--     data and checks their shape. C14's staged path still validates every resulting row, so a wrong mapping
--     can only produce rejected rows, never bad records.
--   - CSV / Excel sources only for now (Tally XML later). Presets are marked COMMUNITY until real samples
--     arrive. Templates are CSV, built in the browser from the field spec this file exposes.
--
-- ============================================================================
-- WHAT THIS FILE ADDS
-- ============================================================================
--   mfin.import_preset   global, built-in, read-only to clients. One row = one source system's export of one
--                        record type: a column mapping plus declarative transforms, and a confidence
--                        (DOCUMENTED / COMMUNITY). This file seeds the six GENERIC_CSV presets (our own
--                        template's columns); the other source systems come in C14b-1s.
--   mfin.import_mapping  saved per organization: a named mapping + transforms for one record type, optionally
--                        based on a preset. Versioned; soft-deleted; never hard-deleted.
--   fn_mfin_import_template(q)        READ on MFIN_ADM_IMPORT   fields of each record type (the server's own spec)
--   fn_mfin_import_presets(q)         READ on MFIN_ADM_IMPORT   active presets
--   fn_mfin_import_mappings(q)        READ on MFIN_ADM_IMPORT   the organization's saved mappings
--   fn_mfin_import_mapping_save(p)    IMPORT on MFIN_ADM_IMPORT create or update (expectedVersion); IMPORT_MAPPING_SAVED
--   fn_mfin_import_mapping_delete(p)  IMPORT on MFIN_ADM_IMPORT soft delete (expectedVersion); IMPORT_MAPPING_DELETED
--
-- ONE SHAPE CHECK. mfin.fn_mfin_import_mapping_problems(type, mapping, transforms) returns every problem. A
-- trigger on both tables refuses any row with a problem, and the save function reports the same list, so a
-- preset seeded by a file and a mapping saved from the screen pass the same rules.
--
-- THE SHAPE (what import-etl.ts will implement; nothing else is accepted):
--   mapping     { "<fieldKey>": ["<source column>", "<alias>", …] }  1–10 non-empty names (≤ 200 chars) per field;
--               fieldKey must be a field of the record type (fn_mfin_import_field_spec). Matching is the
--               browser's (case-insensitive header match, first alias found wins).
--   transforms  { "dateFormat":     YYYY-MM-DD | DD-MM-YYYY | DD/MM/YYYY | MM/DD/YYYY | DD.MM.YYYY | DD-MMM-YYYY | D-MMM-YY,
--                 "numberFormat":   PLAIN | COMMA_GROUPED (1,234,567.89) | INDIAN_GROUPED (12,34,567.89) | DECIMAL_COMMA (1.234.567,89),
--                 "signConvention": AS_IS | NEGATIVE_IS_CREDIT | DR_CR_SUFFIX ("1,234.00 Dr") | PARENTHESES_NEGATIVE,
--                 "headerRow":      1–50 (the row holding the column names),
--                 "constants":      { "<fieldKey>": "<value>" }   (a field the file lacks; not also mapped),
--                 "valueMaps":      { "<fieldKey>": { "<source value>": "<value>" } } (≤ 500 entries a field) }
--               All keys optional. Every REQUIRED field of the record type must be mapped or given a constant.
--   Each document ≤ 32 KB.
--
-- ============================================================================
-- DECISIONS (flagged for the owner)
-- ============================================================================
--   D1  Saving or deleting a mapping needs IMPORT on MFIN_ADM_IMPORT only, not also IMPORT on the record type's
--       screen: a mapping is configuration, and nothing can be imported with it without C14's full check.
--       Reading presets, mappings and templates needs READ on MFIN_ADM_IMPORT.
--   D2  The six GENERIC_CSV presets are DOCUMENTED (they describe our own template, whose columns are the
--       server's field keys) and are seeded here; every other source system's preset comes in C14b-1s, marked
--       COMMUNITY.
--   D3  Mapping names are unique per organization and record type among non-deleted mappings, ignoring case
--       and surrounding spaces; a deleted mapping's name can be reused.
--   D4  Optimistic concurrency: update and delete must send expectedVersion; a stale one is refused (40001).
--       Saving content identical to the current version changes nothing and writes no audit row.
--   D5  Idempotency (L16): create takes an optional requestId; the same caller sending it again gets the
--       mapping already created. An advisory lock per organization serialises mapping writes.
--   D6  Template field order is the field spec's own order (fn_mfin_import_field_spec WITH ORDINALITY).
--   D7  Record types are the six C14 stages; opening-tb is added to presets, mappings and templates by C14b-3.
--
-- Schema: mfin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_missing text; v_bad text;
begin
  if to_regclass('mfin.import_preset') is not null or to_regclass('mfin.import_mapping') is not null then
    raise exception 'C14b-1 preflight: mfin.import_preset / import_mapping already exist. Nothing was changed.';
  end if;
  select string_agg(f, ', ') into v_missing
  from unnest(array['fn_mfin_import_template', 'fn_mfin_import_presets', 'fn_mfin_import_mappings', 'fn_mfin_import_mapping_save',
                    'fn_mfin_import_mapping_delete', 'fn_mfin_import_mapping_problems', 'fn_mfin_import_mapping_json',
                    'fn_mfin_guard_import_mapping_shape', 'fn_mfin_guard_import_mapping_no_delete']) f
  where exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = f);
  if v_missing is not null then raise exception 'C14b-1 preflight: function(s) already exist: %. Nothing was changed.', v_missing; end if;

  -- C14 live, and the helpers this file calls.
  if to_regclass('mfin.import_stage_job') is null or to_regprocedure('mfin.fn_mfin_import_stage(jsonb)') is null then
    raise exception 'C14b-1 preflight: C14 is not applied. Nothing was changed.';
  end if;
  select string_agg(x.s || '.' || x.f, ', ') into v_missing
  from (values ('mfin', 'fn_mfin_import_field_spec'), ('mfin', 'fn_mfin_write_org'), ('mfin', 'fn_mfin_read_org'),
               ('mfin', 'fn_mfin_privileged_orgs'), ('mfin', 'fn_mfin_assert_payload_keys'), ('mfin', 'fn_mfin_log_audit_event'),
               ('admin', 'fn_caller_organization_id'), ('admin', 'fn_session_must_change_password'),
               ('admin', 'fn_has_interface_privilege_in_org')) as x(s, f)
  where not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = x.s and p.proname = x.f);
  if v_missing is not null then raise exception 'C14b-1 preflight: function(s) not found: %. Nothing was changed.', v_missing; end if;
  if (select count(*) from admin.application_interface ai join admin.application a on a.application_id = ai.application_id
      where a.application_code = 'MFIN' and ai.interface_code = 'MFIN_ADM_IMPORT' and ai.status = true) <> 1 then
    raise exception 'C14b-1 preflight: expected exactly one active MFIN_ADM_IMPORT interface. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.privilege where privilege_code::text = 'IMPORT') then
    raise exception 'C14b-1 preflight: privilege IMPORT not found. Nothing was changed.';
  end if;
  -- The field spec knows the six record types, each with at least one required field.
  select string_agg(t, ', ') into v_bad
  from unnest(array['customer', 'vendor', 'project', 'account', 'open-ar', 'open-ap']) t
  where not exists (select 1 from mfin.fn_mfin_import_field_spec(t) s where s.required);
  if v_bad is not null then raise exception 'C14b-1 preflight (drift): fn_mfin_import_field_spec has no required field for: %. Nothing was changed.', v_bad; end if;
end $$;

-- ============================================================================
-- PART 2 — The shape check (one copy).
-- ============================================================================
create or replace function mfin.fn_mfin_import_mapping_problems(p_type text, p_mapping jsonb, p_transforms jsonb)
returns text[]
language plpgsql
stable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
declare
  v text[] := '{}';
  v_keys text[];
  v_t jsonb := coalesce(p_transforms, '{}'::jsonb);
  r record;
  e record;
begin
  select array_agg(s.field_key) into v_keys from mfin.fn_mfin_import_field_spec(p_type) s;
  if p_type not in ('customer', 'vendor', 'project', 'account', 'open-ar', 'open-ap') or v_keys is null then
    return array[format('unknown record type "%s"', coalesce(p_type, ''))];
  end if;

  if p_mapping is null or jsonb_typeof(p_mapping) <> 'object' then
    v := v || 'mapping must be an object: field → list of source column names'::text;
  else
    if pg_column_size(p_mapping) > 32768 then v := v || 'mapping is larger than 32 KB'::text; end if;
    for r in select key, value from jsonb_each(p_mapping) loop
      if not r.key = any (v_keys) then v := v || format('mapping: "%s" is not a %s field', r.key, p_type); end if;
      if jsonb_typeof(r.value) <> 'array' or jsonb_array_length(r.value) not between 1 and 10 then
        v := v || format('mapping.%s must list 1 to 10 source column names', r.key);
      elsif exists (select 1 from jsonb_array_elements(r.value) x
                    where jsonb_typeof(x) <> 'string' or btrim(x #>> '{}') = '' or length(x #>> '{}') > 200) then
        v := v || format('mapping.%s: each source column name must be non-empty text of at most 200 characters', r.key);
      end if;
    end loop;
  end if;

  if jsonb_typeof(v_t) <> 'object' then
    return v || 'transforms must be an object'::text;
  end if;
  if pg_column_size(v_t) > 32768 then v := v || 'transforms is larger than 32 KB'::text; end if;
  for r in select key from jsonb_object_keys(v_t) as key
           where key not in ('dateFormat', 'numberFormat', 'signConvention', 'headerRow', 'constants', 'valueMaps') loop
    v := v || format('transforms: unknown key "%s"', r.key);
  end loop;
  if v_t ? 'dateFormat' and (jsonb_typeof(v_t->'dateFormat') <> 'string' or v_t->>'dateFormat' not in
       ('YYYY-MM-DD', 'DD-MM-YYYY', 'DD/MM/YYYY', 'MM/DD/YYYY', 'DD.MM.YYYY', 'DD-MMM-YYYY', 'D-MMM-YY')) then
    v := v || format('transforms.dateFormat "%s" is not one of YYYY-MM-DD, DD-MM-YYYY, DD/MM/YYYY, MM/DD/YYYY, DD.MM.YYYY, DD-MMM-YYYY, D-MMM-YY', v_t->>'dateFormat');
  end if;
  if v_t ? 'numberFormat' and (jsonb_typeof(v_t->'numberFormat') <> 'string' or v_t->>'numberFormat' not in
       ('PLAIN', 'COMMA_GROUPED', 'INDIAN_GROUPED', 'DECIMAL_COMMA')) then
    v := v || format('transforms.numberFormat "%s" is not one of PLAIN, COMMA_GROUPED, INDIAN_GROUPED, DECIMAL_COMMA', v_t->>'numberFormat');
  end if;
  if v_t ? 'signConvention' and (jsonb_typeof(v_t->'signConvention') <> 'string' or v_t->>'signConvention' not in
       ('AS_IS', 'NEGATIVE_IS_CREDIT', 'DR_CR_SUFFIX', 'PARENTHESES_NEGATIVE')) then
    v := v || format('transforms.signConvention "%s" is not one of AS_IS, NEGATIVE_IS_CREDIT, DR_CR_SUFFIX, PARENTHESES_NEGATIVE', v_t->>'signConvention');
  end if;
  if v_t ? 'headerRow' and (jsonb_typeof(v_t->'headerRow') <> 'number' or (v_t->>'headerRow') !~ '^[0-9]+$'
                            or (v_t->>'headerRow')::int not between 1 and 50) then
    v := v || 'transforms.headerRow must be a whole number from 1 to 50'::text;
  end if;
  if v_t ? 'constants' then
    if jsonb_typeof(v_t->'constants') <> 'object' then v := v || 'transforms.constants must be an object: field → value'::text;
    else
      for r in select key, value from jsonb_each(v_t->'constants') loop
        if not r.key = any (v_keys) then v := v || format('transforms.constants: "%s" is not a %s field', r.key, p_type); end if;
        if jsonb_typeof(r.value) <> 'string' or length(r.value #>> '{}') > 500 then
          v := v || format('transforms.constants.%s must be text of at most 500 characters', r.key);
        end if;
        if jsonb_typeof(p_mapping) = 'object' and p_mapping ? r.key then
          v := v || format('"%s" is both mapped and given a constant; choose one', r.key);
        end if;
      end loop;
    end if;
  end if;
  if v_t ? 'valueMaps' then
    if jsonb_typeof(v_t->'valueMaps') <> 'object' then v := v || 'transforms.valueMaps must be an object: field → { source value → value }'::text;
    else
      for r in select key, value from jsonb_each(v_t->'valueMaps') loop
        if not r.key = any (v_keys) then v := v || format('transforms.valueMaps: "%s" is not a %s field', r.key, p_type); end if;
        if jsonb_typeof(r.value) <> 'object' or (select count(*) from jsonb_object_keys(r.value)) > 500
           or exists (select 1 from jsonb_each(r.value) x where jsonb_typeof(x.value) <> 'string') then
          v := v || format('transforms.valueMaps.%s must map source values to text, at most 500 entries', r.key);
        end if;
      end loop;
    end if;
  end if;

  -- Every required field is mapped or given a constant. (coalesce: with no constants, jsonb_typeof is null, and a
  -- null condition would silently skip the problem.)
  for e in select s.field_key from mfin.fn_mfin_import_field_spec(p_type) s where s.required loop
    if not coalesce(jsonb_typeof(p_mapping) = 'object' and p_mapping ? e.field_key, false)
       and not coalesce(jsonb_typeof(v_t->'constants') = 'object' and (v_t->'constants') ? e.field_key, false) then
      v := v || format('required field "%s" is neither mapped nor given a constant', e.field_key);
    end if;
  end loop;
  return v;
end;
$function$;
revoke all on function mfin.fn_mfin_import_mapping_problems(text, jsonb, jsonb) from public, anon, authenticated;

-- ============================================================================
-- PART 3 — Tables, guards, RLS.
-- ============================================================================
create table mfin.import_preset (
  id           uuid primary key default gen_random_uuid(),
  preset_code  text not null unique check (preset_code ~ '^[A-Z][A-Z0-9_]{2,59}$'),
  source_system text not null check (source_system in ('GENERIC_CSV', 'QBO', 'QBD', 'TALLY', 'NETSUITE', 'XERO', 'BILLCOM')),
  import_type  text not null check (import_type in ('customer', 'vendor', 'project', 'account', 'open-ar', 'open-ap')),
  name         text not null check (btrim(name) <> '' and length(name) <= 120),
  description  text check (description is null or length(description) <= 1000),
  confidence   text not null default 'COMMUNITY' check (confidence in ('DOCUMENTED', 'COMMUNITY')),
  file_formats text[] not null default array['CSV', 'XLSX'] check (file_formats <@ array['CSV', 'XLSX'] and cardinality(file_formats) >= 1),
  mapping      jsonb not null,
  transforms   jsonb not null default '{}'::jsonb,
  status       text not null default 'ACTIVE' check (status in ('ACTIVE', 'INACTIVE')),
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);
comment on table mfin.import_preset is
  'C14b-1: built-in import presets (one source system''s export of one record type). Global, read-only to clients; written only by proposed files. confidence COMMUNITY until checked against real samples.';

create table mfin.import_mapping (
  id               uuid primary key default gen_random_uuid(),
  organization_id  bigint not null references admin.organization (organization_id),
  import_type      text not null check (import_type in ('customer', 'vendor', 'project', 'account', 'open-ar', 'open-ap')),
  mapping_name     text not null check (btrim(mapping_name) <> '' and length(mapping_name) <= 120 and mapping_name !~ '[[:cntrl:]]'),
  based_on_preset_id uuid references mfin.import_preset (id),
  mapping          jsonb not null,
  transforms       jsonb not null default '{}'::jsonb,
  version          integer not null default 1 check (version >= 1),
  request_id       uuid,
  status           text not null default 'ACTIVE' check (status in ('ACTIVE', 'DELETED')),
  created_at       timestamptz not null default now(),
  created_by       uuid not null,
  updated_at       timestamptz not null default now(),
  updated_by       uuid not null,
  deleted_at       timestamptz,
  deleted_by       uuid,
  delete_reason    text,
  constraint chk_mfin_import_mapping_soft_delete check (
    (status = 'ACTIVE' and deleted_at is null and deleted_by is null and delete_reason is null)
    or (status = 'DELETED' and deleted_at is not null and deleted_by is not null))
);
create unique index uq_mfin_import_mapping_name on mfin.import_mapping (organization_id, import_type, lower(btrim(mapping_name))) where status = 'ACTIVE';
create unique index uq_mfin_import_mapping_request on mfin.import_mapping (organization_id, created_by, request_id) where request_id is not null;
create index idx_mfin_import_mapping_org_type on mfin.import_mapping (organization_id, import_type);
create index idx_mfin_import_mapping_preset on mfin.import_mapping (based_on_preset_id);
comment on table mfin.import_mapping is
  'C14b-1: column mappings saved per organization for one record type, optionally based on a preset. Written only by fn_mfin_import_mapping_save / _delete. Never hard-deleted.';

-- Both tables: every row passes the one shape check.
create or replace function mfin.fn_mfin_guard_import_mapping_shape()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
declare v text[] := mfin.fn_mfin_import_mapping_problems(new.import_type, new.mapping, new.transforms);
begin
  if cardinality(v) > 0 then
    raise exception 'The mapping is not valid: %.', array_to_string(v, '; ') using errcode = '23514';
  end if;
  return new;
end;
$function$;
revoke all on function mfin.fn_mfin_guard_import_mapping_shape() from public, anon, authenticated;
create trigger trg_mfin_import_preset_shape before insert or update on mfin.import_preset
  for each row execute function mfin.fn_mfin_guard_import_mapping_shape();
create trigger trg_mfin_import_mapping_shape before insert or update on mfin.import_mapping
  for each row execute function mfin.fn_mfin_guard_import_mapping_shape();

create or replace function mfin.fn_mfin_guard_import_mapping_no_delete()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
begin
  raise exception '% rows are never deleted.', tg_table_name using errcode = '42501';
end;
$function$;
revoke all on function mfin.fn_mfin_guard_import_mapping_no_delete() from public, anon, authenticated;
create trigger trg_mfin_import_preset_no_delete before delete on mfin.import_preset
  for each row execute function mfin.fn_mfin_guard_import_mapping_no_delete();
create trigger trg_mfin_import_mapping_no_delete before delete on mfin.import_mapping
  for each row execute function mfin.fn_mfin_guard_import_mapping_no_delete();

alter table mfin.import_preset enable row level security;
alter table mfin.import_mapping enable row level security;
-- Presets are global: readable by whoever may read Import in their active organization.
create policy mfin_import_preset_must_change_password_guard on mfin.import_preset
  as restrictive for all to authenticated using (admin.fn_session_must_change_password() is not true);
create policy mfin_import_preset_select on mfin.import_preset
  as permissive for select to authenticated
  using (admin.fn_caller_organization_id() = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ADM_IMPORT'], 'READ')));
create policy mfin_import_mapping_active_organization_only on mfin.import_mapping
  as restrictive for all to authenticated using (organization_id = admin.fn_caller_organization_id());
create policy mfin_import_mapping_must_change_password_guard on mfin.import_mapping
  as restrictive for all to authenticated using (admin.fn_session_must_change_password() is not true);
create policy mfin_import_mapping_select on mfin.import_mapping
  as permissive for select to authenticated using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ADM_IMPORT'], 'READ')));

revoke all on mfin.import_preset, mfin.import_mapping from public, anon, authenticated;
grant select on mfin.import_preset, mfin.import_mapping to authenticated;

-- The six GENERIC_CSV presets (D2): our own template, whose columns are the server's field keys.
insert into mfin.import_preset (preset_code, source_system, import_type, name, description, confidence, mapping, transforms)
select 'GENERIC_CSV_' || upper(replace(t.t, '-', '_')), 'GENERIC_CSV', t.t,
       'Generic CSV — ' || t.label,
       'The MFin import template for ' || t.label || ': one column per field, named exactly as the field. Dates YYYY-MM-DD, plain numbers.',
       'DOCUMENTED',
       (select jsonb_object_agg(s.field_key, jsonb_build_array(s.field_key)) from mfin.fn_mfin_import_field_spec(t.t) s),
       '{"dateFormat": "YYYY-MM-DD", "numberFormat": "PLAIN", "headerRow": 1}'::jsonb
from (values ('customer', 'customers'), ('vendor', 'vendors'), ('project', 'projects'), ('account', 'chart of accounts'),
             ('open-ar', 'open customer invoices'), ('open-ap', 'open vendor bills')) as t(t, label);

-- ============================================================================
-- PART 4 — Functions.
-- ============================================================================
create or replace function mfin.fn_mfin_import_mapping_json(p_id uuid)
returns jsonb
language sql
stable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
  select jsonb_build_object('mappingId', m.id, 'organizationId', m.organization_id, 'importType', m.import_type,
           'name', m.mapping_name, 'basedOnPresetCode', p.preset_code, 'mapping', m.mapping, 'transforms', m.transforms,
           'version', m.version, 'status', m.status, 'createdAt', m.created_at, 'createdBy', m.created_by,
           'updatedAt', m.updated_at, 'updatedBy', m.updated_by, 'deletedAt', m.deleted_at, 'deletedBy', m.deleted_by,
           'deleteReason', m.delete_reason)
  from mfin.import_mapping m left join mfin.import_preset p on p.id = m.based_on_preset_id
  where m.id = p_id
$function$;
revoke all on function mfin.fn_mfin_import_mapping_json(uuid) from public, anon, authenticated;

create or replace function mfin.fn_mfin_import_template(p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_org bigint; v_type text; v_rows jsonb;
begin
  perform mfin.fn_mfin_assert_payload_keys(coalesce(p_query, '{}'::jsonb), array['importType'], 'The template request');
  -- Authenticated, active app user, active organization, READ on MFIN_ADM_IMPORT.
  v_org := mfin.fn_mfin_read_org('MFIN_ADM_IMPORT');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  v_type := lower(nullif(btrim(coalesce(p_query->>'importType', '')), ''));
  if v_type is not null and v_type not in ('customer', 'vendor', 'project', 'account', 'open-ar', 'open-ap') then
    raise exception 'Unknown record type "%".', v_type using errcode = 'invalid_parameter_value';
  end if;
  select jsonb_agg(jsonb_build_object('importType', t.t,
           'fields', (select jsonb_agg(jsonb_build_object('key', s.field_key, 'required', s.required, 'maxLength', s.max_length, 'kind', s.kind) order by s.o)
                      from mfin.fn_mfin_import_field_spec(t.t) with ordinality as s(field_key, required, max_length, kind, o)),
           'csvHeader', (select string_agg(s.field_key, ',' order by s.o)
                         from mfin.fn_mfin_import_field_spec(t.t) with ordinality as s(field_key, required, max_length, kind, o)))
         order by t.o)
    into v_rows
  from unnest(array['customer', 'vendor', 'project', 'account', 'open-ar', 'open-ap']) with ordinality as t(t, o)
  where v_type is null or t.t = v_type;
  return jsonb_build_object('templates', v_rows);
end;
$function$;

create or replace function mfin.fn_mfin_import_presets(p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_org bigint; v_type text; v_source text; v_rows jsonb;
begin
  perform mfin.fn_mfin_assert_payload_keys(coalesce(p_query, '{}'::jsonb), array['importType', 'sourceSystem'], 'The preset query');
  -- Authenticated, active app user, active organization, READ on MFIN_ADM_IMPORT.
  v_org := mfin.fn_mfin_read_org('MFIN_ADM_IMPORT');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  v_type := lower(nullif(btrim(coalesce(p_query->>'importType', '')), ''));
  v_source := upper(nullif(btrim(coalesce(p_query->>'sourceSystem', '')), ''));
  select coalesce(jsonb_agg(jsonb_build_object('presetCode', p.preset_code, 'sourceSystem', p.source_system, 'importType', p.import_type,
           'name', p.name, 'description', p.description, 'confidence', p.confidence, 'fileFormats', to_jsonb(p.file_formats),
           'mapping', p.mapping, 'transforms', p.transforms) order by p.source_system, p.import_type, p.preset_code), '[]'::jsonb)
    into v_rows
  from mfin.import_preset p
  where p.status = 'ACTIVE' and (v_type is null or p.import_type = v_type) and (v_source is null or p.source_system = v_source);
  return jsonb_build_object('rows', v_rows);
end;
$function$;

create or replace function mfin.fn_mfin_import_mappings(p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_org bigint; v_type text; v_deleted boolean; v_rows jsonb;
begin
  perform mfin.fn_mfin_assert_payload_keys(coalesce(p_query, '{}'::jsonb), array['importType', 'includeDeleted'], 'The mapping query');
  -- Authenticated, active app user, active organization, READ on MFIN_ADM_IMPORT.
  v_org := mfin.fn_mfin_read_org('MFIN_ADM_IMPORT');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  v_type := lower(nullif(btrim(coalesce(p_query->>'importType', '')), ''));
  v_deleted := coalesce((p_query->>'includeDeleted')::boolean, false);
  select coalesce(jsonb_agg(mfin.fn_mfin_import_mapping_json(m.id) order by m.import_type, lower(m.mapping_name), m.created_at), '[]'::jsonb)
    into v_rows
  from mfin.import_mapping m
  where m.organization_id = v_org and (v_type is null or m.import_type = v_type) and (v_deleted or m.status = 'ACTIVE');
  return jsonb_build_object('rows', v_rows);
end;
$function$;

create or replace function mfin.fn_mfin_import_mapping_save(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_actor uuid := auth.uid();
  v_id uuid;
  v_expected int;
  v_type text;
  v_name text;
  v_mapping jsonb;
  v_transforms jsonb;
  v_preset_code text;
  v_preset uuid;
  v_request uuid;
  v_problems text[];
  m record;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload,
    array['mappingId', 'expectedVersion', 'importType', 'name', 'mapping', 'transforms', 'basedOnPresetCode', 'requestId'], 'The mapping');
  -- Authenticated, active app user, active organization, IMPORT on MFIN_ADM_IMPORT (D1).
  v_org := mfin.fn_mfin_write_org('MFIN_ADM_IMPORT', 'IMPORT');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  if admin.fn_caller_organization_id() is distinct from v_org then
    raise exception 'The current session has no organization.' using errcode = '42501';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('mfin.import_mapping:' || v_org, 0));   -- D5

  v_id := nullif(p_payload->>'mappingId', '')::uuid;
  v_expected := nullif(p_payload->>'expectedVersion', '')::int;
  v_name := nullif(btrim(coalesce(p_payload->>'name', '')), '');
  v_request := nullif(p_payload->>'requestId', '')::uuid;
  v_preset_code := upper(nullif(btrim(coalesce(p_payload->>'basedOnPresetCode', '')), ''));

  if v_id is null then
    -- Create.
    if v_request is not null then
      select id into m from mfin.import_mapping where organization_id = v_org and created_by = v_actor and request_id = v_request;
      if m.id is not null then
        return jsonb_build_object('outcome', 'SAVED', 'alreadySaved', true) || mfin.fn_mfin_import_mapping_json(m.id);
      end if;
    end if;
    v_type := lower(nullif(btrim(coalesce(p_payload->>'importType', '')), ''));
    if v_type is null or v_name is null or not (p_payload ? 'mapping') then
      raise exception 'importType, name and mapping are required.' using errcode = 'null_value_not_allowed';
    end if;
    v_mapping := p_payload->'mapping';
    v_transforms := coalesce(p_payload->'transforms', '{}'::jsonb);
  else
    -- Update: the current version, then the fields sent.
    select * into m from mfin.import_mapping where id = v_id for update;
    if m.id is null or m.organization_id <> v_org or m.status <> 'ACTIVE' then
      raise exception 'That mapping does not exist in this organization.' using errcode = 'foreign_key_violation';
    end if;
    if v_expected is null then raise exception 'expectedVersion is required to change a mapping.' using errcode = 'null_value_not_allowed'; end if;
    if v_expected <> m.version then
      raise exception 'This mapping was changed by someone else (version % now, % expected). Reload it.', m.version, v_expected using errcode = '40001';
    end if;
    if p_payload ? 'importType' and lower(btrim(p_payload->>'importType')) <> m.import_type then
      raise exception 'A mapping''s record type cannot change; save a new mapping instead.' using errcode = '23514';
    end if;
    v_type := m.import_type;
    v_name := coalesce(v_name, m.mapping_name);
    v_mapping := coalesce(p_payload->'mapping', m.mapping);
    v_transforms := coalesce(p_payload->'transforms', m.transforms);
  end if;

  if length(v_name) > 120 or v_name ~ '[[:cntrl:]]' then
    raise exception 'A mapping name is at most 120 characters, without control characters.' using errcode = '23514';
  end if;
  v_problems := mfin.fn_mfin_import_mapping_problems(v_type, v_mapping, v_transforms);
  if cardinality(v_problems) > 0 then
    raise exception 'The mapping is not valid: %.', array_to_string(v_problems, '; ') using errcode = '23514';
  end if;
  if v_preset_code is not null then
    select id into v_preset from mfin.import_preset where preset_code = v_preset_code and status = 'ACTIVE' and import_type = v_type;
    if v_preset is null then
      raise exception 'There is no active % preset %.', v_type, v_preset_code using errcode = 'foreign_key_violation';
    end if;
  end if;
  if exists (select 1 from mfin.import_mapping x
             where x.organization_id = v_org and x.import_type = v_type and x.status = 'ACTIVE'
               and lower(btrim(x.mapping_name)) = lower(v_name) and x.id is distinct from v_id) then
    raise exception 'A % mapping named "%" already exists.', v_type, v_name using errcode = '23505';
  end if;

  if v_id is null then
    insert into mfin.import_mapping (organization_id, import_type, mapping_name, based_on_preset_id, mapping, transforms,
                                     request_id, created_by, updated_by)
    values (v_org, v_type, v_name, v_preset, v_mapping, v_transforms, v_request, v_actor, v_actor)
    returning id into v_id;
    perform mfin.fn_mfin_log_audit_event('IMPORT_MAPPING_SAVED', 'import_mapping', v_id,
      jsonb_build_object('importType', v_type, 'name', v_name, 'version', 1, 'basedOnPresetCode', v_preset_code, 'created', true));
    return jsonb_build_object('outcome', 'SAVED', 'alreadySaved', false, 'changed', true) || mfin.fn_mfin_import_mapping_json(v_id);
  end if;

  -- D4: identical content changes nothing.
  if v_name = m.mapping_name and v_mapping = m.mapping and v_transforms = m.transforms
     and (v_preset is null or v_preset = m.based_on_preset_id) then
    return jsonb_build_object('outcome', 'SAVED', 'alreadySaved', false, 'changed', false) || mfin.fn_mfin_import_mapping_json(v_id);
  end if;
  update mfin.import_mapping
     set mapping_name = v_name, mapping = v_mapping, transforms = v_transforms,
         based_on_preset_id = coalesce(v_preset, based_on_preset_id),
         version = version + 1, updated_at = now(), updated_by = v_actor
   where id = v_id;
  perform mfin.fn_mfin_log_audit_event('IMPORT_MAPPING_SAVED', 'import_mapping', v_id,
    jsonb_build_object('importType', v_type, 'name', v_name, 'version', m.version + 1, 'created', false));
  return jsonb_build_object('outcome', 'SAVED', 'alreadySaved', false, 'changed', true) || mfin.fn_mfin_import_mapping_json(v_id);
end;
$function$;

create or replace function mfin.fn_mfin_import_mapping_delete(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_org bigint; v_actor uuid := auth.uid(); v_id uuid; v_expected int; v_reason text; m record;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['mappingId', 'expectedVersion', 'reason'], 'The delete request');
  -- Authenticated, active app user, active organization, IMPORT on MFIN_ADM_IMPORT (D1).
  v_org := mfin.fn_mfin_write_org('MFIN_ADM_IMPORT', 'IMPORT');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  if admin.fn_caller_organization_id() is distinct from v_org then
    raise exception 'The current session has no organization.' using errcode = '42501';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('mfin.import_mapping:' || v_org, 0));
  v_id := nullif(p_payload->>'mappingId', '')::uuid;
  v_expected := nullif(p_payload->>'expectedVersion', '')::int;
  v_reason := nullif(btrim(coalesce(p_payload->>'reason', '')), '');
  if v_id is null or v_expected is null then raise exception 'mappingId and expectedVersion are required.' using errcode = 'null_value_not_allowed'; end if;
  if length(v_reason) > 500 then raise exception 'The reason is longer than 500 characters.' using errcode = '23514'; end if;

  select * into m from mfin.import_mapping where id = v_id for update;
  if m.id is null or m.organization_id <> v_org then
    raise exception 'That mapping does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if m.status = 'DELETED' then
    return jsonb_build_object('outcome', 'DELETED', 'alreadyDeleted', true) || mfin.fn_mfin_import_mapping_json(v_id);
  end if;
  if v_expected <> m.version then
    raise exception 'This mapping was changed by someone else (version % now, % expected). Reload it.', m.version, v_expected using errcode = '40001';
  end if;
  update mfin.import_mapping
     set status = 'DELETED', deleted_at = now(), deleted_by = v_actor, delete_reason = v_reason,
         version = version + 1, updated_at = now(), updated_by = v_actor
   where id = v_id;
  perform mfin.fn_mfin_log_audit_event('IMPORT_MAPPING_DELETED', 'import_mapping', v_id,
    jsonb_build_object('importType', m.import_type, 'name', m.mapping_name, 'reason', v_reason));
  return jsonb_build_object('outcome', 'DELETED', 'alreadyDeleted', false) || mfin.fn_mfin_import_mapping_json(v_id);
end;
$function$;

comment on function mfin.fn_mfin_import_template(jsonb) is 'C14b-1: the fields of each record type, from the server''s own import field spec, and a CSV header (READ on MFIN_ADM_IMPORT).';
comment on function mfin.fn_mfin_import_presets(jsonb) is 'C14b-1: active built-in import presets (READ on MFIN_ADM_IMPORT).';
comment on function mfin.fn_mfin_import_mappings(jsonb) is 'C14b-1: the active organization''s saved column mappings (READ on MFIN_ADM_IMPORT).';
comment on function mfin.fn_mfin_import_mapping_save(jsonb) is 'C14b-1: create or update (expectedVersion) a saved column mapping (IMPORT on MFIN_ADM_IMPORT); IMPORT_MAPPING_SAVED.';
comment on function mfin.fn_mfin_import_mapping_delete(jsonb) is 'C14b-1: soft-delete a saved column mapping (IMPORT on MFIN_ADM_IMPORT); IMPORT_MAPPING_DELETED.';

revoke all on function mfin.fn_mfin_import_template(jsonb) from public, anon;
revoke all on function mfin.fn_mfin_import_presets(jsonb) from public, anon;
revoke all on function mfin.fn_mfin_import_mappings(jsonb) from public, anon;
revoke all on function mfin.fn_mfin_import_mapping_save(jsonb) from public, anon;
revoke all on function mfin.fn_mfin_import_mapping_delete(jsonb) from public, anon;
grant execute on function mfin.fn_mfin_import_template(jsonb) to authenticated;
grant execute on function mfin.fn_mfin_import_presets(jsonb) to authenticated;
grant execute on function mfin.fn_mfin_import_mappings(jsonb) to authenticated;
grant execute on function mfin.fn_mfin_import_mapping_save(jsonb) to authenticated;
grant execute on function mfin.fn_mfin_import_mapping_delete(jsonb) to authenticated;

-- ============================================================================
-- PART 5 — Closing assertions (catalog and table reads only).
-- ============================================================================
do $$
declare v_bad text; v_count int;
begin
  -- Six generic presets, one per record type, each passing the shape check and covering every field.
  if (select count(*) from mfin.import_preset where source_system = 'GENERIC_CSV' and confidence = 'DOCUMENTED') <> 6 then
    raise exception 'Expected six GENERIC_CSV presets.';
  end if;
  select string_agg(p.preset_code, ', ') into v_bad from mfin.import_preset p
  where cardinality(mfin.fn_mfin_import_mapping_problems(p.import_type, p.mapping, p.transforms)) > 0
     or (select count(*) from jsonb_object_keys(p.mapping)) <> (select count(*) from mfin.fn_mfin_import_field_spec(p.import_type));
  if v_bad is not null then raise exception 'Preset(s) fail the shape check or miss fields: %.', v_bad; end if;

  select string_agg(t, ', ') into v_bad
  from unnest(array['import_preset', 'import_mapping']) t
  where not (select c.relrowsecurity from pg_class c where c.oid = ('mfin.' || t)::regclass)
     or not has_table_privilege('authenticated', 'mfin.' || t, 'select')
     or has_table_privilege('authenticated', 'mfin.' || t, 'insert') or has_table_privilege('authenticated', 'mfin.' || t, 'update')
     or has_table_privilege('authenticated', 'mfin.' || t, 'delete') or has_table_privilege('anon', 'mfin.' || t, 'select');
  if v_bad is not null then raise exception 'RLS / table privileges are wrong on: mfin.%.', v_bad; end if;

  select string_agg(p.proname, ', ') into v_bad
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin'
    and p.proname in ('fn_mfin_import_template', 'fn_mfin_import_presets', 'fn_mfin_import_mappings', 'fn_mfin_import_mapping_save',
                      'fn_mfin_import_mapping_delete', 'fn_mfin_import_mapping_problems', 'fn_mfin_import_mapping_json',
                      'fn_mfin_guard_import_mapping_shape', 'fn_mfin_guard_import_mapping_no_delete')
    and (not p.prosecdef or not exists (select 1 from unnest(p.proconfig) c where c like 'search_path=%')
         or has_function_privilege('anon', p.oid, 'execute')
         or has_function_privilege('authenticated', p.oid, 'execute')
              <> (p.proname in ('fn_mfin_import_template', 'fn_mfin_import_presets', 'fn_mfin_import_mappings',
                                'fn_mfin_import_mapping_save', 'fn_mfin_import_mapping_delete')));
  if v_bad is not null then raise exception 'Function attributes or execute grants are wrong on: %.', v_bad; end if;
  select count(*) into v_count from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin'
    and p.proname in ('fn_mfin_import_template', 'fn_mfin_import_presets', 'fn_mfin_import_mappings', 'fn_mfin_import_mapping_save',
                      'fn_mfin_import_mapping_delete', 'fn_mfin_import_mapping_problems', 'fn_mfin_import_mapping_json',
                      'fn_mfin_guard_import_mapping_shape', 'fn_mfin_guard_import_mapping_no_delete');
  if v_count <> 9 then raise exception 'Expected 9 C14b-1 functions, found %.', v_count; end if;

  raise notice 'C14b-1 applied: import_preset (6 GENERIC_CSV presets), import_mapping, 5 RPCs; no existing object changed.';
end $$;

notify pgrst, 'reload schema';

commit;
