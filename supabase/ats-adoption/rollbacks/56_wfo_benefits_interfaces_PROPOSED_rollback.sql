-- ROLLBACK for file 56 (wfo_benefits_interfaces, ledger 20261112250000). PROPOSED, NOT APPLIED. Run the grants rollback (56g) first.
-- Removes the seven NEW interface rows (WFO_HR_EMP_LEAVE, WFO_HR_EMP_BENEFITS and the five WFO_MY_ tabs) (and any grants on them), the three self-read policies, and restores the old name and description of WFO_HR_COMPENSATION from wfo.c56_backup.
-- It REFUSES to run if a user_role row (a person's materialized access) still points at one of the seven rows: those are removed by saving the role grants in the app, not by hand.

begin;

do $preflight$
declare v_n bigint;
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112250000') then
    raise exception 'BENEFITS_IFACE_ROLLBACK_DRIFT: ledger row 20261112250000 is not there; file 56 is not applied. Nothing was changed.';
  end if;
  if to_regclass('wfo.c56_backup') is null or (select count(*) from wfo.c56_backup) <> 1 then
    raise exception 'BENEFITS_IFACE_ROLLBACK_DRIFT: the saved name of WFO_HR_COMPENSATION is missing. Nothing was changed.';
  end if;
  select count(*) into v_n from admin.user_role ur join admin.application_interface ai on ai.interface_id = ur.interface_id
   where ai.interface_code in ('WFO_HR_EMP_LEAVE', 'WFO_HR_EMP_BENEFITS', 'WFO_MY_COMP', 'WFO_MY_LEAVE_BAL', 'WFO_MY_BANK', 'WFO_MY_TAX', 'WFO_MY_BENEFITS');
  if v_n > 0 then
    raise exception 'BENEFITS_IFACE_ROLLBACK_DATA: % person-level access row(s) still point at the new interfaces. Remove the role grants in the app first. Nothing was changed.', v_n;
  end if;
end $preflight$;

drop policy if exists wfo_employee_bank_account_select_own on wfo.wfo_employee_bank_account;
drop policy if exists wfo_employee_tax_profile_select_own on wfo.wfo_employee_tax_profile;
drop policy if exists wfo_employee_compensation_select_own on wfo.wfo_employee_compensation;
delete from admin.role_interface_privilege where interface_id in (select interface_id from admin.application_interface
  where interface_code in ('WFO_HR_EMP_LEAVE', 'WFO_HR_EMP_BENEFITS', 'WFO_MY_COMP', 'WFO_MY_LEAVE_BAL', 'WFO_MY_BANK', 'WFO_MY_TAX', 'WFO_MY_BENEFITS'));
delete from admin.application_interface where interface_code in ('WFO_HR_EMP_LEAVE', 'WFO_HR_EMP_BENEFITS', 'WFO_MY_COMP', 'WFO_MY_LEAVE_BAL', 'WFO_MY_BANK', 'WFO_MY_TAX', 'WFO_MY_BENEFITS');
update admin.application_interface ai set interface_name = b.interface_name, interface_description = b.interface_description
  from wfo.c56_backup b where ai.interface_code = b.interface_code;
drop table wfo.c56_backup;

do $postcheck$
begin
  if exists (select 1 from admin.application_interface where interface_code in ('WFO_HR_EMP_LEAVE', 'WFO_HR_EMP_BENEFITS', 'WFO_MY_COMP', 'WFO_MY_LEAVE_BAL', 'WFO_MY_BANK', 'WFO_MY_TAX', 'WFO_MY_BENEFITS')) or to_regclass('wfo.c56_backup') is not null then
    raise exception 'BENEFITS_IFACE_ROLLBACK_POSTCHECK: something file 56 created is still there. Rolling back this rollback.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

delete from supabase_migrations.schema_migrations where version = '20261112250000';

commit;
