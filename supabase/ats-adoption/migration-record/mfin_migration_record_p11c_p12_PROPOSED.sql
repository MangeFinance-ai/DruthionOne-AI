-- Druthion One / MFin — the migrations record for P11c and P12: mark both as applied.
-- Rollback: supabase/ats-adoption/migration-record/mfin_migration_record_p11c_p12_PROPOSED_rollback.sql
-- Read-only check (run FIRST, then again after): supabase/ats-adoption/migration-record/mfin_migration_record_p11c_p12_VERIFY.sql
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. It writes ONLY supabase_migrations.schema_migrations
--    (2 rows, version + name); it runs nothing and changes no MFIN or admin object.
-- ⚠️ Run it only AFTER both PROPOSED files were applied: it refuses unless both are live.
-- ⚠️ The copies it records are staged in supabase/ats-adoption/migration-record/migrations/ (and rollbacks/), NOT in
--    supabase/migrations/. Move them there (git mv, byte for byte) only after the owner confirms this insert ran.
--
--   20261027100000_mfin_p11c_ageing_posted_and_unapplied.sql      ← mfin_p11c_ageing_posted_and_unapplied_PROPOSED.sql      (md5 29de1162ee1859e0140f11fe3ecbd9c1)
--   20261027100100_mfin_p12_collections_posted_and_unapplied.sql  ← mfin_p12_collections_posted_and_unapplied_PROPOSED.sql  (md5 e932ae1430356b55588ce279a35852bd)
--   They sort directly after go-live 01 (20261025172500).
--
-- Preflight (raises a named error, nothing written): the table exists with version/name; go-live 01's 20261025172500 is
-- recorded; neither version nor name is already recorded; nothing is recorded above 20261027100100 (else re-number); and
-- both pieces are live (their pinned md5s). A WARNING lists any version recorded between 20261025172500 and these.

begin;

do $$
declare v_bad text;
begin
  if to_regclass('supabase_migrations.schema_migrations') is null then
    raise exception 'P11c/P12 record preflight: supabase_migrations.schema_migrations not found. Nothing was changed.';
  end if;
  if (select count(*) from information_schema.columns where table_schema = 'supabase_migrations' and table_name = 'schema_migrations'
      and column_name in ('version', 'name')) <> 2 then
    raise exception 'P11c/P12 record preflight: schema_migrations has no version/name columns. Nothing was changed.';
  end if;
  select string_agg(column_name, ', ') into v_bad from information_schema.columns
  where table_schema = 'supabase_migrations' and table_name = 'schema_migrations' and column_name not in ('version', 'name')
    and is_nullable = 'NO' and column_default is null;
  if v_bad is not null then raise exception 'P11c/P12 record preflight: schema_migrations requires column(s) %. Nothing was changed.', v_bad; end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261025172500' and name = 'mfin_golive_01_admin_screens') then
    raise exception 'P11c/P12 record preflight (history drift): 20261025172500 mfin_golive_01_admin_screens is not recorded. Nothing was changed.';
  end if;
  select string_agg(version || ' ' || coalesce(name, 'NULL'), '; ') into v_bad from supabase_migrations.schema_migrations
  where version in ('20261027100000', '20261027100100')
     or name in ('mfin_p11c_ageing_posted_and_unapplied', 'mfin_p12_collections_posted_and_unapplied');
  if v_bad is not null then raise exception 'P11c/P12 record preflight: already recorded: %. Nothing was changed.', v_bad; end if;
  select string_agg(version || ' ' || coalesce(name, 'NULL'), '; ' order by version) into v_bad from supabase_migrations.schema_migrations
  where version > '20261027100100';
  if v_bad is not null then
    raise exception 'P11c/P12 record preflight (history moved on): recorded above 20261027100100: %. Re-number these. Nothing was changed.', v_bad;
  end if;
  select string_agg(version || ' ' || coalesce(name, 'NULL'), '; ' order by version) into v_bad from supabase_migrations.schema_migrations
  where version > '20261025172500' and version < '20261027100000';
  if v_bad is not null then
    raise warning 'P11c/P12 record: migration(s) recorded between 20261025172500 and 20261027100000: %. Recording anyway; add them to C16_DRIFT #22.', v_bad;
  end if;
  -- Live: P11c's fn_mfin_run_report and P12's two Collections bodies (either line-ending form).
  if (select md5(prosrc) from pg_proc where oid = 'mfin.fn_mfin_run_report(text,jsonb)'::regprocedure) <> '3c8be2e0ee1696e8e5e3fa81d942e4ae' then
    raise exception 'P11c/P12 record preflight: P11c is not live (fn_mfin_run_report is not 3c8be2e0ee1696e8e5e3fa81d942e4ae), so it is not recorded. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = 'mfin.fn_mfin_list_collections(jsonb)'::regprocedure) not in ('7f47244e92224c95083aae42e36a54ed', '6a5b6fb6ac692e604082e839f0279a48')
     or (select md5(prosrc) from pg_proc where oid = 'mfin.fn_mfin_collections_summary(jsonb)'::regprocedure) not in ('88c93f6d333befbf9b4c80869dc91fa6', 'cc5c198e4dcf2b18a2e1ffa59512a567') then
    raise exception 'P11c/P12 record preflight: P12 is not live (the Collections functions are not the P12 bodies), so nothing is recorded. Apply both first. Nothing was changed.';
  end if;
end $$;

insert into supabase_migrations.schema_migrations (version, name)
values ('20261027100000', 'mfin_p11c_ageing_posted_and_unapplied'),
       ('20261027100100', 'mfin_p12_collections_posted_and_unapplied')
on conflict (version) do nothing;

do $$
begin
  if (select count(*) from supabase_migrations.schema_migrations
      where (version, name) in (('20261027100000', 'mfin_p11c_ageing_posted_and_unapplied'),
                                ('20261027100100', 'mfin_p12_collections_posted_and_unapplied'))) <> 2 then
    raise exception 'P11c/P12 record postcheck: the two versions are not both recorded.';
  end if;
  raise notice 'Migration record: 20261027100000 and 20261027100100 recorded. Now move the staged copies into supabase/migrations/ and supabase/rollbacks/.';
end $$;

notify pgrst, 'reload schema';

commit;
