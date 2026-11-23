-- supabase/ats-adoption/rollbacks/20261111094000_tax_forms_navigation_PROPOSED_rollback.sql
-- Removes the two menu rows and every grant on them (role grants and the per-person rows materialized from them), then the ledger row.
-- Nothing else changes: the forms, files and functions of 20261111093000 stay.

begin;

do $pre$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261111094000') then
    raise exception 'TAX_FORMS_NAV_ROLLBACK_DRIFT: ledger row 20261111094000 is absent; the file was never applied. Nothing was changed.';
  end if;
  if (select count(*) from admin.application_interface where interface_code in ('MFIN_TAX_FORMS', 'WFO_MY_TAX_FORMS')) <> 2 then
    raise exception 'TAX_FORMS_NAV_ROLLBACK_DRIFT: expected exactly the two tax form menu rows. Nothing was changed.';
  end if;
end
$pre$;

delete from admin.role_interface_privilege
where interface_id in (select interface_id from admin.application_interface where interface_code in ('MFIN_TAX_FORMS', 'WFO_MY_TAX_FORMS'));

do $per_user$
begin
  if to_regclass('admin.user_interface_privilege') is not null then
    execute 'delete from admin.user_interface_privilege where interface_id in (select interface_id from admin.application_interface where interface_code in (''MFIN_TAX_FORMS'', ''WFO_MY_TAX_FORMS''))';
  end if;
end
$per_user$;

delete from admin.application_interface where interface_code in ('MFIN_TAX_FORMS', 'WFO_MY_TAX_FORMS');
delete from supabase_migrations.schema_migrations where version = '20261111094000';

do $post$
begin
  if exists (select 1 from admin.application_interface where interface_code in ('MFIN_TAX_FORMS', 'WFO_MY_TAX_FORMS')) then
    raise exception 'TAX_FORMS_NAV_ROLLBACK_DRIFT: a menu row is still present. Rolling back.';
  end if;
end
$post$;

notify pgrst, 'reload schema';

commit;
