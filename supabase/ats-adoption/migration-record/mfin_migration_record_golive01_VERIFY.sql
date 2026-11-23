-- READ-ONLY. Run before mfin_migration_record_golive01_PROPOSED.sql (expect 20261025172400 as the last version and
-- 20261025172500 not recorded) and after it (expect it recorded, and the last version).

-- 1. The last 5 recorded versions, newest first.
select version, name from supabase_migrations.schema_migrations order by version desc limit 5;

-- 2. This record's row: recorded or not, and under which name; and its name under any other version (expect none).
select '20261025172500' as version, 'mfin_golive_01_admin_screens' as expected_name,
       (select name from supabase_migrations.schema_migrations where version = '20261025172500') as recorded_name,
       (select string_agg(version, ', ') from supabase_migrations.schema_migrations
        where name = 'mfin_golive_01_admin_screens' and version <> '20261025172500') as same_name_elsewhere;

-- 3. go-live 01 live: its ledger rows (expect 50).
select count(*) as golive01_ledger_rows from mfin.user_role_assignment_ledger where change_code = 'GOLIVE-01';
