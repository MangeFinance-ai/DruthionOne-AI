-- supabase/ats-adoption/rollbacks/20261113110000_organization_logo_setter_PROPOSED_rollback.sql
-- Removes admin.fn_set_organization_logo and its ledger row. Logos already saved stay on their organizations.
-- Deploy an app build that does not call it first, or saving a logo shows an error again.

begin;

do $pre$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261113110000') then
    raise exception 'ORG_LOGO_SETTER_ROLLBACK_DRIFT: ledger row 20261113110000 is absent; the file was never applied. Nothing was changed.';
  end if;
end
$pre$;

drop function if exists admin.fn_set_organization_logo(bigint, text);
delete from supabase_migrations.schema_migrations where version = '20261113110000';

do $post$
begin
  if to_regprocedure('admin.fn_set_organization_logo(bigint,text)') is not null then
    raise exception 'ORG_LOGO_SETTER_ROLLBACK_DRIFT: the function is still present. Rolling back.';
  end if;
end
$post$;

notify pgrst, 'reload schema';

commit;
