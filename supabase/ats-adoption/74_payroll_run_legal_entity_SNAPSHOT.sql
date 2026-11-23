-- SNAPSHOT for file 74. READ-ONLY. Run BEFORE applying and paste the output.
-- 1. file 73 is applied, this file is not (expected: 1, 0; the ledger latest is older than 20261119074000)
select (select count(*) from supabase_migrations.schema_migrations where version = '20261119073000') as file73_applied,
       (select count(*) from supabase_migrations.schema_migrations where version = '20261119074000') as file74_applied,
       (select max(version) from supabase_migrations.schema_migrations) as ledger_latest,
       (select max(version) from supabase_migrations.schema_migrations) < '20261119074000' as file_is_newer;
-- 2. the three functions to be replaced are the baselines (expected: overloads 1 and md5_matches true on every row; prosecdef true)
with base(fn, expected) as (values
  ('fn_wfo_generate_payroll_run','779982c5e2744b08234e565dd194149d'), ('fn_wfo_approve_payroll_run','43c8328f46fee0beabf3411141fad098'), ('fn_payroll_readiness','82e918054b7adfcacf31458b40485a6b'))
select 'wfo.' || b.fn as fn, count(p.oid) as overloads, bool_and(md5(p.prosrc) = b.expected) as md5_matches, bool_and(p.prosecdef) as prosecdef, min(p.proconfig::text) as proconfig
from base b left join pg_proc p on p.pronamespace = 'wfo'::regnamespace and p.proname = b.fn group by b.fn, b.expected order by 1;
-- 3. nothing from this file exists yet (expected: 0, 0, 0, 0)
select (select count(*) from pg_proc where pronamespace = 'wfo'::regnamespace and proname in ('fn_wfo_generate_payroll_run_for_entity','fn_wfo_require_run_entity')) as functions,
       (select count(*) from pg_trigger where tgrelid = 'wfo.wfo_payroll_run'::regclass and tgname = 'trg_wfo_20_run_entity_required') as triggers,
       (select count(*) from pg_indexes where schemaname = 'wfo' and indexname = 'wfo_payroll_run_entity_month_uq') as indexes,
       (select count(*) from supabase_migrations.schema_migrations where version = '20261119074000') as ledger_row;
-- 4. the two file 41 triggers are on the run table (expected: 2)
select count(*) as entity_triggers from pg_trigger where tgrelid = 'wfo.wfo_payroll_run'::regclass and not tgisinternal and tgname in ('trg_wfo_00_entity_in_org','trg_wfo_10_entity_currency');
-- 5. the columns the file writes exist (expected: present = true on every row)
select x.t, x.c, exists (select 1 from information_schema.columns k where k.table_schema = split_part(x.t, '.', 1) and k.table_name = split_part(x.t, '.', 2) and k.column_name = x.c) as present
from (values ('wfo.wfo_payroll_run','legal_entity_uuid'), ('wfo.wfo_payslip','legal_entity_uuid'), ('wfo.wfo_payslip_earning','legal_entity_uuid'), ('wfo.wfo_payslip_deduction','legal_entity_uuid'),
             ('wfo.wfo_employee_compensation','currency_code'), ('wfo.wfo_payroll_component_config','currency_code')) as x(t, c) order by 1, 2;
-- 6. PREVIEW 1: active employees with no legal entity, by organization (informational; they are left out of a run until HR assigns one)
select organization_id, count(*) as without_entity from wfo.wfo_employee where employment_status = 'active' and legal_entity_uuid is null group by 1 order by 1;
-- 7. PREVIEW 2: organizations with exactly one ACTIVE legal entity (the old generate call keeps working only for these)
select organization_id, count(*) as active_entities, min(legal_entity_code) as entity from mfin.legal_entity where upper(status) = 'ACTIVE' group by 1 order by 1;
-- 8. PREVIEW 3: people whose pay in force is in a currency other than their entity's (they would be skipped and counted; expected: none you did not already know about)
select e.organization_id, e.employee_number, le.legal_entity_code as entity, btrim(le.functional_currency_code) as entity_currency, btrim(c.currency_code) as pay_currency
from wfo.wfo_employee e join mfin.legal_entity le on le.id = e.legal_entity_uuid
join wfo.wfo_employee_compensation c on c.employee_id = e.employee_id and c.status = true and c.effective_from <= current_date and (c.effective_to is null or c.effective_to >= current_date)
where e.employment_status = 'active' and nullif(btrim(c.currency_code), '') is not null and btrim(c.currency_code) <> btrim(le.functional_currency_code) order by 1, 2;
-- 9. the existing runs (informational): the nine legacy runs keep NO entity; this file does not touch them
select status, count(*) as runs, count(legal_entity_uuid) as with_entity from wfo.wfo_payroll_run group by 1 order by 1;
