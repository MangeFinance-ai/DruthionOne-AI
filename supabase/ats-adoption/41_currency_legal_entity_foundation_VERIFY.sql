-- READ-ONLY verification for file 41 (currency_legal_entity_foundation, ledger 20261112100000). Run AFTER applying it. Nothing here writes.
-- Also run 41_currency_legal_entity_foundation_SNAPSHOT.sql before and after: the counts and md5 lines must be identical.
-- Paste every result block back. Blocks 5 and 6 are lists FOR THE OWNER to act on; none of them is an error.

-- 1. Per table: total rows, rows with an entity, rows still without one. Expected (DB-FACTS 10 Nov): employees 58 in total, 0 NULL only where the organization has one entity;
--    runs 3, payslips 12, components 16 (components stay NULL on purpose: NULL means every entity).
select 'wfo_employee' as table_name, count(*) as total, count(legal_entity_uuid) as with_entity, count(*) - count(legal_entity_uuid) as without_entity from wfo.wfo_employee
union all select 'wfo_employee_compensation', count(*), count(legal_entity_uuid), count(*) - count(legal_entity_uuid) from wfo.wfo_employee_compensation
union all select 'wfo_payroll_component_config', count(*), count(legal_entity_uuid), count(*) - count(legal_entity_uuid) from wfo.wfo_payroll_component_config
union all select 'wfo_payroll_run', count(*), count(legal_entity_uuid), count(*) - count(legal_entity_uuid) from wfo.wfo_payroll_run
union all select 'wfo_payslip', count(*), count(legal_entity_uuid), count(*) - count(legal_entity_uuid) from wfo.wfo_payslip
union all select 'wfo_payslip_earning', count(*), count(legal_entity_uuid), count(*) - count(legal_entity_uuid) from wfo.wfo_payslip_earning
union all select 'wfo_payslip_deduction', count(*), count(legal_entity_uuid), count(*) - count(legal_entity_uuid) from wfo.wfo_payslip_deduction
union all select 'wfo_payroll_calendar', count(*), count(legal_entity_uuid), count(*) - count(legal_entity_uuid) from wfo.wfo_payroll_calendar
union all select 'wfo_payroll_authority', count(*), count(legal_entity_uuid), count(*) - count(legal_entity_uuid) from wfo.wfo_payroll_authority
union all select 'wfo_payroll_statutory_payment', count(*), count(legal_entity_uuid), count(*) - count(legal_entity_uuid) from wfo.wfo_payroll_statutory_payment
union all select 'wfo_payroll_statutory_filing', count(*), count(legal_entity_uuid), count(*) - count(legal_entity_uuid) from wfo.wfo_payroll_statutory_filing
order by 1;

-- 2. Must return 0 rows: a row whose entity belongs to another organization, or whose currency disagrees with its entity's.
select 'run' as kind, r.run_id::text as id, r.organization_id, r.currency_code, le.functional_currency_code as entity_currency
from wfo.wfo_payroll_run r join mfin.legal_entity le on le.id = r.legal_entity_uuid
where le.organization_id <> r.organization_id or btrim(r.currency_code) <> le.functional_currency_code
union all
select 'payslip', p.payslip_id::text, p.organization_id, p.currency_code, le.functional_currency_code
from wfo.wfo_payslip p join mfin.legal_entity le on le.id = p.legal_entity_uuid
where le.organization_id <> p.organization_id or btrim(p.currency_code) <> le.functional_currency_code
union all
select 'employee', e.employee_id::text, e.organization_id, null, le.functional_currency_code
from wfo.wfo_employee e join mfin.legal_entity le on le.id = e.legal_entity_uuid where le.organization_id <> e.organization_id;

-- 3. Must return 0 rows: a pay line whose currency differs from its run's (existing rows are not changed by the file; this reports any that already disagreed).
select 'earning' as line_kind, l.earning_id::text as id, l.currency_code as line_currency, r.currency_code as run_currency
from wfo.wfo_payslip_earning l join wfo.wfo_payslip p on p.payslip_id = l.payslip_id join wfo.wfo_payroll_run r on r.run_id = p.run_id where btrim(l.currency_code) <> btrim(r.currency_code)
union all
select 'deduction', l.deduction_id::text, l.currency_code, r.currency_code
from wfo.wfo_payslip_deduction l join wfo.wfo_payslip p on p.payslip_id = l.payslip_id join wfo.wfo_payroll_run r on r.run_id = p.run_id where btrim(l.currency_code) <> btrim(r.currency_code);

-- 4. Must return 0 rows for new data: runs whose lines use more than one currency.
select r.run_id, r.organization_id, string_agg(distinct btrim(c.currency_code), ', ') as currencies
from wfo.wfo_payroll_run r
join wfo.wfo_payslip p on p.run_id = r.run_id
join (select payslip_id, currency_code from wfo.wfo_payslip_earning union all select payslip_id, currency_code from wfo.wfo_payslip_deduction) c on c.payslip_id = p.payslip_id
group by r.run_id, r.organization_id having count(distinct btrim(c.currency_code)) > 1;

-- 5. THE BACKFILL LIST (for the owner): every employee still without a legal entity, with the entities of their organization to choose from. Org 178 is expected here (two entities).
select e.organization_id, e.employee_number, e.first_name || ' ' || e.last_name as employee, e.employment_status,
       (select string_agg(le.legal_entity_code || ' = ' || le.functional_currency_code || ' (' || le.id::text || ')', ' | ' order by le.legal_entity_code)
        from mfin.legal_entity le where le.organization_id = e.organization_id) as entities_to_choose_from
from wfo.wfo_employee e where e.legal_entity_uuid is null order by e.organization_id, e.employee_number;

-- 6. Rows the file deliberately left without an entity although their organization has exactly one: approved or published rows (never touched), or rows whose currency differs from the entity's.
select 'run' as kind, r.run_id::text as id, r.organization_id, r.status, btrim(r.currency_code) as row_currency, le.legal_entity_code, le.functional_currency_code as entity_currency
from wfo.wfo_payroll_run r
join (select organization_id from mfin.legal_entity group by organization_id having count(*) = 1) s on s.organization_id = r.organization_id
join mfin.legal_entity le on le.organization_id = s.organization_id
where r.legal_entity_uuid is null
union all
select 'compensation (rows)', count(*)::text, c.organization_id, null, null, le.legal_entity_code, le.functional_currency_code
from wfo.wfo_employee_compensation c join wfo.wfo_employee e on e.employee_id = c.employee_id join mfin.legal_entity le on le.id = e.legal_entity_uuid
where c.legal_entity_uuid is null group by c.organization_id, le.legal_entity_code, le.functional_currency_code;

-- 7. Entities with no functional currency (the payroll guards cannot compare these).
select id, organization_id, legal_entity_code, functional_currency_code from mfin.legal_entity where functional_currency_code is null;

-- 8. Statutory payments without a currency (must be 0).
select count(*) as payments_without_currency from wfo.wfo_payroll_statutory_payment where currency_code is null;

-- 9. Float money columns in wfo and mfin (file 41 changes none). Any row here becomes a numeric twin in a later file.
select table_schema, table_name, column_name, data_type from information_schema.columns
where table_schema in ('wfo', 'mfin') and data_type in ('real', 'double precision')
  and (column_name ~* '(amount|pay|gross|net|deduct|salary|total|rate|price|cost|balance|fee|tax)') order by 1, 2, 3;

-- 10. FX table: grants, policy and function. Expected: authenticated select only; one select policy; the function is security definer, executable by authenticated, not by anon.
select has_table_privilege('authenticated', 'mfin.fx_rate', 'select') as auth_select, has_table_privilege('authenticated', 'mfin.fx_rate', 'insert') as auth_insert,
       has_table_privilege('anon', 'mfin.fx_rate', 'select') as anon_select,
       (select count(*) from pg_policies where schemaname = 'mfin' and tablename = 'fx_rate') as policies,
       (select prosecdef from pg_proc where oid = 'mfin.fn_mfin_save_fx_rate(bigint,jsonb)'::regprocedure) as fn_security_definer,
       has_function_privilege('authenticated', 'mfin.fn_mfin_save_fx_rate(bigint,jsonb)', 'execute') as fn_auth_exec,
       has_function_privilege('anon', 'mfin.fn_mfin_save_fx_rate(bigint,jsonb)', 'execute') as fn_anon_exec;

-- 11. Triggers: expected 11 entity-in-org, 2 entity-currency, 2 line-currency.
select tgname, count(*) as tables from pg_trigger where not tgisinternal and tgname in ('trg_wfo_00_entity_in_org', 'trg_wfo_10_entity_currency', 'trg_wfo_10_line_currency') group by tgname order by tgname;

-- 12. The ledger row.
select version, name from supabase_migrations.schema_migrations where version = '20261112100000';
