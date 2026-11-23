-- PROPOSED -- NOT APPLIED. Payroll > Setup: the owner's new step list (13 Nov 2026). Follows 20261113100000_payroll_setup_steps.
-- Records itself in supabase_migrations.schema_migrations as 20261113120000 (name payroll_setup_steps_reorder). Apply BEFORE the app deploy that
-- shows eight steps: until then the database still enforces the old order of ten.
--
-- THE CHANGE
--   Ten steps become eight:  1 company_logo, 2 ledger_accounts, 3 pay_components, 4 pay_calendar, 5 pay_groups,
--                            6 statutory_registrations (shown as "Taxes and statutory"), 7 salary_bank_account, 8 approvals_roles.
--   payslip_template is removed. tax_rules is merged into statutory_registrations. ledger_accounts moves from 10th to 2nd.
--
-- WHAT IT DOES
--   1. Replaces wfo.fn_payroll_setup_step_codes() (the order and names) -- only if its body is still the one 20261113100000 created.
--   2. Deletes every "complete" row for payslip_template and tax_rules.
--   3. Keeps the rule that the completed steps are always the first N: for each organization, a step marked complete AFTER the first step
--      that is not complete is reopened (its row deleted). In practice: ledger_accounts is now step 2 and is not complete anywhere yet, so
--      steps 3 to 8 reopen and are marked again in the new order. Nothing else is touched.
--   4. Narrows the table's step_code check to the eight codes.
--   The two client functions (fn_wfo_payroll_setup_steps, fn_wfo_set_payroll_setup_step) are NOT changed: both read the order from
--   fn_payroll_setup_step_codes(). No grant changes.

begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261113120000') then
    raise exception 'SETUP_STEPS_REORDER_DRIFT: ledger row 20261113120000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261113100000') then
    raise exception 'SETUP_STEPS_REORDER_DRIFT: 20261113100000_payroll_setup_steps is not applied. Apply it first. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_payroll_setup_step_codes()') is null
     or (select md5(prosrc) from pg_proc where oid = 'wfo.fn_payroll_setup_step_codes()'::regprocedure) <> '165cacefea861cf65ed8f1750dd68904' then
    raise exception 'SETUP_STEPS_REORDER_DRIFT: wfo.fn_payroll_setup_step_codes() is not the version 20261113100000 created. Nothing was changed.';
  end if;
  if not exists (select 1 from pg_constraint where conname = 'wfo_payroll_setup_step_code_check' and conrelid = 'wfo.wfo_payroll_setup_step'::regclass) then
    raise exception 'SETUP_STEPS_REORDER_DRIFT: constraint wfo_payroll_setup_step_code_check is missing. Nothing was changed.';
  end if;
end $preflight$;

create or replace function wfo.fn_payroll_setup_step_codes() returns table (step_code text, step_position integer, title text)
language sql immutable set search_path to 'wfo', 'pg_temp' as $f$
  select s.code, s.pos::integer, s.title
  from unnest(
    array['company_logo', 'ledger_accounts', 'pay_components', 'pay_calendar', 'pay_groups', 'statutory_registrations', 'salary_bank_account', 'approvals_roles'],
    array['Company and logo', 'Ledger accounts', 'Pay components', 'Pay calendar', 'Pay groups', 'Taxes and statutory', 'Salary bank account', 'Approvals and roles']
  ) with ordinality as s(code, title, pos)
$f$;
revoke all on function wfo.fn_payroll_setup_step_codes() from public, anon, authenticated;

delete from wfo.wfo_payroll_setup_step where step_code in ('payslip_template', 'tax_rules');

-- Completed steps stay the first N: reopen anything after an organization's first step that is not complete.
delete from wfo.wfo_payroll_setup_step s
using wfo.fn_payroll_setup_step_codes() c
where s.step_code = c.step_code
  and exists (
    select 1 from wfo.fn_payroll_setup_step_codes() e
    where e.step_position < c.step_position
      and not exists (select 1 from wfo.wfo_payroll_setup_step x where x.organization_id = s.organization_id and x.step_code = e.step_code)
  );

alter table wfo.wfo_payroll_setup_step drop constraint wfo_payroll_setup_step_code_check;
alter table wfo.wfo_payroll_setup_step add constraint wfo_payroll_setup_step_code_check check (step_code in ('company_logo', 'ledger_accounts', 'pay_components',
  'pay_calendar', 'pay_groups', 'statutory_registrations', 'salary_bank_account', 'approvals_roles'));

do $postcheck$
begin
  if (select count(*) from wfo.fn_payroll_setup_step_codes()) <> 8
     or (select step_code from wfo.fn_payroll_setup_step_codes() where step_position = 2) <> 'ledger_accounts' then
    raise exception 'SETUP_STEPS_REORDER_POSTCHECK: the step list is not the eight steps in the new order. Rolling back.';
  end if;
  if has_function_privilege('authenticated', 'wfo.fn_payroll_setup_step_codes()', 'execute') then
    raise exception 'SETUP_STEPS_REORDER_POSTCHECK: the internal step list is callable by authenticated. Rolling back.';
  end if;
  if exists (
    select 1 from wfo.wfo_payroll_setup_step s join wfo.fn_payroll_setup_step_codes() c on c.step_code = s.step_code
    where exists (select 1 from wfo.fn_payroll_setup_step_codes() e where e.step_position < c.step_position
                    and not exists (select 1 from wfo.wfo_payroll_setup_step x where x.organization_id = s.organization_id and x.step_code = e.step_code))
  ) then
    raise exception 'SETUP_STEPS_REORDER_POSTCHECK: an organization has a complete step after one that is not. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261113120000', 'payroll_setup_steps_reorder');

commit;
