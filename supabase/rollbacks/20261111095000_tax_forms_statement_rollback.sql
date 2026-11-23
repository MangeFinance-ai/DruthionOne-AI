-- supabase/ats-adoption/rollbacks/20261111095000_tax_forms_statement_PROPOSED_rollback.sql
-- Removes the two Generate functions and the ledger row. Generated forms already recorded stay as they are (origin 'generated').
-- Deploy an app build without the Generate action first, or it will report a missing function.

begin;

do $pre$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261111095000') then
    raise exception 'TAX_FORMS_STATEMENT_ROLLBACK_DRIFT: ledger row 20261111095000 is absent; the file was never applied. Nothing was changed.';
  end if;
end
$pre$;

drop function if exists wfo.fn_wfo_register_generated_tax_form(jsonb);
drop function if exists wfo.fn_wfo_tax_form_statement(uuid, text);
delete from supabase_migrations.schema_migrations where version = '20261111095000';

do $post$
begin
  if to_regprocedure('wfo.fn_wfo_tax_form_statement(uuid, text)') is not null or to_regprocedure('wfo.fn_wfo_register_generated_tax_form(jsonb)') is not null then
    raise exception 'TAX_FORMS_STATEMENT_ROLLBACK_DRIFT: a function is still present. Rolling back.';
  end if;
end
$post$;

notify pgrst, 'reload schema';

commit;
