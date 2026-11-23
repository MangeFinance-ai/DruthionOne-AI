-- ROLLBACK for file 43 (pay_component_catalog, ledger 20261112120000). PROPOSED, NOT APPLIED.
-- Returns the schema to its state before file 43 and restores the two CHECK constraints it replaced, exactly as saved in wfo.c6_check_backup.
-- It REFUSES to run (and changes nothing) when it would destroy something entered after file 43 was applied:
--   * any pay-history row that is not a 'baseline' row (a real change that was recorded);
--   * any component with a category or method the old CHECKs do not allow, or with a value in a column file 43 added (code, base code, taxable, pre-tax, recurring, proratable, proration rule,
--     eligibility, GL role, cap, custom);
--   * any compensation line with a frequency or a source.
-- Run it AFTER rolling back files 54 and 56 (they call these functions and read this history).

begin;

do $preflight$
declare v_n bigint;
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112120000') then
    raise exception 'C6_ROLLBACK_DRIFT: ledger row 20261112120000 is not there; file 43 is not applied. Nothing was changed.';
  end if;
  if to_regclass('wfo.c6_check_backup') is null or (select count(*) from wfo.c6_check_backup) <> 2 then
    raise exception 'C6_ROLLBACK_DRIFT: the saved CHECK definitions are missing; the old constraints cannot be restored. Nothing was changed.';
  end if;
  select count(*) into v_n from wfo.wfo_compensation_change where event <> 'baseline';
  if v_n > 0 then raise exception 'C6_ROLLBACK_DATA: % real pay change(s) are recorded in the history. Export them first. Nothing was changed.', v_n; end if;
  select count(*) into v_n from wfo.wfo_payroll_component_config
   where component_category not in ('earning', 'deduction') or calculation_method not in ('fixed', 'percentage_of_basic', 'percentage_of_gross', 'slab', 'manual')
      or code is not null or base_code is not null or taxable is not null or pre_tax is not null or recurring is not null or proratable is not null or proration_rule is not null
      or eligibility is not null or gl_account_role is not null or cap_amount is not null or is_custom;
  if v_n > 0 then raise exception 'C6_ROLLBACK_DATA: % component row(s) use the new catalog columns, categories or methods. Export them first. Nothing was changed.', v_n; end if;
  select count(*) into v_n from wfo.wfo_employee_compensation where frequency is not null or source is not null;
  if v_n > 0 then raise exception 'C6_ROLLBACK_DATA: % compensation line(s) carry a frequency or a source. Export them first. Nothing was changed.', v_n; end if;
end $preflight$;

drop function if exists wfo.fn_pay_component_save(bigint, jsonb);
drop function if exists wfo.fn_pay_component_set_active(bigint, uuid, boolean);
drop function if exists wfo.fn_pay_components_list(bigint, uuid, text);

drop trigger if exists trg_wfo_compensation_history on wfo.wfo_employee_compensation;
drop trigger if exists trg_wfo_compensation_currency_guard on wfo.wfo_employee_compensation;
drop trigger if exists trg_wfo_component_version_guard on wfo.wfo_payroll_component_config;
drop trigger if exists trg_wfo_compensation_change_immutable on wfo.wfo_compensation_change;
drop table wfo.wfo_compensation_change;
drop function if exists wfo.fn_wfo_compensation_history();
drop function if exists wfo.fn_wfo_compensation_change_immutable();
drop function if exists wfo.fn_wfo_compensation_currency_guard();
drop function if exists wfo.fn_wfo_component_version_guard();

alter table wfo.wfo_employee_compensation drop column frequency, drop column source;
drop index if exists wfo.ix_wfo_payroll_component_config_code;
alter table wfo.wfo_payroll_component_config drop constraint wfo_payroll_component_config_category_chk, drop constraint wfo_payroll_component_config_method_chk,
  drop constraint wfo_payroll_component_config_period_chk, drop constraint wfo_payroll_component_config_base_chk;
alter table wfo.wfo_payroll_component_config
  drop column code, drop column base_code, drop column taxable, drop column pre_tax, drop column recurring, drop column proratable, drop column proration_rule,
  drop column eligibility, drop column gl_account_role, drop column is_custom, drop column cap_amount;
do $restore$
declare r record;
begin
  for r in select constraint_name, definition from wfo.c6_check_backup where table_name = 'wfo_payroll_component_config' loop
    execute format('alter table wfo.wfo_payroll_component_config add constraint %I %s', r.constraint_name, r.definition);
  end loop;
end $restore$;
drop table wfo.c6_check_backup;

do $postcheck$
begin
  if to_regclass('wfo.wfo_compensation_change') is not null or to_regprocedure('wfo.fn_pay_component_save(bigint,jsonb)') is not null
     or exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_payroll_component_config' and column_name in ('code', 'cap_amount'))
     or (select count(*) from pg_constraint where conrelid = 'wfo.wfo_payroll_component_config'::regclass and contype = 'c' and (pg_get_constraintdef(oid) ~ 'component_category' or pg_get_constraintdef(oid) ~ 'calculation_method')) <> 2 then
    raise exception 'C6_ROLLBACK_POSTCHECK: the schema is not back to its pre-file state. Rolling back this rollback.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

delete from supabase_migrations.schema_migrations where version = '20261112120000';

commit;
