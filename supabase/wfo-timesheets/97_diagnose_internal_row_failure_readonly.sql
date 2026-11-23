-- READ ONLY: evidence for the INTERNAL / Administration save failure.
-- Compare returned definitions and md5 values with these repository sources:
--   fn_save_my_timesheet: supabase/migrations/20261014232919_wfo_fn_save_my_timesheet_v2.sql
--   fn_replace_timesheet_entries: supabase/migrations/20261014232902_wfo_timesheet_entries_helper_fn.sql
--   entry guard: supabase/migrations/20261014223257_wfo_functions_use_mfin_project_1.sql
--   fn_my_timesheet / fn_team_timesheets: supabase/migrations/20261014233128_wfo_functions_use_mfin_project_2.sql
--   project FK and trigger re-enable: supabase/migrations/20261014233221_wfo_fk_to_mfin_project_and_reenable_triggers.sql
-- Root cause (confirmed by the live check): the frontend serialized the
-- INTERNAL selector's null project id as the string "null". The frontend fix
-- preserves JSON null. Live project_id is already nullable, and the helper
-- signature below exists; do not apply the superseded column migration.
-- The former preflight incorrectly checked a function with to_regclass,
-- which resolves relations only. Function existence checks must use
-- to_regprocedure('schema.function(type,...)').

-- Live fingerprints supplied 2026-10-21, with corresponding repository source:
-- wfo.fn_my_timesheet(date)                                   495550960c0a5ebbc98d42672ad0a931
--   supabase/migrations/20261014233128_wfo_functions_use_mfin_project_2.sql
-- wfo.fn_save_my_timesheet(date,jsonb,text)                   835ccb094b500acb5b67c2794603ca9a
--   supabase/migrations/20261014232919_wfo_fn_save_my_timesheet_v2.sql
-- wfo.fn_submit_my_timesheet(date)                            d18fcedb071035c67c8ecb8a6c32b72e
--   supabase/wfo-timesheets/01_wfo_project_timesheet.sql
-- wfo.fn_replace_timesheet_entries(uuid,jsonb,bigint,uuid)    8b6d2fa208b9ce088dc77a39e37541ec
--   supabase/migrations/20261014232902_wfo_timesheet_entries_helper_fn.sql
-- wfo.wfo_timesheet_entry.project_id attnotnull=false.

-- 1. Save helper, writer, read and submit functions: fingerprint and full live source.
select n.nspname as function_schema, p.proname,
       pg_get_function_identity_arguments(p.oid) as identity_arguments,
       p.prosecdef as security_definer, p.proconfig as function_settings,
       md5(pg_get_functiondef(p.oid)) as function_md5,
       pg_get_functiondef(p.oid) as function_definition
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where p.oid in (
  to_regprocedure('wfo.fn_save_my_timesheet(date,jsonb,text)'),
  to_regprocedure('wfo.fn_replace_timesheet_entries(uuid,jsonb,bigint,uuid)'),
  to_regprocedure('wfo.fn_my_timesheet(date)'),
  to_regprocedure('wfo.fn_submit_my_timesheet(date)'),
  to_regprocedure('wfo.fn_wfo_timesheet_entry_guard()'),
  to_regprocedure('wfo.fn_wfo_timesheet_entry_total()'),
  to_regprocedure('wfo.fn_wfo_timesheet_guard()'),
  to_regprocedure('wfo.fn_wfo_timesheet_record_history()'),
  to_regprocedure('wfo.fn_wfo_operations_stamp_audit()'),
  to_regprocedure('wfo.fn_wfo_timesheet_history_immutable()')
)
order by p.proname;

-- 1b. List every helper overload by exact identity signature. This makes
-- drift visible even when the expected signature is absent.
select n.nspname as function_schema, p.oid::regprocedure as function_signature,
       md5(pg_get_functiondef(p.oid)) as function_md5,
       pg_get_functiondef(p.oid) as function_definition
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'wfo' and p.proname = 'fn_replace_timesheet_entries'
order by p.oid::regprocedure::text;

-- 2. Every trigger currently installed on the three timesheet tables, with function fingerprint/source.
select tn.nspname as table_schema, t.relname as table_name, tr.tgname,
       tr.tgenabled, pg_get_triggerdef(tr.oid, true) as trigger_definition,
       pn.nspname as function_schema, p.proname as function_name,
       md5(pg_get_functiondef(p.oid)) as function_md5,
       pg_get_functiondef(p.oid) as function_definition
from pg_trigger tr join pg_class t on t.oid = tr.tgrelid
join pg_namespace tn on tn.oid = t.relnamespace
join pg_proc p on p.oid = tr.tgfoid join pg_namespace pn on pn.oid = p.pronamespace
where not tr.tgisinternal and tn.nspname = 'wfo'
  and t.relname in ('wfo_timesheet','wfo_timesheet_entry','wfo_timesheet_history')
order by t.relname, tr.tgname;

-- 3. Live wfo_timesheet_entry columns, nullability, defaults and precision.
select ordinal_position, column_name, data_type, udt_name, is_nullable,
       column_default, numeric_precision, numeric_scale
from information_schema.columns
where table_schema = 'wfo' and table_name = 'wfo_timesheet_entry'
order by ordinal_position;

-- 4. Constraints and foreign keys on the entries table.
select con.conname, con.contype, con.convalidated,
       pg_get_constraintdef(con.oid, true) as definition
from pg_constraint con
where con.conrelid = to_regclass('wfo.wfo_timesheet_entry')
order by con.contype, con.conname;

-- 5. Explicit nullability and write-path summary. No row data is read.
select a.attname as column_name, a.attnotnull,
       (select count(*) from pg_trigger tr where tr.tgrelid = a.attrelid and not tr.tgisinternal) as user_trigger_count
from pg_attribute a
where a.attrelid = to_regclass('wfo.wfo_timesheet_entry')
  and a.attname = 'project_id' and a.attnum > 0 and not a.attisdropped;
