-- READ-ONLY. What supabase_migrations.schema_migrations holds now. Selects only.
-- Run before mfin_migration_record_PROPOSED.sql (expect 20261025152055 as the last version and none of the 24 below),
-- and after it (expect all 24).

-- 1. Columns of the table (the record file writes version and name only).
select column_name, data_type, is_nullable, column_default from information_schema.columns
where table_schema = 'supabase_migrations' and table_name = 'schema_migrations' order by ordinal_position;

-- 2. The last 15 recorded versions, newest first.
select version, name from supabase_migrations.schema_migrations order by version desc limit 15;

-- 3. The 24 versions this record adds: recorded or not, and under which name.
select c.version, c.name as expected_name, s.name as recorded_name,
       case when s.version is null then 'not recorded' when s.name = c.name then 'recorded' else 'DIFFERENT NAME' end as state
from (values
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
    ('20261025172400', 'mfin_c14b6_retire_old_import')
) as c(version, name)
left join supabase_migrations.schema_migrations s on s.version = c.version
order by c.version;

-- 4. Anything recorded after 20261025152055 that is not one of the 24 (expect none). Up to 20261025170000 the record only warns;
--    above it, it refuses.
select version, name, case when version > '20261025170000' then 'REFUSES the record' else 'warning only' end as effect
from supabase_migrations.schema_migrations
where version > '20261025152055' and version not between '20261025170100' and '20261025172400' order by version;

-- 5. Any of the 24 names recorded under another version (expect none; the record refuses).
select s.version, s.name from supabase_migrations.schema_migrations s
where s.name in (
    'mfin_c10_document_vault',
    'mfin_c2b_role_application_mfin',
    'mfin_c10b_download_grants_and_vault_folders',
    'mfin_c13_reports',
    'mfin_c13b_export_header_period',
    'mfin_c14_import_center_staged',
    'mfin_c14c_old_import_open_ar_duplicates',
    'mfin_c14b1_import_presets_and_mappings',
    'mfin_c14b0_revoke_post_opening_balances',
    'mfin_c14b2_account_crosswalk',
    'mfin_c14b3_opening_tb_staged',
    'mfin_c14b4_migration_wizard',
    'mfin_c14b5_migration_signoff',
    'mfin_c14b1s_source_presets',
    'mfin_c14b7a_posting_date',
    'mfin_c14b7b_reversal_dates',
    'mfin_c14b7c_import_true_dates',
    'mfin_c14b6f_import_center_flag',
    'mfin_c16_1_document_period_covers',
    'mfin_c16_2_org_today',
    'mfin_c16_3_migration_run_commit_lock',
    'mfin_c16_4_missing_integrity_rules',
    'mfin_c16_5_dormant_cross_app_grants_off',
    'mfin_c14b6_retire_old_import'
) and s.version not between '20261025170100' and '20261025172400';
