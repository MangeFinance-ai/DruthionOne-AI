-- READ-ONLY assertions for 100. Raises on the first failure.
do $$
declare r record; v_txt text; v_bad text;
begin
  for r in select x.sig, p.oid, p.prosecdef, p.proconfig, p.proowner::regrole::text own, p.proacl, p.proowner
             from (values ('ats.fn_retrieval_plan()'), ('ats.fn_stage_retrieved_jobs(uuid,jsonb,text)')) x(sig)
             left join pg_catalog.pg_proc p on p.oid = to_regprocedure(x.sig)
  loop
    if r.oid is null then raise exception 'FAIL: % missing', r.sig; end if;
    if not r.prosecdef then raise exception 'FAIL: % is not security definer', r.sig; end if;
    if r.proconfig is distinct from array['search_path=ats, pg_temp'] then raise exception 'FAIL: % proconfig %', r.sig, r.proconfig; end if;
    if r.own <> 'postgres' then raise exception 'FAIL: % owner %', r.sig, r.own; end if;
    if pg_get_function_result(r.oid) <> 'jsonb' then raise exception 'FAIL: % does not return jsonb', r.sig; end if;
    if not has_function_privilege('authenticated', r.sig, 'EXECUTE') then raise exception 'FAIL: authenticated cannot execute %', r.sig; end if;
    if has_function_privilege('anon', r.sig, 'EXECUTE') then raise exception 'FAIL: anon can execute %', r.sig; end if;
    if exists (select 1 from aclexplode(coalesce(r.proacl, acldefault('f', r.proowner))) a where a.grantee = 0 and a.privilege_type = 'EXECUTE') then raise exception 'FAIL: PUBLIC can execute %', r.sig; end if;
    v_txt := lower(regexp_replace(pg_get_functiondef(r.oid), '\s+', ' ', 'g'));
    if v_txt !~ 'ats\.fn_guard_79 ?\( ?array\[''ats_opening''\], ?''create'' ?\)' then raise exception 'FAIL: % is not gated by fn_guard_79(ATS_OPENING, CREATE)', r.sig; end if;
    if v_txt ~ '(bill_rate|pay_rate|pay_rate_max|rate_unit|candidate_document|submission)' then raise exception 'FAIL: % touches a rate, document or submission', r.sig; end if;
  end loop;
  v_txt := lower(regexp_replace(pg_get_functiondef('ats.fn_retrieval_plan()'::regprocedure), '\s+', ' ', 'g'));
  if position('skip locked' in v_txt) = 0 or position('interval ''60 seconds''' in v_txt) = 0 then raise exception 'FAIL: fn_retrieval_plan does not claim sources with a 60 s rate limit'; end if;
  v_txt := lower(regexp_replace(pg_get_functiondef('ats.fn_stage_retrieved_jobs(uuid,jsonb,text)'::regprocedure), '\s+', ' ', 'g'));
  if position('> 100' in v_txt) = 0 or position('> 1000' in v_txt) = 0 then raise exception 'FAIL: fn_stage_retrieved_jobs has no 100 / 1000 caps'; end if;
  if v_txt !~ 'where ats\.retrieved_job\.status = ''queued''' then raise exception 'FAIL: a DISCARDED job can be overwritten'; end if;
  -- tables: RLS on and forced, both restrictive policies, no client DELETE, no table-level write
  for r in select c.relname, c.relrowsecurity, c.relforcerowsecurity from pg_class c where c.relnamespace = 'ats'::regnamespace and c.relname in ('job_source','retrieved_job') loop
    if not (r.relrowsecurity and r.relforcerowsecurity) then raise exception 'FAIL: % RLS is not enabled and forced', r.relname; end if;
    if (select count(*) from pg_policy where polrelid = ('ats.' || r.relname)::regclass and polname in ('active_organization_only','must_change_password_guard') and not polpermissive) <> 2 then
      raise exception 'FAIL: % lacks the two restrictive policies', r.relname;
    end if;
    if has_table_privilege('authenticated', 'ats.' || r.relname, 'DELETE') or has_table_privilege('authenticated', 'ats.' || r.relname, 'TRUNCATE') then raise exception 'FAIL: client DELETE/TRUNCATE on %', r.relname; end if;
    if has_table_privilege('anon', 'ats.' || r.relname, 'SELECT') then raise exception 'FAIL: anon can read %', r.relname; end if;
  end loop;
  if (select count(*) from pg_class where relnamespace = 'ats'::regnamespace and relname in ('job_source','retrieved_job')) <> 2 then raise exception 'FAIL: a 100 table is missing'; end if;
  if has_table_privilege('authenticated', 'ats.retrieved_job', 'INSERT') or has_table_privilege('authenticated', 'ats.retrieved_job', 'UPDATE')
     or has_any_column_privilege('authenticated', 'ats.retrieved_job', 'INSERT') then raise exception 'FAIL: the queue is client-writable beyond a dismissal'; end if;
  select string_agg(a.attname, ',' order by a.attname) into v_bad from pg_attribute a
   where a.attrelid = 'ats.retrieved_job'::regclass and a.attnum > 0 and not a.attisdropped and has_column_privilege('authenticated', 'ats.retrieved_job', a.attname, 'UPDATE');
  if v_bad is distinct from 'status' then raise exception 'FAIL: retrieved_job client-updatable columns are %', v_bad; end if;
  select string_agg(a.attname, ',' order by a.attname) into v_bad from pg_attribute a
   where a.attrelid = 'ats.job_source'::regclass and a.attnum > 0 and not a.attisdropped and has_column_privilege('authenticated', 'ats.job_source', a.attname, 'UPDATE');
  if v_bad is distinct from 'is_active,label' then raise exception 'FAIL: job_source client-updatable columns are %', v_bad; end if;
  select string_agg(a.attname, ',' order by a.attname) into v_bad from pg_attribute a
   where a.attrelid = 'ats.job_source'::regclass and a.attnum > 0 and not a.attisdropped and has_column_privilege('authenticated', 'ats.job_source', a.attname, 'INSERT');
  if v_bad is distinct from 'is_active,label,organization_id,url' then raise exception 'FAIL: job_source client-insertable columns are %', v_bad; end if;
  if (select count(*) from pg_policy where polrelid = 'ats.retrieved_job'::regclass and polname in ('retrieved_job_read','retrieved_job_dismiss')) <> 2
     or (select count(*) from pg_policy where polrelid = 'ats.job_source'::regclass and polname in ('job_source_read','job_source_create','job_source_update')) <> 3 then
    raise exception 'FAIL: a read / write policy is missing';
  end if;
  if (select pg_get_expr(polqual, polrelid) from pg_policy where polrelid = 'ats.retrieved_job'::regclass and polname = 'retrieved_job_read') not like '%expires_at > now()%' then
    raise exception 'FAIL: expired queue rows are readable';
  end if;
  if exists (select 1 from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check' and pg_get_constraintdef(oid) like '%RETRIEV%') then
    raise exception 'FAIL: 100 must not touch the audit CHECKs';
  end if;
end $$;
select 'ats_retrieved_jobs verify OK';
