-- Rollback for mfin_migration_record_golive01_PROPOSED.sql: removes the one version row it recorded — only where the name
-- is the one it wrote. Runs nothing else. (Equivalent to `supabase migration repair --status reverted 20261025172500`.)
-- ⚠️ If the staged copy was already moved into supabase/migrations/, move it back out first.
begin;

do $$
begin
  if to_regclass('supabase_migrations.schema_migrations') is null then
    raise exception 'go-live 01 record rollback: supabase_migrations.schema_migrations not found. Nothing was changed.';
  end if;
end $$;

delete from supabase_migrations.schema_migrations where version = '20261025172500' and name = 'mfin_golive_01_admin_screens';

do $$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261025172500') then
    raise exception 'go-live 01 record rollback: 20261025172500 is still recorded (under another name?). Nothing was changed.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
