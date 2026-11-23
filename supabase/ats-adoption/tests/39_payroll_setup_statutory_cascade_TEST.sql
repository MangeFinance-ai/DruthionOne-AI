-- LOCAL DATABASE ONLY. Test for file 39. Chain: runall.sh (12..20b), people_stubs, 27, 28, 31, payroll_s3_s6_helpers, 36, 38, 39, this file.
-- The full cascade is not executed locally (it needs the platform's user context); instead the four delete statements are cut out of the PATCHED function text and run, in their order, for an organization that holds a
-- calendar, an authority, a payment and a filing. That proves they are valid, ordered children-before-parents, and leave nothing behind.
do $t$
declare
  v_def text := pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure);
  v_org_ids bigint[] := array[190::bigint];
  v_line text; v_auth uuid;
begin
  perform public.t_ok('all four tables are named in the patched cascade, before wfo_employee',
    position('delete from wfo.wfo_payroll_statutory_payment' in v_def) between 1 and position('delete from wfo.wfo_employee ' in v_def)
    and position('delete from wfo.wfo_payroll_calendar' in v_def) between 1 and position('delete from wfo.wfo_employee ' in v_def));
  perform public.t_ok('payments and filings come before authorities, and payments before payroll runs',
    position('delete from wfo.wfo_payroll_statutory_payment' in v_def) < position('delete from wfo.wfo_payroll_authority' in v_def)
    and position('delete from wfo.wfo_payroll_statutory_filing' in v_def) < position('delete from wfo.wfo_payroll_authority' in v_def)
    and position('delete from wfo.wfo_payroll_statutory_payment' in v_def) < position('delete from wfo.wfo_payroll_run' in v_def));
  perform public.t_ok('the people-data lines from file 28 are still there, after the new block', position('delete from wfo.wfo_employee_bank_account' in v_def) > position('delete from wfo.wfo_payroll_calendar' in v_def));

  insert into wfo.wfo_payroll_calendar (organization_id, pay_date_rule) values (190, 'last_day');
  insert into wfo.wfo_payroll_authority (organization_id, name) values (190, 'Cascade test') returning authority_id into v_auth;
  insert into wfo.wfo_payroll_run (run_id, organization_id, period_start, period_end, payroll_month, status, currency_code) values ('f0000000-0000-0000-0000-000000000001', 190, '2026-01-01', '2026-01-31', '2026-01-01', 'processing', 'EUR');
  insert into wfo.wfo_payroll_statutory_payment (organization_id, run_id, authority_id, paid_on, amount, reference_number) values (190, 'f0000000-0000-0000-0000-000000000001', v_auth, '2026-02-01', 10, 'R');
  insert into wfo.wfo_payroll_statutory_filing (organization_id, authority_id, period_start, period_end, filed_on, acknowledgement_number) values (190, v_auth, '2026-01-01', '2026-01-31', '2026-02-05', 'A');
  -- the lines, in the order the function runs them
  for v_line in select l from regexp_split_to_table(v_def, E'\n') l where l ~ '^\s*delete from wfo\.wfo_payroll_(statutory_payment|statutory_filing|authority|calendar) ' loop
    execute replace(v_line, 'any(v_org_ids)', 'any(' || quote_literal(v_org_ids::text) || '::bigint[])');
  end loop;
  perform public.t_ok('the four delete lines remove the calendar, authority, payment and filing of the organization without a foreign-key error',
    not exists (select 1 from wfo.wfo_payroll_calendar where organization_id = 190) and not exists (select 1 from wfo.wfo_payroll_authority where organization_id = 190)
    and not exists (select 1 from wfo.wfo_payroll_statutory_payment where organization_id = 190) and not exists (select 1 from wfo.wfo_payroll_statutory_filing where organization_id = 190));
  delete from wfo.wfo_payroll_run where run_id = 'f0000000-0000-0000-0000-000000000001';
end $t$;
