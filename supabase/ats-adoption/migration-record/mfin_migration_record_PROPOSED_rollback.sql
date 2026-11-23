-- Rollback for mfin_migration_record_PROPOSED.sql: removes the 24 version rows it recorded — only those, and only where the
-- name is the one it wrote. Runs nothing else. (Equivalent to `supabase migration repair --status reverted <version>` ×24.)
-- ⚠️ If the staged copies were already moved into supabase/migrations/, move them back out first, or a later `db push`
--    would try to run them.
begin;

create temporary table c_record (version text primary key, name text not null) on commit drop;
insert into c_record values
    ('20261025170100', 'mfin_c10_document_vault'),
    ('20261025170200', 'mfin_c2b_role_application_mfin'),
    ('20261025170300', 'mfin_c10b_download_grants_and_vault_folders'),
    ('20261025170400', 'mfin_c13_reports'),
    ('20261025170500', 'mfin_c13b_export_header_period'),
    ('20261025170600', 'mfin_c14_import_center_staged'),
    ('20261025170700', 'mfin_c14c_old_import_open_ar_duplicates'),
    ('20261025170800', 'mfin_c14b1_import_presets_and_mappings'),
    ('20261025170900', 'mfin_c14b0_revoke_post_opening_balances'),
    ('20261025171000', 'mfin_c14b2_account_crosswalk'),
    ('20261025171100', 'mfin_c14b3_opening_tb_staged'),
    ('20261025171200', 'mfin_c14b4_migration_wizard'),
    ('20261025171300', 'mfin_c14b5_migration_signoff'),
    ('20261025171400', 'mfin_c14b1s_source_presets'),
    ('20261025171500', 'mfin_c14b7a_posting_date'),
    ('20261025171600', 'mfin_c14b7b_reversal_dates'),
    ('20261025171700', 'mfin_c14b7c_import_true_dates'),
    ('20261025171800', 'mfin_c14b6f_import_center_flag'),
    ('20261025171900', 'mfin_c16_1_document_period_covers'),
    ('20261025172000', 'mfin_c16_2_org_today'),
    ('20261025172100', 'mfin_c16_3_migration_run_commit_lock'),
    ('20261025172200', 'mfin_c16_4_missing_integrity_rules'),
    ('20261025172300', 'mfin_c16_5_dormant_cross_app_grants_off'),
    ('20261025172400', 'mfin_c14b6_retire_old_import');

do $$
begin
  if to_regclass('supabase_migrations.schema_migrations') is null then
    raise exception 'migration record rollback: supabase_migrations.schema_migrations not found. Nothing was changed.';
  end if;
end $$;

delete from supabase_migrations.schema_migrations s using c_record c where s.version = c.version and s.name = c.name;

do $$
begin
  if exists (select 1 from supabase_migrations.schema_migrations s join c_record c on c.version = s.version) then
    raise exception 'migration record rollback: a version is still recorded (under another name?). Nothing was changed.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
