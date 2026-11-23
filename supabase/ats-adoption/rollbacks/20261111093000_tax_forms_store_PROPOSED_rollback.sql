-- supabase/ats-adoption/rollbacks/20261111093000_tax_forms_store_PROPOSED_rollback.sql
-- Removes everything 20261111093000_tax_forms_store created. Roll back 20261111094000_tax_forms_navigation FIRST (its menu rows call these functions).
-- Refuses while any tax form row exists or any file sits in the bucket: forms already issued to employees must not vanish silently.
-- To roll back anyway, export what you need, then uncomment the override line below (the rows are deleted with the tables; stored files stay in storage
-- until removed from the Supabase Storage page, after which the bucket can be dropped by running this file again).

begin;

do $pre$
declare
  v_override boolean := false;
  -- v_override boolean := true;  -- OVERRIDE: drop the tables even though forms exist
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261111093000') then
    raise exception 'TAX_FORMS_STORE_ROLLBACK_DRIFT: ledger row 20261111093000 is absent; the file was never applied. Nothing was changed.';
  end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261111095000') then
    raise exception 'TAX_FORMS_STORE_ROLLBACK_DRIFT: 20261111095000_tax_forms_statement is still applied. Roll it back first. Nothing was changed.';
  end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261111094000') then
    raise exception 'TAX_FORMS_STORE_ROLLBACK_DRIFT: 20261111094000_tax_forms_navigation is still applied. Roll it back first. Nothing was changed.';
  end if;
  if not v_override and exists (select 1 from wfo.wfo_tax_form) then
    raise exception 'TAX_FORMS_STORE_ROLLBACK_DRIFT: % tax form rows exist. Export them, then use the override line. Nothing was changed.', (select count(*) from wfo.wfo_tax_form);
  end if;
end
$pre$;

drop policy if exists wfo_tax_forms_insert on storage.objects;
drop policy if exists wfo_tax_forms_select on storage.objects;

drop function if exists wfo.fn_wfo_tax_form_file(text, uuid);
drop function if exists wfo.fn_wfo_tax_form_detail(uuid);
drop function if exists wfo.fn_wfo_remove_tax_form_proof(uuid);
drop function if exists wfo.fn_wfo_register_tax_form_proof(jsonb);
drop function if exists wfo.fn_wfo_submit_my_tax_declaration(uuid);
drop function if exists wfo.fn_wfo_save_my_tax_declaration(jsonb);
drop function if exists wfo.fn_wfo_my_tax_forms();
drop function if exists wfo.fn_wfo_decide_tax_declarations(uuid[], text, text);
drop function if exists wfo.fn_wfo_withdraw_tax_forms(uuid[], text);
drop function if exists wfo.fn_wfo_issue_tax_forms(uuid[]);
drop function if exists wfo.fn_wfo_register_tax_form_upload(jsonb);
drop function if exists wfo.fn_wfo_tax_forms(text);
drop function if exists wfo.fn_tax_form_object_readable(text);
drop function if exists wfo.fn_tax_form_object_writable(text);
drop function if exists wfo.fn_tax_form_json(wfo.wfo_tax_form);
drop function if exists wfo.fn_tax_form_check_ids(uuid[]);
drop function if exists wfo.fn_tax_form_log(uuid, bigint, text, text);
drop function if exists wfo.fn_tax_form_check_code_year(bigint, text, text);
drop function if exists wfo.fn_tax_form_country(bigint);
drop function if exists wfo.fn_tax_form_session();

drop table if exists wfo.wfo_tax_form_download_log;
drop table if exists wfo.wfo_tax_form_event;
drop table if exists wfo.wfo_tax_form_attachment;
drop table if exists wfo.wfo_tax_form;

-- The bucket goes only when it is empty; otherwise it stays, unreachable (its policies are gone).
delete from storage.buckets b where b.id = 'wfo-tax-forms' and not exists (select 1 from storage.objects o where o.bucket_id = 'wfo-tax-forms');

delete from supabase_migrations.schema_migrations where version = '20261111093000';

do $post$
begin
  if to_regclass('wfo.wfo_tax_form') is not null or to_regprocedure('wfo.fn_wfo_tax_forms(text)') is not null
     or exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname like 'wfo_tax_forms_%') then
    raise exception 'TAX_FORMS_STORE_ROLLBACK_DRIFT: something is still present. Rolling back.';
  end if;
end
$post$;

notify pgrst, 'reload schema';

commit;
