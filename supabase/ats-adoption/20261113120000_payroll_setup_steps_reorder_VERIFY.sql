-- VERIFY for 20261113120000_payroll_setup_steps_reorder. Read only. Expect: true, 8, ledger_accounts, true, and what is marked per organization.
select
  exists (select 1 from supabase_migrations.schema_migrations where version = '20261113120000')                    as ledger_row,
  (select count(*) from wfo.fn_payroll_setup_step_codes())                                                         as steps,
  (select step_code from wfo.fn_payroll_setup_step_codes() where step_position = 2)                                as step_2,
  not exists (select 1 from wfo.wfo_payroll_setup_step where step_code in ('payslip_template', 'tax_rules'))     as old_steps_gone,
  (select coalesce(string_agg(organization_id || ': ' || n, ', '), 'none marked')
     from (select organization_id, count(*) n from wfo.wfo_payroll_setup_step group by organization_id) x)       as steps_marked;
