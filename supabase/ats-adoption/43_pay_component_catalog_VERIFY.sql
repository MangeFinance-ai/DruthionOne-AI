-- READ-ONLY verification for file 43 (pay_component_catalog, ledger 20261112120000). Run AFTER applying it. Also run 43_..._SNAPSHOT.sql before and after (identical output expected).

-- 1. The history starts complete: one baseline row per existing compensation line (the two numbers must be equal).
select (select count(*) from wfo.wfo_compensation_change where event = 'baseline') as baseline_rows, (select count(*) from wfo.wfo_employee_compensation) as compensation_lines;

-- 2. Components by category and method as stored today (nothing was rewritten: categories are still earning and deduction, codes are still empty until C12).
select component_category, calculation_method, count(*) as rows, count(code) as with_code from wfo.wfo_payroll_component_config group by 1, 2 order by 1, 2;

-- 3. The two replaced CHECKs: the old definitions (saved for the rollback) and the new ones.
select table_name, constraint_name, definition from wfo.c6_check_backup order by 2;
select conname, pg_get_constraintdef(oid) as definition from pg_constraint where conrelid = 'wfo.wfo_payroll_component_config'::regclass and contype = 'c' and conname in ('wfo_payroll_component_config_category_chk', 'wfo_payroll_component_config_method_chk');

-- 4. Compensation lines whose currency differs from their person's legal entity currency. Existing rows are not changed by the file; this lists any that would now be refused if edited.
select c.employee_id, e.employee_number, btrim(c.currency_code) as line_currency, le.legal_entity_code, le.functional_currency_code as entity_currency
from wfo.wfo_employee_compensation c join wfo.wfo_employee e on e.employee_id = c.employee_id join mfin.legal_entity le on le.id = e.legal_entity_uuid
where btrim(c.currency_code) <> btrim(le.functional_currency_code) order by e.employee_number;

-- 5. Grants: functions executable by authenticated only; the history and the backup table readable by nobody (all expected values in the comment).
select p.oid::regprocedure as function, p.prosecdef as security_definer, has_function_privilege('authenticated', p.oid, 'execute') as authenticated_exec,
       has_function_privilege('anon', p.oid, 'execute') as anon_exec
from pg_proc p where p.oid in ('wfo.fn_pay_component_save(bigint,jsonb)'::regprocedure, 'wfo.fn_pay_component_set_active(bigint,uuid,boolean)'::regprocedure, 'wfo.fn_pay_components_list(bigint,uuid,text)'::regprocedure);
select has_table_privilege('authenticated', 'wfo.wfo_compensation_change', 'select') as history_readable, has_table_privilege('authenticated', 'wfo.c6_check_backup', 'select') as backup_readable;

-- 6. Triggers: expected one each of history, currency guard, component version guard, immutable.
select tgname, count(*) as tables from pg_trigger where not tgisinternal and tgname in ('trg_wfo_compensation_history', 'trg_wfo_compensation_currency_guard', 'trg_wfo_component_version_guard', 'trg_wfo_compensation_change_immutable') group by 1 order by 1;

-- 7. The ledger row.
select version, name from supabase_migrations.schema_migrations where version = '20261112120000';
