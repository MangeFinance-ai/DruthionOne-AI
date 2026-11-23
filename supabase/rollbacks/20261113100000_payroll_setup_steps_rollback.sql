-- supabase/ats-adoption/rollbacks/20261113100000_payroll_setup_steps_PROPOSED_rollback.sql
-- Removes "Mark as complete" for Payroll > Setup: the two functions, the internal step list, the table (and every step marked complete), then the ledger row.
-- Deploy an app build without the button first, or the Setup screen shows an error where the button was. Nothing else is touched.

begin;

do $pre$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261113100000') then
    raise exception 'PAYROLL_SETUP_STEPS_ROLLBACK_DRIFT: ledger row 20261113100000 is absent; the file was never applied. Nothing was changed.';
  end if;
end
$pre$;

drop function if exists wfo.fn_wfo_set_payroll_setup_step(bigint, text, boolean);
drop function if exists wfo.fn_wfo_payroll_setup_steps(bigint);
drop function if exists wfo.fn_payroll_setup_step_codes();
drop table if exists wfo.wfo_payroll_setup_step;
delete from supabase_migrations.schema_migrations where version = '20261113100000';

do $post$
begin
  if to_regclass('wfo.wfo_payroll_setup_step') is not null or to_regprocedure('wfo.fn_wfo_payroll_setup_steps(bigint)') is not null
     or to_regprocedure('wfo.fn_wfo_set_payroll_setup_step(bigint,text,boolean)') is not null or to_regprocedure('wfo.fn_payroll_setup_step_codes()') is not null then
    raise exception 'PAYROLL_SETUP_STEPS_ROLLBACK_DRIFT: something is still present. Rolling back.';
  end if;
end
$post$;

notify pgrst, 'reload schema';

commit;
