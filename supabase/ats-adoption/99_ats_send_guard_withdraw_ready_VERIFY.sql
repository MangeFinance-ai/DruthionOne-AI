-- READ-ONLY assertions for 99_ats_send_guard_withdraw_ready_PROPOSED.sql. Raises on the first failure.
-- A mistyped signature fails loudly: to_regprocedure(...) is null -> raise, never skipped.
do $$
declare
  r record;
  v_txt text;
  v_pre text;
begin
  -- 1 both functions: security definer, search_path, owner, jsonb, ACL (authenticated only).
  for r in select x.sig, p.oid, p.prosecdef, p.proconfig, p.proowner::regrole::text own, p.proacl, p.proowner
             from (values ('ats.fn_send_submission(uuid,integer,uuid)'),
                          ('ats.fn_withdraw_ready_submission(uuid,integer,text)')) x(sig)
             left join pg_catalog.pg_proc p on p.oid = to_regprocedure(x.sig)
  loop
    if r.oid is null then raise exception 'FAIL: % missing', r.sig; end if;
    if not r.prosecdef then raise exception 'FAIL: % is not security definer', r.sig; end if;
    if r.proconfig is distinct from array['search_path=ats, pg_temp'] then raise exception 'FAIL: % proconfig %', r.sig, r.proconfig; end if;
    if r.own <> 'postgres' then raise exception 'FAIL: % owner %', r.sig, r.own; end if;
    if pg_get_function_result(r.oid) <> 'jsonb' then raise exception 'FAIL: % does not return jsonb', r.sig; end if;
    if not has_function_privilege('authenticated', r.sig, 'EXECUTE') then raise exception 'FAIL: authenticated cannot execute %', r.sig; end if;
    if has_function_privilege('anon', r.sig, 'EXECUTE') then raise exception 'FAIL: anon can execute %', r.sig; end if;
    if exists (select 1 from aclexplode(coalesce(r.proacl, acldefault('f', r.proowner))) a where a.grantee = 0 and a.privilege_type = 'EXECUTE') then
      raise exception 'FAIL: PUBLIC can execute %', r.sig;
    end if;
  end loop;

  -- 2 fn_send_submission is exactly the 99 body.
  if md5(pg_get_functiondef(to_regprocedure('ats.fn_send_submission(uuid,integer,uuid)'))) <> '8e67129856bb7ea5a20ba22b055b3230' then
    raise exception 'FAIL: fn_send_submission is not the 99 body';
  end if;
  -- and the RTR check sits after the status check and before the quota step (pinned independently of the md5).
  v_txt := lower(regexp_replace(pg_get_functiondef(to_regprocedure('ats.fn_send_submission(uuid,integer,uuid)')), '\s+', ' ', 'g'));
  if position('only a ready submission can be sent' in v_txt) = 0
     or position('ats_rtr_revoked' in v_txt) < position('only a ready submission can be sent' in v_txt)
     or position('ats_rtr_revoked' in v_txt) > position('from ats.vendor_requisition_quota' in v_txt) then
    raise exception 'FAIL: fn_send_submission does not refuse a revoked RTR between the status check and the quota step';
  end if;

  -- 3 fn_withdraw_ready_submission: guard, ONE lock (the submission row, org-filtered) before any write, the order
  --   lock -> revision -> reason -> READY-only, no quota, the reason not in the audit row.
  v_txt := lower(regexp_replace(pg_get_functiondef(to_regprocedure('ats.fn_withdraw_ready_submission(uuid,integer,text)')), '\s+', ' ', 'g'));
  if v_txt !~ 'ats\.fn_guard_79 ?\( ?array\[''ats_submission''\], ?''update'' ?\)' then
    raise exception 'FAIL: fn_withdraw_ready_submission is not gated by fn_guard_79(ATS_SUBMISSION, UPDATE)';
  end if;
  v_pre := split_part(v_txt, 'for update', 1);
  if (select count(*) from regexp_matches(v_txt, '\mfor (update|share|no key update|key share)\M', 'g')) <> 1
     or v_pre !~ 'from ats\.submission where organization_id = v_org and id = p_submission_id $'
     or v_pre ~ '\m(update ats\.|insert into|delete from)' then
    raise exception 'FAIL: fn_withdraw_ready_submission does not lock only the submission row FOR UPDATE (org-filtered) before writing';
  end if;
  if not (position('errcode = ''40001''' in v_txt) < position('withdrawal reason is required' in v_txt)
          and position('withdrawal reason is required' in v_txt) < position('if v_sub.status <> ''ready'' then' in v_txt)
          and position('if v_sub.status <> ''ready'' then' in v_txt) < position('update ats.submission set' in v_txt)) then
    raise exception 'FAIL: fn_withdraw_ready_submission order is not revision -> reason -> READY-only -> update';
  end if;
  if v_txt ~ 'vendor_requisition_quota' then raise exception 'FAIL: fn_withdraw_ready_submission touches the vendor quota'; end if;
  if v_txt ~ 'update ats\.submission set [^;]*sent_at' then raise exception 'FAIL: fn_withdraw_ready_submission writes sent_at'; end if;
  if substring(v_txt from 'insert into ats\.audit_event.*$') ~ 'reason' then
    raise exception 'FAIL: fn_withdraw_ready_submission puts the reason in the audit row';
  end if;

  -- 4 audit CHECKs are exactly the 99 supersets.
  if (select pg_get_constraintdef(oid) from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_entity_type_check')
     not like '%''VENDOR_METRIC_POINT''::text, ''RTR_AUTHORIZATION''::text, ''SUBMISSION''::text])))' then
    raise exception 'FAIL: audit_event_entity_type_check is not the 99 superset';
  end if;
  if (select pg_get_constraintdef(oid) from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check')
     not like '%''RTR_REVOKED''::text, ''QUOTA_RELEASED''::text, ''SUBMISSION_WITHDRAWN''::text])))' then
    raise exception 'FAIL: audit_event_action_check is not the 99 superset';
  end if;

  -- 5 no direct client writes on the tables these commands write.
  select string_agg(t || ':' || p, ', ') into v_txt
    from unnest(array['submission','submission_event','audit_event','rtr_authorization','vendor_requisition_quota']) t,
         unnest(array['INSERT','UPDATE','DELETE','TRUNCATE']) p
   where has_table_privilege('authenticated', 'ats.' || t, p) or has_table_privilege('anon', 'ats.' || t, p);
  if v_txt is not null then raise exception 'FAIL: client write privilege on %', v_txt; end if;
end $$;
select 'ats_send_guard_withdraw_ready verify OK';
