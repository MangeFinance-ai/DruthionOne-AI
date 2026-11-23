-- SNAPSHOT for file 60. READ-ONLY. Run BEFORE applying and paste the output.
-- expected: tables absent, functions 0
select to_regclass('mfin.wage_tax_rule') is not null as rule_table, to_regclass('mfin.wage_tax_slab') is not null as slab_table,
       (select count(*) from pg_proc where pronamespace = 'mfin'::regnamespace and proname in ('fn_wage_tax_rules_list', 'fn_wage_tax_rule_save', 'fn_wage_tax_rule_approve', 'fn_state_tax_estimate')) as functions;
-- the places the seed will cover (needs file 59): expected US 51 and India 36 after file 59
select upper(btrim(c.country_code)) as country, count(*) as places from admin.state s join admin.country c on c.country_id = s.country_id where s.status group by 1 order by 1;
-- the interface and its current grants
select ai.interface_code, r.role_code, p.privilege_code from admin.application_interface ai left join admin.role_interface_privilege rip on rip.interface_id = ai.interface_id and rip.status
  left join admin.role r on r.role_id = rip.role_id left join admin.privilege p on p.privilege_id = rip.privilege_id where ai.interface_code = 'MFIN_PAYROLL_STATUTORY' order by 2, 3;
select version, name from supabase_migrations.schema_migrations where version in ('20261112270000', '20261112271000') order by 1;
