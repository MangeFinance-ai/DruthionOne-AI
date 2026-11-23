-- supabase/ats-adoption/20261111093000_tax_forms_store_VERIFY.sql
-- READ ONLY. Expected after the PROPOSED file: 20 function rows and 1 summary row.
--   kind 'client': security_definer true, authenticated_exec true, anon_exec false, public_exec false (14 rows)
--   kind 'internal': security_definer true, authenticated_exec false, anon_exec false, public_exec false (6 rows)
--   summary: tables_rls 4, client_table_select false, bucket_private true, policies 2, ledger_row true

select
  t.kind,
  t.fn,
  p.prosecdef as security_definer,
  p.proconfig as config,
  has_function_privilege('authenticated', t.fn, 'EXECUTE') as authenticated_exec,
  has_function_privilege('anon', t.fn, 'EXECUTE') as anon_exec,
  coalesce((select bool_or(e.grantee = 0) from aclexplode(p.proacl) e where e.privilege_type = 'EXECUTE'), p.proacl is null) as public_exec
from (values
  ('client', 'wfo.fn_wfo_tax_forms(text)'),
  ('client', 'wfo.fn_wfo_register_tax_form_upload(jsonb)'),
  ('client', 'wfo.fn_wfo_issue_tax_forms(uuid[])'),
  ('client', 'wfo.fn_wfo_withdraw_tax_forms(uuid[], text)'),
  ('client', 'wfo.fn_wfo_decide_tax_declarations(uuid[], text, text)'),
  ('client', 'wfo.fn_wfo_my_tax_forms()'),
  ('client', 'wfo.fn_wfo_save_my_tax_declaration(jsonb)'),
  ('client', 'wfo.fn_wfo_submit_my_tax_declaration(uuid)'),
  ('client', 'wfo.fn_wfo_register_tax_form_proof(jsonb)'),
  ('client', 'wfo.fn_wfo_remove_tax_form_proof(uuid)'),
  ('client', 'wfo.fn_wfo_tax_form_detail(uuid)'),
  ('client', 'wfo.fn_wfo_tax_form_file(text, uuid)'),
  ('client', 'wfo.fn_tax_form_object_writable(text)'),
  ('client', 'wfo.fn_tax_form_object_readable(text)'),
  ('internal', 'wfo.fn_tax_form_session()'),
  ('internal', 'wfo.fn_tax_form_country(bigint)'),
  ('internal', 'wfo.fn_tax_form_check_code_year(bigint, text, text)'),
  ('internal', 'wfo.fn_tax_form_log(uuid, bigint, text, text)'),
  ('internal', 'wfo.fn_tax_form_check_ids(uuid[])'),
  ('internal', 'wfo.fn_tax_form_json(wfo.wfo_tax_form)')
) as t(kind, fn)
left join pg_proc p on p.oid = to_regprocedure(t.fn)
union all
select 'summary',
  'tables_rls=' || (select count(*) from pg_class c where c.relnamespace = 'wfo'::regnamespace and c.relname in ('wfo_tax_form', 'wfo_tax_form_attachment', 'wfo_tax_form_event', 'wfo_tax_form_download_log') and c.relrowsecurity)
  || ' client_table_select=' || (has_table_privilege('authenticated', 'wfo.wfo_tax_form', 'SELECT') or has_table_privilege('anon', 'wfo.wfo_tax_form', 'SELECT'))
  || ' bucket_private=' || coalesce((select not public from storage.buckets where id = 'wfo-tax-forms'), false)
  || ' policies=' || (select count(*) from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname in ('wfo_tax_forms_insert', 'wfo_tax_forms_select'))
  || ' ledger_row=' || exists (select 1 from supabase_migrations.schema_migrations where version = '20261111093000'),
  null, null, null, null, null
order by 1, 2;
