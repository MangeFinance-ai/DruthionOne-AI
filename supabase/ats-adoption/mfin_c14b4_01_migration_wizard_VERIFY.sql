-- Read-only verify for mfin_c14b4_01_migration_wizard_PROPOSED.sql. Selects only.
-- Query 0 runs before applying (expect 240ce503…); 1-4 read what C14b-4 creates, so they only work afterwards.

-- 0. The hook C14b-4 replaces.
select md5(prosrc) as job_params_md5 from pg_proc where oid = to_regprocedure('mfin.fn_mfin_import_center_job_params(text,jsonb,bigint)');

-- ── After applying ─────────────────────────────────────────────────────────

-- 1. Objects: the five RPCs for authenticated, helpers for nobody; the two tables with RLS and SELECT only.
select p.oid::regprocedure as signature, p.prosecdef, has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute,
       has_function_privilege('anon', p.oid, 'execute') as anon_can_execute
from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname like 'fn_mfin_migration%' order by 1;
select c.relname, c.relrowsecurity, (select count(*) from pg_policies where schemaname = 'mfin' and tablename = c.relname) as policies,
       has_table_privilege('authenticated', c.oid, 'insert') as auth_insert
from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'mfin' and c.relname in ('migration_run', 'migration_source_tb_line');

-- 2. Every run, with its typed totals and current source trial balance.
select r.organization_id, to_jsonb(ab) ->> 'book_code' as book_code, r.id as run_id, r.status, r.cutover_date, r.version,
       r.source_tb_debits, r.source_tb_credits, r.source_ar_total, r.source_ap_total, r.source_tb_version,
       (select count(*) from mfin.migration_source_tb_line l where l.run_id = r.id and l.tb_version = r.source_tb_version) as source_lines,
       (select sum(l.debit) from mfin.migration_source_tb_line l where l.run_id = r.id and l.tb_version = r.source_tb_version) as file_debits,
       (select sum(l.credit) from mfin.migration_source_tb_line l where l.run_id = r.id and l.tb_version = r.source_tb_version) as file_credits
from mfin.migration_run r join mfin.accounting_book ab on ab.id = r.accounting_book_id order by 1, 2;

-- 3. The live Compare of every run: which checks pass (each must be exactly 0.00).
select r.organization_id, r.id as run_id, r.status, c ->> 'allZero' as all_zero,
       c -> 'checks' -> 'a' ->> 'pass' as a_trial_balance, c -> 'checks' -> 'a' ->> 'totalAbsoluteDifference' as a_total_abs_difference,
       jsonb_array_length(c -> 'checks' -> 'a' -> 'unmapped') as a_unmapped_lines,
       c -> 'checks' -> 'b' ->> 'pass' as b_ar, c -> 'checks' -> 'b' as b_detail,
       c -> 'checks' -> 'c' ->> 'pass' as c_ap, c -> 'checks' -> 'c' as c_detail,
       c -> 'checks' -> 'd' as d_3900, c -> 'checks' -> 'e' as e_debits_credits
from mfin.migration_run r cross join lateral mfin.fn_mfin_migration_compare_core(r.id) c order by 1;

-- 4. Each run's imports, and the audit trail.
select j.migration_run_id, j.import_type, j.status, count(*) as jobs from mfin.import_stage_job j where j.migration_run_id is not null group by 1, 2, 3 order by 1, 2, 3;
select organization_id, occurred_at, event_type, entity_id as run_id, actor, detail from mfin.audit_event where event_type like 'MIGRATION_%' order by occurred_at desc limit 50;
