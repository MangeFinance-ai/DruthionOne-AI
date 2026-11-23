-- READ-ONLY assertions for 92_ats_rtr_revoke_quota_release_PROPOSED.sql. Raises on the first failure.
-- A mistyped signature fails loudly: to_regprocedure(...) is null -> raise, never skipped.
do $$
declare
  r record;
  v_txt text;
  v_bad text;
begin
  -- 1 functions: security definer, search_path, owner, ACL, guard.
  for r in select x.sig, x.code, p.oid, p.prosecdef, p.proconfig, p.proowner::regrole::text own, p.proacl, p.proowner
             from (values ('ats.fn_revoke_rtr(uuid,text)', 'ats_pipeline'),
                          ('ats.fn_release_quota(uuid,uuid,integer,text)', 'ats_vendor')) x(sig, code)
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
    v_txt := lower(regexp_replace(pg_get_functiondef(r.oid), '\s+', ' ', 'g'));
    if v_txt !~ ('ats\.fn_guard_79 ?\( ?array\[''' || r.code || '''\], ?''update'' ?\)') then
      raise exception 'FAIL: % is not gated by fn_guard_79(%, UPDATE)', r.sig, upper(r.code);
    end if;
    if substring(v_txt from 'insert into ats\.audit_event.*$') ~ 'reason' then
      raise exception 'FAIL: % puts the reason in the audit row', r.sig;
    end if;
  end loop;

  -- 2 fn_revoke_rtr: application locked first, RTR second, both org-filtered, no write before both locks.
  v_txt := lower(regexp_replace(pg_get_functiondef(to_regprocedure('ats.fn_revoke_rtr(uuid,text)')), '\s+', ' ', 'g'));
  if (select count(*) from regexp_matches(v_txt, '\mfor update\M', 'g')) <> 2
     or split_part(v_txt, 'for update', 1) !~ 'from ats\.candidate_application where organization_id = v_org and id = v_app_id $'
     or split_part(v_txt, 'for update', 2) !~ 'from ats\.rtr_authorization where organization_id = v_org and id = p_rtr_id and application_id = v_app_id $'
     or split_part(v_txt, 'for update', 1) || split_part(v_txt, 'for update', 2) ~ '\m(update ats\.|insert into)' then
    raise exception 'FAIL: fn_revoke_rtr does not lock application then RTR (org-filtered) before writing';
  end if;
  if v_txt ~ '\m(update|insert into|delete from) ats\.submission' then raise exception 'FAIL: fn_revoke_rtr touches submissions'; end if;

  -- 3 fn_release_quota: exactly one row lock, on the quota row, org-filtered, before the count check and the write;
  -- an over-release is refused (never clamped).
  v_txt := lower(regexp_replace(pg_get_functiondef(to_regprocedure('ats.fn_release_quota(uuid,uuid,integer,text)')), '\s+', ' ', 'g'));
  if (select count(*) from regexp_matches(v_txt, '\mfor update\M', 'g')) <> 1
     or split_part(v_txt, 'for update', 1) !~ 'from ats\.vendor_requisition_quota where organization_id = v_org and opening_id = p_opening_id and vendor_id = p_vendor_id $'
     or split_part(v_txt, 'for update', 1) ~ '\m(update ats\.|insert into)' then
    raise exception 'FAIL: fn_release_quota does not lock the quota row FOR UPDATE (org-filtered) before writing';
  end if;
  if split_part(v_txt, 'for update', 2) !~ 'if p_count > v_q\.consumed_count then raise exception [^;]*errcode = ''55000''.*update ats\.vendor_requisition_quota set consumed_count = consumed_count - p_count'
     or v_txt ~ 'greatest|least' then
    raise exception 'FAIL: fn_release_quota does not refuse an over-release with 55000 before the update';
  end if;

  -- 4 the rule "a revoked RTR is never used by a new submission" still lives in fn_prepare_submission.
  if to_regprocedure('ats.fn_prepare_submission(uuid,integer,uuid,uuid,numeric,numeric)') is null then
    raise exception 'FAIL: ats.fn_prepare_submission(uuid,integer,uuid,uuid,numeric,numeric) missing';
  end if;
  if lower(regexp_replace(pg_get_functiondef(to_regprocedure('ats.fn_prepare_submission(uuid,integer,uuid,uuid,numeric,numeric)')), '\s+', ' ', 'g'))
     !~ 'from ats\.rtr_authorization r where [^;]*r\.revoked_at is null' then
    raise exception 'FAIL: fn_prepare_submission no longer filters r.revoked_at is null';
  end if;

  -- 5 audit CHECKs are exactly the 92 supersets.
  if (select pg_get_constraintdef(oid) from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_entity_type_check')
     not like '%''VENDOR_QUOTA''::text, ''INTERVIEW_ASSESSMENT''::text%''VENDOR_METRIC_POINT''::text, ''RTR_AUTHORIZATION''::text])))' then
    raise exception 'FAIL: audit_event_entity_type_check is not the 92 superset';
  end if;
  if (select pg_get_constraintdef(oid) from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check')
     not like '%''VENDOR_METRIC_RECORDED''::text, ''INTERVIEW_CANCELLED''::text, ''INTERVIEW_RESCHEDULED''::text, ''RTR_REVOKED''::text, ''QUOTA_RELEASED''::text])))' then
    raise exception 'FAIL: audit_event_action_check is not the 92 superset';
  end if;

  -- 6 no direct client writes on the tables these commands write.
  select string_agg(t || ':' || p, ', ') into v_bad
    from unnest(array['rtr_authorization','vendor_requisition_quota','audit_event']) t, unnest(array['INSERT','UPDATE','DELETE','TRUNCATE']) p
   where has_table_privilege('authenticated', 'ats.' || t, p) or has_table_privilege('anon', 'ats.' || t, p);
  if v_bad is not null then raise exception 'FAIL: client write privilege on %', v_bad; end if;
end $$;
select 'ats_rtr_revoke_quota_release verify OK';
