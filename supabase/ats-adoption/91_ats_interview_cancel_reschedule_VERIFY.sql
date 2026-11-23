-- READ-ONLY assertions for 91_ats_interview_cancel_reschedule_PROPOSED.sql. Raises on the first failure.
-- A mistyped signature fails loudly: to_regprocedure(...) is null -> raise, never skipped.
do $$
declare
  r record;
  v_bad text;
  v_txt text;
begin
  -- 1 functions: security definer, search_path, owner, ACL.
  for r in select x.sig, p.oid, p.prosecdef, p.proconfig, p.proowner::regrole::text own, p.proacl, p.proowner
             from unnest(array['ats.fn_cancel_interview(uuid,integer,text)',
                               'ats.fn_reschedule_interview(uuid,integer,timestamptz,timestamptz,text,text)']) x(sig)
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

    -- 2 body: guard, then application lock, then interview lock, then the write; reason never in the audit row.
    v_txt := lower(regexp_replace(pg_get_functiondef(r.oid), '\s+', ' ', 'g'));
    if v_txt !~ 'ats\.fn_guard_79 ?\( ?array\[''ats_interview''\], ?''update'' ?\)' then
      raise exception 'FAIL: % is not gated by fn_guard_79(ATS_INTERVIEW, UPDATE)', r.sig;
    end if;
    if (select count(*) from regexp_matches(v_txt, '\mfor update\M', 'g')) <> 2 then
      raise exception 'FAIL: % does not take exactly two row locks', r.sig;
    end if;
    if split_part(v_txt, 'for update', 1) !~ 'from ats\.candidate_application where organization_id = v_org and id = v_app_id $' then
      raise exception 'FAIL: % does not lock the application first (org-filtered)', r.sig;
    end if;
    if split_part(v_txt, 'for update', 2) !~ 'from ats\.interview where organization_id = v_org and id = p_interview_id and application_id = v_app_id $' then
      raise exception 'FAIL: % does not lock the interview second (org-filtered)', r.sig;
    end if;
    if split_part(v_txt, 'for update', 1) || split_part(v_txt, 'for update', 2) ~ '\m(update ats\.|insert into)' then
      raise exception 'FAIL: % writes before both locks are held', r.sig;
    end if;
    if split_part(v_txt, 'for update', 3) !~ '^[^;]*; if not found then[^;]*; end if; if p_expected_revision is distinct from v_iv\.revision then' then
      raise exception 'FAIL: % does not check the revision right after the locks', r.sig;
    end if;
    if substring(v_txt from 'insert into ats\.audit_event.*$') ~ 'reason|starts_at|ends_at|timezone|location' then
      raise exception 'FAIL: % puts a reason, time or location in the audit row', r.sig;
    end if;
  end loop;

  -- 3 cancel_reason column + named constraint.
  if not exists (select 1 from pg_attribute where attrelid = 'ats.interview'::regclass and attname = 'cancel_reason' and not attisdropped
                    and atttypid = 'text'::regtype and not attnotnull and not atthasdef) then
    raise exception 'FAIL: ats.interview.cancel_reason is not a nullable text column without default';
  end if;
  if (select pg_get_constraintdef(oid) from pg_constraint where conrelid = 'ats.interview'::regclass and conname = 'interview_cancel_reason_length_check')
     is distinct from 'CHECK ((char_length(cancel_reason) <= 500))' then
    raise exception 'FAIL: interview_cancel_reason_length_check is missing or not char_length <= 500';
  end if;

  -- 4 no grant changed on ats.interview: authenticated holds table-level SELECT only (core state), anon nothing,
  -- no column-level ACL anywhere, the three core policies only.
  select string_agg(g || ':' || p, ', ') into v_bad
    from unnest(array['authenticated','anon']) g,
         unnest(array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) p
   where has_table_privilege(g, 'ats.interview', p) <> (g = 'authenticated' and p = 'SELECT');
  if v_bad is not null then raise exception 'FAIL: ats.interview table privileges differ from the core state: %', v_bad; end if;
  if exists (select 1 from pg_class c, aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a
              where c.oid = 'ats.interview'::regclass and a.grantee = 0) then
    raise exception 'FAIL: PUBLIC holds a privilege on ats.interview';
  end if;
  select string_agg(attname, ', ') into v_bad from pg_attribute
   where attrelid = 'ats.interview'::regclass and attnum > 0 and not attisdropped and attacl is not null;
  if v_bad is not null then raise exception 'FAIL: column-level ACL on ats.interview: %', v_bad; end if;
  if (select array_agg(polname::text order by polname) from pg_policy where polrelid = 'ats.interview'::regclass)
     is distinct from array['active_organization_only','interview_read','must_change_password_guard'] then
    raise exception 'FAIL: policies on ats.interview are not the three core ones';
  end if;

  -- 5 audit action CHECK: 79's list immediately followed by the two 91 actions (later migrations may append more).
  if (select pg_get_constraintdef(oid) from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check')
     not like '%''VENDOR_METRIC_RECORDED''::text, ''INTERVIEW_CANCELLED''::text, ''INTERVIEW_RESCHEDULED''::text%' then
    raise exception 'FAIL: audit_event_action_check is not a 91 superset';
  end if;
  if has_table_privilege('authenticated', 'ats.audit_event', 'INSERT') or has_table_privilege('authenticated', 'ats.audit_event', 'UPDATE') then
    raise exception 'FAIL: client write privilege on ats.audit_event';
  end if;
end $$;
select 'ats_interview_cancel_reschedule verify OK';
