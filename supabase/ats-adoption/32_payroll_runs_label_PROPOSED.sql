-- PROPOSED -- NOT APPLIED. Payroll build, file 32 (tiny, droppable): the menu label of MFIN_MONTHLY_PAYROLL changes from "Monthly Payroll" to "Pay runs".
-- Safe before or after the app deploy (it is a label; the app screen title says "Pay runs" either way). Records itself as 20261102140000 (name payroll_runs_label).
-- The database's own error text "...permission on Monthly Payroll." is the functions' message and is NOT changed.
begin;
do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261102140000') then
    raise exception 'PAYROLL_LABEL_DRIFT: ledger row 20261102140000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if (select count(*) from admin.application_interface where interface_code = 'MFIN_MONTHLY_PAYROLL' and application_id = 4 and module_id = 26) <> 1 then
    raise exception 'PAYROLL_LABEL_DRIFT: MFIN_MONTHLY_PAYROLL is not exactly one row in MFIN module 26. Nothing was changed.';
  end if;
  if (select interface_name from admin.application_interface where interface_code = 'MFIN_MONTHLY_PAYROLL') <> 'Monthly Payroll' then
    raise exception 'PAYROLL_LABEL_DRIFT: the label is not "Monthly Payroll" (found "%"). Nothing was changed.', (select interface_name from admin.application_interface where interface_code = 'MFIN_MONTHLY_PAYROLL');
  end if;
end $preflight$;

update admin.application_interface set interface_name = 'Pay runs' where interface_code = 'MFIN_MONTHLY_PAYROLL' and interface_name = 'Monthly Payroll';

do $postcheck$
begin
  if (select interface_name from admin.application_interface where interface_code = 'MFIN_MONTHLY_PAYROLL') <> 'Pay runs' then
    raise exception 'PAYROLL_LABEL_DRIFT: postcheck failed, the label was not changed. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';
insert into supabase_migrations.schema_migrations (version, name) values ('20261102140000', 'payroll_runs_label');
commit;
