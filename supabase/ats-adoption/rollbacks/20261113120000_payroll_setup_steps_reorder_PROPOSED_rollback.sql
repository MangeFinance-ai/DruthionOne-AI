-- supabase/ats-adoption/rollbacks/20261113120000_payroll_setup_steps_reorder_PROPOSED_rollback.sql
-- Puts back the ten-step order of 20261113100000 and its step_code check, then removes the ledger row.
-- Steps marked complete are kept only while they are still the first N in the old order: payslip_template comes back NOT complete, so at most
-- company_logo stays complete; everything after it reopens. Deploy an app build that shows ten steps first.

begin;

do $pre$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261113120000') then
    raise exception 'SETUP_STEPS_REORDER_ROLLBACK_DRIFT: ledger row 20261113120000 is absent; the file was never applied. Nothing was changed.';
  end if;
  if (select count(*) from wfo.fn_payroll_setup_step_codes()) <> 8 then
    raise exception 'SETUP_STEPS_REORDER_ROLLBACK_DRIFT: the step list is not the eight-step version. Nothing was changed.';
  end if;
end
$pre$;

alter table wfo.wfo_payroll_setup_step drop constraint wfo_payroll_setup_step_code_check;
alter table wfo.wfo_payroll_setup_step add constraint wfo_payroll_setup_step_code_check check (step_code in ('company_logo', 'payslip_template', 'pay_components', 'pay_calendar', 'pay_groups',
    'statutory_registrations', 'tax_rules', 'salary_bank_account', 'approvals_roles', 'ledger_accounts'));

create or replace function wfo.fn_payroll_setup_step_codes() returns table (step_code text, step_position integer, title text)
language sql immutable set search_path to 'wfo', 'pg_temp' as $f$
  select s.code, s.pos::integer, s.title
  from unnest(
    array['company_logo', 'payslip_template', 'pay_components', 'pay_calendar', 'pay_groups', 'statutory_registrations', 'tax_rules', 'salary_bank_account', 'approvals_roles', 'ledger_accounts'],
    array['Company and logo', 'Payslip template', 'Pay components', 'Pay calendar', 'Pay groups', 'Statutory registrations', 'Tax rules', 'Salary bank account', 'Approvals and roles', 'Ledger accounts']
  ) with ordinality as s(code, title, pos)
$f$;
revoke all on function wfo.fn_payroll_setup_step_codes() from public, anon, authenticated;

delete from wfo.wfo_payroll_setup_step s
using wfo.fn_payroll_setup_step_codes() c
where s.step_code = c.step_code
  and exists (
    select 1 from wfo.fn_payroll_setup_step_codes() e
    where e.step_position < c.step_position
      and not exists (select 1 from wfo.wfo_payroll_setup_step x where x.organization_id = s.organization_id and x.step_code = e.step_code)
  );

delete from supabase_migrations.schema_migrations where version = '20261113120000';

do $post$
begin
  if (select md5(prosrc) from pg_proc where oid = 'wfo.fn_payroll_setup_step_codes()'::regprocedure) <> '165cacefea861cf65ed8f1750dd68904' then
    raise exception 'SETUP_STEPS_REORDER_ROLLBACK_DRIFT: the ten-step list was not restored exactly. Rolling back.';
  end if;
end
$post$;

notify pgrst, 'reload schema';

commit;
