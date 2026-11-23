-- READ-ONLY assertions for 95_ats_documents_bucket_PROPOSED.sql. Raises on the first failure.
-- A mistyped signature fails loudly: to_regprocedure(...) is null -> raise, never skipped.
do $$
declare
  r record;
  v_txt text;
  v_bad text;
begin
  -- 1 both helper functions: security definer, stable, search_path, owner, boolean, ACL (authenticated only).
  for r in select x.sig, p.oid, p.prosecdef, p.provolatile, p.proconfig, p.proowner::regrole::text own, p.proacl, p.proowner
             from (values ('ats.fn_document_object_writable(text)'), ('ats.fn_document_object_readable(text)')) x(sig)
             left join pg_catalog.pg_proc p on p.oid = to_regprocedure(x.sig)
  loop
    if r.oid is null then raise exception 'FAIL: % missing', r.sig; end if;
    if not r.prosecdef then raise exception 'FAIL: % is not security definer', r.sig; end if;
    if r.provolatile <> 's' then raise exception 'FAIL: % is not stable', r.sig; end if;
    if r.proconfig is distinct from array['search_path=ats, pg_temp'] then raise exception 'FAIL: % proconfig %', r.sig, r.proconfig; end if;
    if r.own <> 'postgres' then raise exception 'FAIL: % owner %', r.sig, r.own; end if;
    if pg_get_function_result(r.oid) <> 'boolean' then raise exception 'FAIL: % does not return boolean', r.sig; end if;
    if not has_function_privilege('authenticated', r.sig, 'EXECUTE') then raise exception 'FAIL: authenticated cannot execute %', r.sig; end if;
    if has_function_privilege('anon', r.sig, 'EXECUTE') then raise exception 'FAIL: anon can execute %', r.sig; end if;
    if exists (select 1 from aclexplode(coalesce(r.proacl, acldefault('f', r.proowner))) a where a.grantee = 0 and a.privilege_type = 'EXECUTE') then
      raise exception 'FAIL: PUBLIC can execute %', r.sig;
    end if;
  end loop;

  -- 2 writable: session guard, organization = first path part, exactly three folders, privilege codes, org-filtered lookups.
  v_txt := lower(regexp_replace(pg_get_functiondef(to_regprocedure('ats.fn_document_object_writable(text)')), '\s+', ' ', 'g'));
  if v_txt !~ 'fn_session_must_change_password\(\) is not false' or v_txt !~ 'array_length\(v_parts, 1\), 0\) <> 3 or v_parts\[1\] <> v_org::text'
     or v_txt !~ 'fn_can\(array\[''ats_candidate''\], ''create''\)' or v_txt !~ 'fn_can\(array\[''ats_pipeline''\], ''update''\)'
     or v_txt !~ 'from ats\.candidate c where c\.organization_id = v_org and c\.id = v_parts\[2\]::uuid'
     or v_txt !~ 'from ats\.candidate_application a where a\.organization_id = v_org and a\.id = v_parts\[3\]::uuid' then
    raise exception 'FAIL: fn_document_object_writable does not enforce session + org prefix + three folders + CREATE/UPDATE grant + org-filtered parents';
  end if;

  -- 3 readable: same session/org/folder rules; ONLY registered, org-filtered rows grant a read; READ codes = the tables' own.
  v_txt := lower(regexp_replace(pg_get_functiondef(to_regprocedure('ats.fn_document_object_readable(text)')), '\s+', ' ', 'g'));
  if v_txt !~ 'fn_session_must_change_password\(\) is not false' or v_txt !~ 'array_length\(v_parts, 1\), 0\) <> 3 or v_parts\[1\] <> v_org::text'
     or v_txt !~ 'from ats\.candidate_document d where d\.organization_id = v_org and d\.storage_path = p_name'
     or v_txt !~ 'from ats\.rtr_authorization r where r\.organization_id = v_org and r\.evidence_storage_path = p_name'
     or v_txt !~ 'fn_can\(array\[''ats_candidate'',''ats_submission''\], ''read''\)'
     or v_txt !~ 'fn_can\(array\[''ats_candidate'',''ats_submission'',''ats_pipeline''\], ''read''\)'
     then
    raise exception 'FAIL: fn_document_object_readable does not require a registered org-filtered row and a READ grant';
  end if;

  -- 4 bucket: private, 10 MB, the five mime types.
  if not exists (select 1 from storage.buckets where id = 'ats-documents' and name = 'ats-documents' and public = false and file_size_limit = 10485760
                 and allowed_mime_types @> array['application/pdf', 'image/png', 'image/jpeg', 'application/msword', 'application/vnd.openxmlformats-officedocument.wordprocessingml.document']
                 and cardinality(allowed_mime_types) = 5) then
    raise exception 'FAIL: bucket ats-documents is missing, public, or has the wrong size / mime settings';
  end if;

  -- 5 policies: exactly INSERT and SELECT for authenticated, permissive, bound to the bucket and the helper; no UPDATE / DELETE / ALL.
  select string_agg(policyname || ':' || cmd || ':' || permissive || ':' || array_to_string(roles, ','), ' ; ' order by policyname) into v_bad
    from pg_policies where schemaname = 'storage' and tablename = 'objects' and (qual like '%ats-documents%' or with_check like '%ats-documents%' or policyname like 'ats\_documents\_%');
  if v_bad is distinct from 'ats_documents_insert:INSERT:PERMISSIVE:authenticated ; ats_documents_select:SELECT:PERMISSIVE:authenticated' then
    raise exception 'FAIL: storage policies for ats-documents are %', v_bad;
  end if;
  if (select with_check from pg_policies where schemaname = 'storage' and policyname = 'ats_documents_insert') not like '%ats.fn_document_object_writable(name)%'
     or (select qual from pg_policies where schemaname = 'storage' and policyname = 'ats_documents_select') not like '%ats.fn_document_object_readable(name)%' then
    raise exception 'FAIL: a storage policy does not call its helper function';
  end if;
end $$;
select 'ats_documents_bucket verify OK';
