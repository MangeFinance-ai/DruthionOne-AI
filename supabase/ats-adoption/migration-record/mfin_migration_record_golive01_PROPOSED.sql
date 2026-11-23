-- Druthion One / MFin — the migrations record for go-live 01: mark mfin_golive_01_admin_screens as applied.
-- Rollback: supabase/ats-adoption/migration-record/mfin_migration_record_golive01_PROPOSED_rollback.sql
-- Read-only check (run FIRST, then again after): supabase/ats-adoption/migration-record/mfin_migration_record_golive01_VERIFY.sql
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. It writes ONLY supabase_migrations.schema_migrations
--    (1 row, version + name); it runs nothing and changes no MFIN or admin object.
-- ⚠️ The copy it records is staged in supabase/ats-adoption/migration-record/migrations/ (and rollbacks/), NOT in
--    supabase/migrations/. Move it there (git mv, byte for byte) only after the owner confirms this insert ran.
--
--   20261025172500_mfin_golive_01_admin_screens.sql   ← mfin_golive_01_admin_screens_PROPOSED.sql (md5 8065ee7ee2b7b3fad7f111eb24fd641b)
--   Applied in production 2026-10-26 by the owner's reviewer (TEST passed: 50 rows). It writes admin.user_role rows, so
--   production's history should say so. It sorts directly after the 24-file record (20261025170100 … 20261025172400).
--
-- Preflight (raises a named error, nothing written): the table exists with version/name; the 24-file record's last
-- version 20261025172400 is recorded; this version or this name is not already recorded; nothing is recorded above
-- 20261025172500 (else it would not be the latest — stop and re-number); and go-live 01 is live (its ledger holds its 50
-- rows). A WARNING (not a refusal) lists any version recorded after 20261025172400 below this one.

begin;

do $$
declare v_bad text; v_live boolean;
begin
  if to_regclass('supabase_migrations.schema_migrations') is null then
    raise exception 'go-live 01 record preflight: supabase_migrations.schema_migrations not found. Nothing was changed.';
  end if;
  if (select count(*) from information_schema.columns where table_schema = 'supabase_migrations' and table_name = 'schema_migrations'
      and column_name in ('version', 'name')) <> 2 then
    raise exception 'go-live 01 record preflight: schema_migrations has no version/name columns. Nothing was changed.';
  end if;
  select string_agg(column_name, ', ') into v_bad from information_schema.columns
  where table_schema = 'supabase_migrations' and table_name = 'schema_migrations' and column_name not in ('version', 'name')
    and is_nullable = 'NO' and column_default is null;
  if v_bad is not null then raise exception 'go-live 01 record preflight: schema_migrations requires column(s) %. Nothing was changed.', v_bad; end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261025172400' and name = 'mfin_c14b6_retire_old_import') then
    raise exception 'go-live 01 record preflight (history drift): 20261025172400 mfin_c14b6_retire_old_import (the 24-file record) is not recorded. Nothing was changed.';
  end if;
  select string_agg(version || ' ' || coalesce(name, 'NULL'), '; ') into v_bad from supabase_migrations.schema_migrations
  where version = '20261025172500' or name = 'mfin_golive_01_admin_screens';
  if v_bad is not null then raise exception 'go-live 01 record preflight: already recorded: %. Nothing was changed.', v_bad; end if;
  select string_agg(version || ' ' || coalesce(name, 'NULL'), '; ' order by version) into v_bad from supabase_migrations.schema_migrations
  where version > '20261025172500';
  if v_bad is not null then
    raise exception 'go-live 01 record preflight (history moved on): recorded above 20261025172500: %. This version must sort after them; re-number it. Nothing was changed.', v_bad;
  end if;
  select string_agg(version || ' ' || coalesce(name, 'NULL'), '; ' order by version) into v_bad from supabase_migrations.schema_migrations
  where version > '20261025172400' and version < '20261025172500';
  if v_bad is not null then
    raise warning 'go-live 01 record: migration(s) recorded between 20261025172400 and 20261025172500: %. Recording anyway; add them to C16_DRIFT #22.', v_bad;
  end if;
  -- Live: go-live 01's ledger with its 50 rows. CASE keeps the count from being evaluated where the ledger does not exist.
  v_live := case when to_regclass('mfin.user_role_assignment_ledger') is null then false
                 else (xpath('/row/n/text()', query_to_xml('select count(*) as n from mfin.user_role_assignment_ledger where change_code = ''GOLIVE-01''', false, true, '')))[1]::text = '50' end;
  if not v_live then
    raise exception 'go-live 01 record preflight: go-live 01 is not live (no ledger with its 50 rows), so it is not recorded. Nothing was changed.';
  end if;
end $$;

insert into supabase_migrations.schema_migrations (version, name)
values ('20261025172500', 'mfin_golive_01_admin_screens')
on conflict (version) do nothing;

do $$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261025172500' and name = 'mfin_golive_01_admin_screens') then
    raise exception 'go-live 01 record postcheck: 20261025172500 is not recorded.';
  end if;
  raise notice 'Migration record: 20261025172500 mfin_golive_01_admin_screens recorded. Now move the staged copy into supabase/migrations/.';
end $$;

notify pgrst, 'reload schema';

commit;
