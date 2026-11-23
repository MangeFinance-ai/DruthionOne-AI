-- ROLLBACK for file 42 (employment_tax_profile, ledger 20261112110000). PROPOSED, NOT APPLIED.
-- Returns the schema to its state before file 42. It REFUSES to run (and changes nothing) when it would destroy something entered after file 42 was applied:
--   * any employee with more than one tax profile row (history), or any US-shaped tax or bank row, or any value in a column file 42 added to the tax profile or bank table;
--   * any wfo_employee.us_tax_class or tax_residence_state, or a worker_type that the backfill would not have produced (an owner-entered value);
--   * any row in wfo_profile_completion_policy;
--   * a later file's object that depends on a column file 42 added (a view or function naming it).
-- Run it AFTER rolling back file 54 and file 56 (they use these columns), and BEFORE rolling back file 41.

begin;

do $preflight$
declare v_n bigint; v_dep text;
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112110000') then
    raise exception 'C5_ROLLBACK_DRIFT: ledger row 20261112110000 is not there; file 42 is not applied. Nothing was changed.';
  end if;
  select count(*) into v_n from (select employee_id from wfo.wfo_employee_tax_profile group by 1 having count(*) > 1) x;
  if v_n > 0 then raise exception 'C5_ROLLBACK_DATA: % employee(s) have more than one tax profile row (history). Export them first. Nothing was changed.', v_n; end if;
  select count(*) into v_n from wfo.wfo_employee_tax_profile
   where country_code <> 'IN' or filing_status is not null or w4_step2_multiple_jobs is not null or w4_dependents_amount is not null or w4_other_income is not null or w4_deductions is not null
      or w4_extra_withholding is not null or state_code is not null or state_election_percent is not null or pf_eligible is not null or esi_eligible is not null
      or pt_state_code is not null or nps_opt_in is not null or effective_to is not null;
  if v_n > 0 then raise exception 'C5_ROLLBACK_DATA: % tax profile row(s) hold US fields, India fields or an end date entered after file 42. Export them first. Nothing was changed.', v_n; end if;
  select count(*) into v_n from wfo.wfo_employee_bank_account where country_code <> 'IN' or routing_number_enc is not null or routing_last4 is not null or account_type is not null or ifsc is null;
  if v_n > 0 then raise exception 'C5_ROLLBACK_DATA: % bank account row(s) are US-shaped. Export them first. Nothing was changed.', v_n; end if;
  select count(*) into v_n from wfo.wfo_employee where us_tax_class is not null or tax_residence_state is not null
     or (worker_type is not null and worker_type is distinct from (case lower(btrim(employment_type)) when 'contractor' then 'contractor' when 'employee' then 'employee' end));
  if v_n > 0 then raise exception 'C5_ROLLBACK_DATA: % employee row(s) carry an owner-entered worker type, US tax class or tax residence state. Export them first. Nothing was changed.', v_n; end if;
  select count(*) into v_n from wfo.wfo_profile_completion_policy;
  if v_n > 0 then raise exception 'C5_ROLLBACK_DATA: wfo_profile_completion_policy holds % row(s). Export them first. Nothing was changed.', v_n; end if;
  select string_agg(distinct d.objid::regclass::text, ', ') into v_dep
  from pg_depend d join pg_attribute a on a.attrelid = d.refobjid and a.attnum = d.refobjsubid
  where d.refobjid in ('wfo.wfo_employee_tax_profile'::regclass, 'wfo.wfo_employee_bank_account'::regclass, 'wfo.wfo_employee'::regclass) and d.deptype = 'n' and d.classid = 'pg_rewrite'::regclass
    and a.attname in ('country_code', 'effective_from', 'effective_to', 'filing_status', 'state_code', 'routing_number_enc', 'account_type', 'worker_type', 'us_tax_class', 'tax_residence_state');
  if v_dep is not null then raise exception 'C5_ROLLBACK_DEPENDENCY: a view depends on a column file 42 added: %. Roll that back first. Nothing was changed.', v_dep; end if;
end $preflight$;

drop table wfo.wfo_profile_completion_policy;

alter table wfo.wfo_employee_bank_account drop constraint wfo_employee_bank_account_country_shape_chk;
revoke select (country_code, routing_last4, account_type) on wfo.wfo_employee_bank_account from authenticated;
alter table wfo.wfo_employee_bank_account drop column country_code, drop column routing_number_enc, drop column routing_last4, drop column account_type;
alter table wfo.wfo_employee_bank_account alter column ifsc set not null;

drop trigger if exists trg_wfo_tax_profile_guard on wfo.wfo_employee_tax_profile;
drop function if exists wfo.fn_wfo_tax_profile_guard();
drop index if exists wfo.ux_wfo_employee_tax_profile_open;
drop index if exists wfo.ix_wfo_employee_tax_profile_employee;
alter table wfo.wfo_employee_tax_profile drop constraint wfo_employee_tax_profile_country_shape_chk, drop constraint wfo_employee_tax_profile_period_chk;
revoke select (country_code, effective_from, effective_to, filing_status, w4_step2_multiple_jobs, w4_dependents_amount, w4_other_income, w4_deductions, w4_extra_withholding,
               state_code, state_election_percent, pf_eligible, esi_eligible, pt_state_code, nps_opt_in) on wfo.wfo_employee_tax_profile from authenticated;
alter table wfo.wfo_employee_tax_profile
  drop column country_code, drop column effective_from, drop column effective_to, drop column filing_status, drop column w4_step2_multiple_jobs, drop column w4_dependents_amount,
  drop column w4_other_income, drop column w4_deductions, drop column w4_extra_withholding, drop column state_code, drop column state_election_percent, drop column pf_eligible,
  drop column esi_eligible, drop column pt_state_code, drop column nps_opt_in;
alter table wfo.wfo_employee_tax_profile add constraint wfo_employee_tax_profile_employee_id_key unique (employee_id);
comment on table wfo.wfo_employee_tax_profile is null;

alter table wfo.wfo_employee drop constraint wfo_employee_worker_type_chk, drop constraint wfo_employee_us_tax_class_chk, drop constraint wfo_employee_tax_residence_state_chk;
alter table wfo.wfo_employee drop column worker_type, drop column us_tax_class, drop column tax_residence_state;

do $postcheck$
begin
  if exists (select 1 from information_schema.columns where table_schema = 'wfo' and column_name in ('worker_type', 'us_tax_class', 'routing_number_enc', 'filing_status', 'state_election_percent'))
     or to_regclass('wfo.wfo_profile_completion_policy') is not null or to_regprocedure('wfo.fn_wfo_tax_profile_guard()') is not null then
    raise exception 'C5_ROLLBACK_POSTCHECK: something file 42 created is still there. Rolling back this rollback.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

delete from supabase_migrations.schema_migrations where version = '20261112110000';

commit;
