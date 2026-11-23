-- READ-ONLY assertions for 98. Raises on the first failure.
do $$
declare r record; v_txt text; v_ac text; v_bad text;
begin
  for r in select x.sig, x.priv, p.oid, p.prosecdef, p.proconfig, p.proowner::regrole::text own, p.proacl, p.proowner
             from (values ('ats.fn_set_submission_message(uuid,integer,text[],text,text)','update'), ('ats.fn_check_submission_duplicates(uuid,uuid)','read')) x(sig, priv)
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
    if v_txt !~ ('ats\.fn_guard_79 ?\( ?array\[''ats_submission''\], ?''' || r.priv || ''' ?\)') then raise exception 'FAIL: % wrong guard', r.sig; end if;
  end loop;
  v_txt := lower(regexp_replace(pg_get_functiondef(to_regprocedure('ats.fn_check_submission_duplicates(uuid,uuid)')), '\s+', ' ', 'g'));
  if v_txt ~ '(bill_rate|pay_rate|payload_snapshot|recipient)' then raise exception 'FAIL: duplicate check touches a rate, payload or recipient'; end if;
  if v_txt ~ '\m(insert into|update ats|delete from)\M' then raise exception 'FAIL: duplicate check writes'; end if;
  v_txt := lower(regexp_replace(pg_get_functiondef(to_regprocedure('ats.fn_set_submission_message(uuid,integer,text[],text,text)')), '\s+', ' ', 'g'));
  if substring(v_txt from 'insert into ats\.audit_event.*$') ~ 'cc_emails|subject|cover|p_cc' then raise exception 'FAIL: message content in the audit row'; end if;
  if v_txt !~ 'for update' then raise exception 'FAIL: no row lock'; end if;
  select string_agg(a.attname, ',') into v_bad from pg_attribute a where a.attrelid='ats.submission'::regclass and a.attname in ('bill_rate','pay_rate') and a.attacl is not null;
  if v_bad is not null then raise exception 'FAIL: rate columns carry a column ACL: %', v_bad; end if;
  if not (has_column_privilege('authenticated','ats.submission','cc_emails','SELECT') and has_column_privilege('authenticated','ats.submission','subject','SELECT') and has_column_privilege('authenticated','ats.submission','cover_letter','SELECT')) then
    raise exception 'FAIL: the three message columns are not readable';
  end if;
  if has_column_privilege('authenticated','ats.submission','bill_rate','SELECT') or has_column_privilege('authenticated','ats.submission','pay_rate','SELECT') then raise exception 'FAIL: a rate column became readable'; end if;
  if has_table_privilege('authenticated','ats.submission','UPDATE') or has_table_privilege('authenticated','ats.submission','INSERT') then raise exception 'FAIL: client write on submission'; end if;
  select pg_get_constraintdef(oid) into v_ac from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check';
  if v_ac not like '%''HANDOFF_RECORDED''::text, ''SUBMISSION_MESSAGE_SET''::text])))' then raise exception 'FAIL: action CHECK is not the 98 superset'; end if;
end $$;
select 'ats_submission_message_duplicates verify OK';
