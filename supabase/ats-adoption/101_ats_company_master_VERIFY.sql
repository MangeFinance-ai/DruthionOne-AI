-- Static pins for 101_ats_company_master_PROPOSED.sql. Read-only; run after applying 101 (scratch or, with approval, live). Prints '101 verify OK'.
do $$
declare t text;
begin
  if to_regclass('ats.company') is null then raise exception 'FAIL: ats.company missing'; end if;
  if not (select relrowsecurity and relforcerowsecurity from pg_class where oid = 'ats.company'::regclass) then raise exception 'FAIL: ats.company RLS not enabled+forced'; end if;
  if (select count(*) from pg_policies where schemaname = 'ats' and tablename = 'company') <> 5 then raise exception 'FAIL: ats.company needs 5 policies (2 restrictive + read/create/update)'; end if;
  if has_table_privilege('anon', 'ats.company', 'select') then raise exception 'FAIL: anon can read ats.company'; end if;
  if has_table_privilege('authenticated', 'ats.company', 'delete') then raise exception 'FAIL: authenticated can delete companies (archive only)'; end if;
  if has_column_privilege('authenticated', 'ats.company', 'mfin_vendor_id', 'insert') or has_column_privilege('authenticated', 'ats.company', 'mfin_vendor_id', 'update') then
    raise exception 'FAIL: a client can write mfin_vendor_id'; end if;
  if has_column_privilege('authenticated', 'ats.company', 'organization_id', 'update') then raise exception 'FAIL: a client can update organization_id'; end if;
  if exists (select 1 from pg_constraint where conrelid = 'ats.company'::regclass and contype = 'f' and confrelid = 'mfin.vendor'::regclass) then raise exception 'FAIL: ats.company has a foreign key into mfin.vendor'; end if;
  foreach t in array array['job_opening','vendor_contact','submission','vendor_requisition_quota','vendor_metric_point'] loop
    if exists (select 1 from pg_constraint where conrelid = ('ats.' || t)::regclass and contype = 'f' and confrelid = 'mfin.vendor'::regclass) then raise exception 'FAIL: ats.% still references mfin.vendor', t; end if;
    if not exists (select 1 from pg_constraint where conrelid = ('ats.' || t)::regclass and conname = t || '_company_fk' and contype = 'f' and confrelid = 'ats.company'::regclass) then raise exception 'FAIL: ats.% has no company foreign key', t; end if;
  end loop;
  if exists (select 1 from ats.vendor_contact c where not exists (select 1 from ats.company k where k.organization_id = c.organization_id and k.id = c.vendor_id)) then raise exception 'FAIL: a contact has no company'; end if;
  if (select is_nullable from information_schema.columns where table_schema = 'ats' and table_name = 'job_opening' and column_name = 'client_name') <> 'YES' then raise exception 'FAIL: client_name is still NOT NULL'; end if;
  if not has_column_privilege('authenticated', 'ats.job_opening', 'client_company_id', 'select') then raise exception 'FAIL: client_company_id is not readable'; end if;
  if pg_get_functiondef('ats.fn_prepare_submission(uuid,integer,uuid,uuid,numeric,numeric)'::regprocedure) ~ 'mfin\.vendor' then raise exception 'FAIL: fn_prepare_submission still reads mfin.vendor'; end if;
  if pg_get_functiondef('ats.fn_record_vendor_metric(uuid,text,date,date,numeric,text)'::regprocedure) ~ 'mfin\.vendor' then raise exception 'FAIL: fn_record_vendor_metric still reads mfin.vendor'; end if;
  if pg_get_functiondef('ats.fn_check_submission_duplicates(uuid,uuid)'::regprocedure) ~ 'mfin\.vendor' then raise exception 'FAIL: fn_check_submission_duplicates still reads mfin.vendor'; end if;
  if has_function_privilege('anon', 'ats.fn_set_primary_contact(uuid,integer)', 'execute') or not has_function_privilege('authenticated', 'ats.fn_set_primary_contact(uuid,integer)', 'execute') then raise exception 'FAIL: fn_set_primary_contact ACL'; end if;
  if has_function_privilege('authenticated', 'ats.tg_job_opening_company()', 'execute') then raise exception 'FAIL: the trigger function is executable by clients'; end if;
end $$;
select '101 verify OK';
