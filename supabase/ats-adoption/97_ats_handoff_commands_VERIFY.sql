-- READ-ONLY assertions for 97. Raises on the first failure.
do $$
declare r record; v_txt text; v_ac text; v_et text;
begin
  for r in select x.sig, x.priv, p.oid, p.prosecdef, p.proconfig, p.proowner::regrole::text own, p.proacl, p.proowner
             from (values ('ats.fn_get_handoff_prefill(uuid)','read'), ('ats.fn_authorize_handoff(uuid,integer)','approve'), ('ats.fn_record_handoff(uuid,integer,uuid)','approve')) x(sig, priv)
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
    if v_txt !~ ('ats\.fn_guard_79 ?\( ?array\[''ats_handoff''\], ?''' || r.priv || ''' ?\)') then raise exception 'FAIL: % is not gated by fn_guard_79(ATS_HANDOFF, %)', r.sig, upper(r.priv); end if;
    if v_txt ~ '(bill_rate|pay_rate|pay_rate_max|rate_unit)' then raise exception 'FAIL: % touches a rate column', r.sig; end if;
  end loop;
  v_txt := lower(regexp_replace(pg_get_functiondef(to_regprocedure('ats.fn_record_handoff(uuid,integer,uuid)')), '\s+', ' ', 'g'));
  if position('from ats.candidate_application where organization_id = v_org and id = p_application_id for update' in v_txt) = 0
     or position('from ats.candidate where organization_id = v_org and id = v_app.candidate_id for update' in v_txt) <= position('from ats.candidate_application where organization_id = v_org and id = p_application_id for update' in v_txt) then
    raise exception 'FAIL: fn_record_handoff does not lock the application then the candidate';
  end if;
  if substring(v_txt from 'insert into ats\.audit_event.*$') ~ 'reason|full_name|email' then raise exception 'FAIL: personal data in the audit row'; end if;
  if (select count(*) from pg_indexes where schemaname='ats' and indexname in ('candidate_application_wfo_employee_uidx','candidate_wfo_employee_uidx') and indexdef ~ 'UNIQUE') <> 2 then
    raise exception 'FAIL: the two unique wfo_employee_id indexes are missing';
  end if;
  select pg_get_constraintdef(oid) into v_et from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_entity_type_check';
  select pg_get_constraintdef(oid) into v_ac from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check';
  if v_et not like '%''SUBMISSION''::text, ''APPLICATION''::text])))' then raise exception 'FAIL: entity CHECK is not the 97 superset'; end if;
  if v_ac not like '%''INTERVIEW_PANEL_SET''::text, ''HANDOFF_AUTHORIZED''::text, ''HANDOFF_RECORDED''::text%' then raise exception 'FAIL: action CHECK is not the 97 superset'; end if;
end $$;
select 'ats_handoff_commands verify OK';
