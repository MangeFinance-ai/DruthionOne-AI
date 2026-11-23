-- PROPOSED -- NOT APPLIED. Payroll build, file 16: add the EXPORT privilege (used by fn_payroll_register).
-- Same four-column shape every earlier privilege insert uses (see 20260904120000_add_impersonation_and_privilege_matrix.sql).
-- EXPORT is deliberately NOT added to anything that FULL_ACCESS expands to.
-- Records itself in supabase_migrations.schema_migrations as 20261030160000.

begin;

do $preflight$
begin
  if not exists (select 1 from admin.privilege where privilege_code = 'DOWNLOAD' and status = true) then
    raise exception 'PAYROLL_EXPORT_DRIFT: DOWNLOAD privilege is missing or inactive. Nothing was changed.';
  end if;
  if exists (select 1 from admin.privilege where privilege_code = 'EXPORT') then
    raise exception 'PAYROLL_EXPORT_DRIFT: EXPORT already exists. Nothing was changed.';
  end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261030160000') then
    raise exception 'PAYROLL_EXPORT_DRIFT: ledger row 20261030160000 already exists. Nothing was changed.';
  end if;
end $preflight$;

insert into admin.privilege (privilege_code, privilege_name, privilege_description, status)
values ('EXPORT', 'Export', 'Grants the ability to export records (for example a payroll register as CSV) for the interface.', true);

do $postcheck$
begin
  if (select count(*) from admin.privilege where privilege_code = 'EXPORT' and status = true) <> 1 then
    raise exception 'PAYROLL_EXPORT_DRIFT: postcheck failed, EXPORT is not active.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261030160000', 'payroll_export_privilege');

commit;
