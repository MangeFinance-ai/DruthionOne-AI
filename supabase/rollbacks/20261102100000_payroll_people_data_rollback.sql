-- Rollback for file 27 (payroll_people_data). Run file 28's rollback FIRST (it removes the cascade lines that name the new tables).
-- Refuses to drop the two tables while they hold rows (they hold encrypted bank and tax data: export or archive first, then delete the rows yourself).
-- Restores the two wfo_employee_compensation policies to their exact live definitions (checked in file 27's preflight).
begin;
do $guard$
begin
  if position('wfo_employee_bank_account' in pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure)) > 0 then
    raise exception 'PEOPLE_DATA_ROLLBACK_BLOCKED: file 28 is still applied (the organization cascade names the new tables). Roll file 28 back first.';
  end if;
  if exists (select 1 from wfo.wfo_employee_bank_account) or exists (select 1 from wfo.wfo_employee_tax_profile) then
    raise exception 'PEOPLE_DATA_ROLLBACK_BLOCKED: wfo_employee_bank_account or wfo_employee_tax_profile still holds rows. Archive and delete them deliberately first.';
  end if;
end $guard$;

drop function if exists wfo.fn_wfo_employee_pay_status(bigint);
drop function if exists wfo.fn_wfo_set_employee_compensation(uuid, date, text, jsonb);
drop function if exists wfo.fn_wfo_save_employee_tax_profile(uuid, jsonb);
drop function if exists wfo.fn_wfo_save_employee_bank_account(uuid, jsonb);

-- the policies that mention the helper must go before the helper does
drop policy wfo_employee_compensation_insert on wfo.wfo_employee_compensation;
create policy wfo_employee_compensation_insert on wfo.wfo_employee_compensation for insert
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMP_COMPENSATION']::text[], 'CREATE'));
drop policy wfo_employee_compensation_update on wfo.wfo_employee_compensation;
create policy wfo_employee_compensation_update on wfo.wfo_employee_compensation for update
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMP_COMPENSATION']::text[], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMP_COMPENSATION']::text[], 'UPDATE'));

drop table wfo.wfo_employee_tax_profile;
drop table wfo.wfo_employee_bank_account;
drop function wfo.fn_wfo_is_own_employee(uuid);

do $postcheck$
begin
  if (select with_check from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_compensation' and policyname = 'wfo_employee_compensation_insert')
       <> 'admin.fn_has_interface_privilege_in_org(organization_id, ARRAY[''WFO_HR_EMP_COMPENSATION''::text], ''CREATE''::text)' then
    raise exception 'PEOPLE_DATA_ROLLBACK_POSTCHECK: the insert policy was not restored exactly.';
  end if;
  if (select qual || ' || ' || with_check from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_compensation' and policyname = 'wfo_employee_compensation_update')
       <> 'admin.fn_has_interface_privilege_in_org(organization_id, ARRAY[''WFO_HR_EMP_COMPENSATION''::text], ''UPDATE''::text) || admin.fn_has_interface_privilege_in_org(organization_id, ARRAY[''WFO_HR_EMP_COMPENSATION''::text], ''UPDATE''::text)' then
    raise exception 'PEOPLE_DATA_ROLLBACK_POSTCHECK: the update policy was not restored exactly.';
  end if;
end $postcheck$;

delete from supabase_migrations.schema_migrations where version = '20261102100000';
notify pgrst, 'reload schema';
commit;
