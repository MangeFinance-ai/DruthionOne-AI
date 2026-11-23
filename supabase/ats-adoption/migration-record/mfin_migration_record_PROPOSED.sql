-- Druthion One / MFin — the migrations record: mark the 24 hand-applied ats-adoption files as applied.
-- Rollback: supabase/ats-adoption/migration-record/mfin_migration_record_PROPOSED_rollback.sql
-- Read-only check (run FIRST, then again after): supabase/ats-adoption/migration-record/mfin_migration_record_VERIFY.sql
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. It writes ONLY supabase_migrations.schema_migrations
--    (24 rows, version + name); it runs none of the files and changes no MFIN object.
-- ⚠️ The copies it records are staged in supabase/ats-adoption/migration-record/migrations/ (and rollbacks/), NOT in
--    supabase/migrations/. Move them there (git mv, byte for byte) only after the owner confirms these inserts ran —
--    otherwise a `supabase db push` would try to run already-applied files (their preflights refuse, but it would fail).
--
-- What `supabase migration repair --status applied <version>` does, in one reviewed transaction, for all 24 at once.
-- ON CONFLICT (version) DO NOTHING: re-running it is harmless.
--
-- Every file applied to production by hand, in the actual apply order (owner, 2026-10-25). Versions start above
-- 20261025170000: production holds 14 migrations applied on 2026-10-25 by teammates, the newest 20261025152055, none of them in
-- MFIN-uday (C16_DRIFT #22). One version per file:
--    1  C10      20261025170100_mfin_c10_document_vault.sql   ← mfin_c10_01_document_vault_PROPOSED.sql (md5 fdeb33fa7b7288f68a4fb471ee99c51c)
--    2  C2b      20261025170200_mfin_c2b_role_application_mfin.sql   ← mfin_c2b_01_role_application_mfin_APPLIED.sql (md5 933d1e1751b5c8b9b02cb0367a8477d3)
--    3  C10b     20261025170300_mfin_c10b_download_grants_and_vault_folders.sql   ← mfin_c10b_01_download_grants_and_vault_folders_PROPOSED.sql (md5 076ae83e6f9000f8508d31a48da2588c)
--    4  C13      20261025170400_mfin_c13_reports.sql   ← mfin_c13_01_reports_PROPOSED.sql (md5 252c76fc3df984f2d9dbbb4fe673e4a6)
--    5  C13b     20261025170500_mfin_c13b_export_header_period.sql   ← mfin_c13b_01_export_header_period_PROPOSED.sql (md5 6eb9115cc40502577c007406908976f0)
--    6  C14      20261025170600_mfin_c14_import_center_staged.sql   ← mfin_c14_01_import_center_staged_PROPOSED.sql (md5 12645525b0ba4448aa9174b30a67ade0)
--    7  C14c     20261025170700_mfin_c14c_old_import_open_ar_duplicates.sql   ← mfin_c14c_01_old_import_open_ar_duplicates_PROPOSED.sql (md5 4f60d4e0f3c3a6bc44f929b8e42abf55)
--    8  C14b-1   20261025170800_mfin_c14b1_import_presets_and_mappings.sql   ← mfin_c14b1_01_import_presets_and_mappings_PROPOSED.sql (md5 7058f7edf2d88ffa2b0fcdf381d5213f)
--    9  C14b-0   20261025170900_mfin_c14b0_revoke_post_opening_balances.sql   ← mfin_c14b0_01_revoke_post_opening_balances_PROPOSED.sql (md5 4b0d49732c7f52334827133ef5957d95)
--   10  C14b-2   20261025171000_mfin_c14b2_account_crosswalk.sql   ← mfin_c14b2_01_account_crosswalk_PROPOSED.sql (md5 81e2c2e069611ec49b73662dde7417e1)
--   11  C14b-3   20261025171100_mfin_c14b3_opening_tb_staged.sql   ← mfin_c14b3_01_opening_tb_staged_PROPOSED.sql (md5 6ec45f77d9e618bb67e6f864e1b5d135)
--   12  C14b-4   20261025171200_mfin_c14b4_migration_wizard.sql   ← mfin_c14b4_01_migration_wizard_PROPOSED.sql (md5 c0aafb67ccf3705833ec06166ea77a04)
--   13  C14b-5   20261025171300_mfin_c14b5_migration_signoff.sql   ← mfin_c14b5_01_migration_signoff_PROPOSED.sql (md5 b9d3517c34e2cb961b0b41717f52359d)
--   14  C14b-1s  20261025171400_mfin_c14b1s_source_presets.sql   ← mfin_c14b1s_01_source_presets_PROPOSED.sql (md5 28a664f4eaeaa5f0e2b8052914219ffd)
--   15  C14b-7a  20261025171500_mfin_c14b7a_posting_date.sql   ← mfin_c14b7a_01_posting_date_PROPOSED.sql (md5 0fcbfcc862e25a72b7529be811015cba)
--   16  C14b-7b  20261025171600_mfin_c14b7b_reversal_dates.sql   ← mfin_c14b7b_01_reversal_dates_PROPOSED.sql (md5 71a6f4046c366c13557cabeda4a428c2)
--   17  C14b-7c  20261025171700_mfin_c14b7c_import_true_dates.sql   ← mfin_c14b7c_01_import_true_dates_PROPOSED.sql (md5 b9d1df0d6bb3b1c095630972e4339a2d)
--   18  C14b-6f  20261025171800_mfin_c14b6f_import_center_flag.sql   ← mfin_c14b6f_01_import_center_flag_PROPOSED.sql (md5 09ca9d819ac1a725d2665708752cd61b)
--   19  C16-1    20261025171900_mfin_c16_1_document_period_covers.sql   ← mfin_c16_1_01_document_period_covers_PROPOSED.sql (md5 cf81ead465f110734e2ecb72706b5e93)
--   20  C16-2    20261025172000_mfin_c16_2_org_today.sql   ← mfin_c16_2_01_org_today_PROPOSED.sql (md5 1bf8a8ea4492211a148e76fac8f40394)
--   21  C16-3    20261025172100_mfin_c16_3_migration_run_commit_lock.sql   ← mfin_c16_3_01_migration_run_commit_lock_PROPOSED.sql (md5 111dd5d2422bf0ae338c2f7c6ca288ea)
--   22  C16-4    20261025172200_mfin_c16_4_missing_integrity_rules.sql   ← mfin_c16_4_01_missing_integrity_rules_PROPOSED.sql (md5 8115a892bc0743bf0b89d53dde1be934)
--   23  C16-5    20261025172300_mfin_c16_5_dormant_cross_app_grants_off.sql   ← mfin_c16_5_01_dormant_cross_app_grants_off_PROPOSED.sql (md5 fe26493f26f4fe748c6f34591d5ffced)
--   24  C14b-6   20261025172400_mfin_c14b6_retire_old_import.sql   ← mfin_c14b6_01_retire_old_import_PROPOSED.sql (md5 8e9a138f4dc13a33db30aadbcfa5ed70)
--   Rows store no statements (like a version-only repair); the staged files are the record of what ran.
--
-- Preflight (raises a named error, nothing written): the table exists with version/name; none of the 24 versions and
-- none of the 24 names is already recorded (under any version or name); nothing is recorded above 20261025170000; and every
-- piece's own objects are live (one check per piece below), so a version is never recorded for a file that is not
-- applied. A WARNING (not a refusal) lists any version newer than 20261025152055 — someone applied another migration after
-- this was built; the record still sorts after it.

begin;

create temporary table c_record (version text primary key, name text not null, piece text not null, live boolean) on commit drop;
insert into c_record (version, name, piece, live) values
  ('20261025170100', 'mfin_c10_document_vault', 'C10', to_regclass('mfin.document') is not null and exists (select 1 from mfin.migration_grant_ledger where migration_code = 'C10')),
  ('20261025170200', 'mfin_c2b_role_application_mfin', 'C2b', (select count(distinct r.role_code::text) from admin.role_application ra join admin.role r on r.role_id = ra.role_id join admin.application a on a.application_id = ra.application_id where a.application_code = 'MFIN' and ra.status and r.role_code::text in ('ACCOUNTANT', 'AUDITOR', 'CONTROLLER', 'OWNER')) = 4),
  ('20261025170300', 'mfin_c10b_download_grants_and_vault_folders', 'C10b', exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'document_folder' and column_name = 'deleted_at') and exists (select 1 from mfin.migration_grant_ledger where migration_code = 'C10b')),
  ('20261025170400', 'mfin_c13_reports', 'C13', to_regprocedure('mfin.fn_mfin_report_export(text,jsonb)') is not null and to_regprocedure('mfin.fn_mfin_bank_recon_report(jsonb)') is not null),
  ('20261025170500', 'mfin_c13b_export_header_period', 'C13b', (select md5(prosrc) from pg_proc where oid = to_regprocedure('mfin.fn_mfin_report_export(text,jsonb)')) <> '10bf1a54710fc4e8c9e7f654e8dc9c7d'),
  ('20261025170600', 'mfin_c14_import_center_staged', 'C14', to_regclass('mfin.import_stage_job') is not null and exists (select 1 from mfin.migration_grant_ledger where migration_code = 'C14')),
  ('20261025170700', 'mfin_c14c_old_import_open_ar_duplicates', 'C14c', (select md5(prosrc) from pg_proc where oid = to_regprocedure('mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)')) <> 'f61d6b75ba004274262b1d598fc033b8'),
  ('20261025170800', 'mfin_c14b1_import_presets_and_mappings', 'C14b-1', to_regclass('mfin.import_preset') is not null and to_regclass('mfin.import_mapping') is not null),
  ('20261025170900', 'mfin_c14b0_revoke_post_opening_balances', 'C14b-0', not has_function_privilege('authenticated', 'mfin.fn_mfin_post_opening_balances(jsonb)', 'execute')),
  ('20261025171000', 'mfin_c14b2_account_crosswalk', 'C14b-2', to_regclass('mfin.account_crosswalk') is not null),
  ('20261025171100', 'mfin_c14b3_opening_tb_staged', 'C14b-3', exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'import_stage_job' and column_name = 'as_of_date') and exists (select 1 from mfin.migration_grant_ledger where migration_code = 'C14b3')),
  ('20261025171200', 'mfin_c14b4_migration_wizard', 'C14b-4', to_regclass('mfin.migration_run') is not null),
  ('20261025171300', 'mfin_c14b5_migration_signoff', 'C14b-5', exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'migration_run' and column_name = 'completed_at') and exists (select 1 from mfin.migration_grant_ledger where migration_code = 'C14b5')),
  ('20261025171400', 'mfin_c14b1s_source_presets', 'C14b-1s', (select count(*) from mfin.import_preset where source_system in ('TALLY', 'QBO', 'QBD', 'NETSUITE', 'XERO', 'BILLCOM')) = 34),
  ('20261025171500', 'mfin_c14b7a_posting_date', 'C14b-7a', exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'ar_invoice' and column_name = 'posting_date')),
  ('20261025171600', 'mfin_c14b7b_reversal_dates', 'C14b-7b', (select prosrc from pg_proc where oid = to_regprocedure('mfin.fn_mfin_void_ar_invoice(jsonb)')) like '%i.posting_date%'),
  ('20261025171700', 'mfin_c14b7c_import_true_dates', 'C14b-7c', (select prosrc from pg_proc where oid = to_regprocedure('mfin.fn_mfin_import_stage_core(text,text,jsonb,boolean)')) like '%mfin.import_posting_date%'),
  ('20261025171800', 'mfin_c14b6f_import_center_flag', 'C14b-6f', exists (select 1 from admin.application_interface where interface_code = 'MFIN_ADM_IMPORT' and status and component_key = 'mfin.administration.import_center')),
  ('20261025171900', 'mfin_c16_1_document_period_covers', 'C16-1', to_regprocedure('mfin.fn_mfin_guard_document_period()') is not null and (select count(*) from pg_trigger where not tgisinternal and tgname in ('trg_mfin_ar_invoice_posting_period', 'trg_mfin_ap_invoice_posting_period')) = 2),
  ('20261025172000', 'mfin_c16_2_org_today', 'C16-2', to_regprocedure('mfin.fn_mfin_org_today(bigint)') is not null and (select md5(prosrc) from pg_proc where oid = to_regprocedure('mfin.fn_mfin_import_center_job_params(text,jsonb,bigint)')) = '47686c19af3fd2bf95418631254737f2'),
  ('20261025172100', 'mfin_c16_3_migration_run_commit_lock', 'C16-3', (select md5(prosrc) from pg_proc where oid = to_regprocedure('mfin.fn_mfin_guard_migration_lock()')) = '19885dc8f99658fa51524c6a638682bb'),
  ('20261025172200', 'mfin_c16_4_missing_integrity_rules', 'C16-4', exists (select 1 from pg_constraint where conname = 'role_interface_privilege_role_interface_privilege_key') and exists (select 1 from pg_constraint where conname = 'account_posting_semantics_chk' and conrelid = 'mfin.account'::regclass) and to_regclass('mfin.ar_invoice_line_number_uq') is not null and to_regclass('mfin.ap_invoice_line_number_uq') is not null),
  ('20261025172300', 'mfin_c16_5_dormant_cross_app_grants_off', 'C16-5', case when to_regclass('mfin.grant_status_ledger') is null then false else (xpath('/row/n/text()', query_to_xml('select count(*) as n from mfin.grant_status_ledger where change_code = ''C16-5''', false, true, '')))[1]::text = '369' end),
  ('20261025172400', 'mfin_c14b6_retire_old_import', 'C14b-6', not has_function_privilege('authenticated', 'mfin.fn_mfin_import_run(text,text,jsonb,boolean)', 'execute'));

do $$
declare v_bad text;
begin
  if to_regclass('supabase_migrations.schema_migrations') is null then
    raise exception 'migration record preflight: supabase_migrations.schema_migrations not found. Nothing was changed.';
  end if;
  if (select count(*) from information_schema.columns where table_schema = 'supabase_migrations' and table_name = 'schema_migrations'
      and column_name in ('version', 'name')) <> 2 then
    raise exception 'migration record preflight: schema_migrations has no version/name columns. Nothing was changed.';
  end if;
  select string_agg(column_name, ', ') into v_bad from information_schema.columns
  where table_schema = 'supabase_migrations' and table_name = 'schema_migrations' and column_name not in ('version', 'name')
    and is_nullable = 'NO' and column_default is null;
  if v_bad is not null then raise exception 'migration record preflight: schema_migrations requires column(s) %. Nothing was changed.', v_bad; end if;
  select string_agg(s.version || ' ' || coalesce(s.name, 'NULL'), '; ' order by s.version) into v_bad
  from supabase_migrations.schema_migrations s
  where s.version in (select version from c_record) or s.name in (select name from c_record);
  if v_bad is not null then
    raise exception 'migration record preflight: already recorded (one of these versions or names): %. Nothing was changed.', v_bad;
  end if;
  select string_agg(s.version || ' ' || coalesce(s.name, 'NULL'), '; ' order by s.version) into v_bad
  from supabase_migrations.schema_migrations s where s.version > '20261025170000';
  if v_bad is not null then
    raise exception 'migration record preflight (history moved on): recorded above 20261025170000: %. These versions must sort after every other migration; re-number them. Nothing was changed.', v_bad;
  end if;
  select string_agg(s.version || ' ' || coalesce(s.name, 'NULL'), '; ' order by s.version) into v_bad
  from supabase_migrations.schema_migrations s where s.version > '20261025152055';
  if v_bad is not null then
    raise warning 'migration record: migration(s) newer than 20261025152055 were applied after this record was built: %. Recording anyway (they sort before it); add them to C16_DRIFT.', v_bad;
  end if;
  select string_agg(piece, ', ' order by version) into v_bad from c_record where live is not true;
  if v_bad is not null then raise exception 'migration record preflight: not live, so not recorded: %. Nothing was changed.', v_bad; end if;
end $$;

insert into supabase_migrations.schema_migrations (version, name)
select version, name from c_record order by version
on conflict (version) do nothing;

do $$
begin
  if (select count(*) from supabase_migrations.schema_migrations s join c_record c on c.version = s.version and c.name = s.name) <> 24 then
    raise exception 'migration record postcheck: expected all 24 versions recorded.';
  end if;
  raise notice 'Migration record: 24 versions recorded (20261025170100 … 20261025172400). Now move the staged copies into supabase/migrations/.';
end $$;

notify pgrst, 'reload schema';

commit;
