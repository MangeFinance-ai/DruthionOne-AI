-- Rollback for mfin_migration_record_p11c_p12_PROPOSED.sql: deletes exactly its two rows from
-- supabase_migrations.schema_migrations. Changes nothing else (the functions stay as they are; to undo P11c / P12 themselves,
-- run their own rollback files). Run only if the record must be undone.
begin;

delete from supabase_migrations.schema_migrations
where (version, name) in (('20261027100000', 'mfin_p11c_ageing_posted_and_unapplied'),
                          ('20261027100100', 'mfin_p12_collections_posted_and_unapplied'));

do $$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version in ('20261027100000', '20261027100100')) then
    raise exception 'P11c/P12 record rollback: a version is still recorded under another name — investigate.';
  end if;
  raise notice 'Migration record: 20261027100000 and 20261027100100 removed.';
end $$;

commit;
