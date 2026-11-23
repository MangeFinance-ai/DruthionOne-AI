-- READ-ONLY assertions for 94_ats_interview_panel_PROPOSED.sql. Raises on the first failure.
-- A mistyped signature fails loudly: to_regprocedure(...) is null -> raise, never skipped.
do $$
declare
  r record;
  v_txt text;
  v_pre text;
  v_bad text;
  v_ac text;
begin
  -- 1 both functions: security definer, search_path, owner, jsonb, ACL (authenticated only).
  for r in select x.sig, p.oid, p.prosecdef, p.proconfig, p.proowner::regrole::text own, p.proacl, p.proowner
             from (values ('ats.fn_set_interview_panel(uuid,integer,uuid[])'),
                          ('ats.fn_submit_scorecard(uuid,text,text,numeric,numeric,numeric,numeric)')) x(sig)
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

  -- 2 fn_submit_scorecard is exactly the 94 body, and the panel check sits after the immutability and cancelled checks
  --   and before the insert (pinned independently of the md5).
  if md5(pg_get_functiondef(to_regprocedure('ats.fn_submit_scorecard(uuid,text,text,numeric,numeric,numeric,numeric)'))) <> 'a06aa8de3a742a4125b7156e8ebc0c27' then
    raise exception 'FAIL: fn_submit_scorecard is not the 94 body';
  end if;
  v_txt := lower(regexp_replace(pg_get_functiondef(to_regprocedure('ats.fn_submit_scorecard(uuid,text,text,numeric,numeric,numeric,numeric)')), '\s+', ' ', 'g'));
  if not (position('a submitted scorecard cannot be changed' in v_txt) < position('interview is cancelled or a no-show' in v_txt)
          and position('interview is cancelled or a no-show' in v_txt) < position('ats_not_on_panel' in v_txt)
          and position('ats_not_on_panel' in v_txt) < position('insert into ats.interview_scorecard' in v_txt)) then
    raise exception 'FAIL: fn_submit_scorecard panel check is not between the cancelled check and the insert';
  end if;
  if v_txt !~ 'exists \(select 1 from ats\.interview_panelist p where p\.organization_id = v_org and p\.interview_id = v_iv\.id\) and not exists \(select 1 from ats\.interview_panelist p where p\.organization_id = v_org and p\.interview_id = v_iv\.id and p\.auth_user_id = v_uid\)' then
    raise exception 'FAIL: fn_submit_scorecard panel check is not "panel exists and caller is not on it" (org-filtered)';
  end if;

  -- 3 fn_set_interview_panel: guard, application then interview (both FOR UPDATE, org-filtered) before any write,
  --   the order lock -> revision -> validation -> state -> replay -> writes, no people in the audit row.
  v_txt := lower(regexp_replace(pg_get_functiondef(to_regprocedure('ats.fn_set_interview_panel(uuid,integer,uuid[])')), '\s+', ' ', 'g'));
  if v_txt !~ 'ats\.fn_guard_79 ?\( ?array\[''ats_interview''\], ?''update'' ?\)' then
    raise exception 'FAIL: fn_set_interview_panel is not gated by fn_guard_79(ATS_INTERVIEW, UPDATE)';
  end if;
  if (select count(*) from regexp_matches(v_txt, '\mfor update\M', 'g')) <> 2
     or split_part(v_txt, 'for update', 1) !~ 'from ats\.candidate_application where organization_id = v_org and id = v_app_id $'
     or split_part(v_txt, 'for update', 2) !~ 'from ats\.interview where organization_id = v_org and id = p_interview_id and application_id = v_app_id $'
     or split_part(v_txt, 'for update', 1) || split_part(v_txt, 'for update', 2) ~ '\m(update ats\.|insert into|delete from)' then
    raise exception 'FAIL: fn_set_interview_panel does not lock application then interview (org-filtered) before writing';
  end if;
  if not (position('errcode = ''40001''' in v_txt) < position('the panel must be a list of people' in v_txt)
          and position('the panel must be a list of people' in v_txt) < position('at most 20 people' in v_txt)
          and position('at most 20 people' in v_txt) < position('v_iv.status not in (''requested'',''scheduled'',''rescheduled'')' in v_txt)
          and position('v_iv.status not in (''requested'',''scheduled'',''rescheduled'')' in v_txt) < position('if v_old = v_new then' in v_txt)
          and position('if v_old = v_new then' in v_txt) < position('delete from ats.interview_panelist' in v_txt)) then
    raise exception 'FAIL: fn_set_interview_panel order is not revision -> validation -> state -> replay -> writes';
  end if;
  if substring(v_txt from 'insert into ats\.audit_event.*? return jsonb_build_object') ~ '\m(auth_user_id|panelists|reason)\M' then
    raise exception 'FAIL: fn_set_interview_panel puts people in the audit row';
  end if;

  -- 4 the table: RLS enabled + forced, exactly the three policies, authenticated can only SELECT, anon nothing.
  if not exists (select 1 from pg_class where oid = 'ats.interview_panelist'::regclass and relrowsecurity and relforcerowsecurity) then
    raise exception 'FAIL: ats.interview_panelist RLS is not enabled and forced';
  end if;
  select string_agg(polname || ':' || polcmd::text || ':' || polpermissive::text, ',' order by polname) into v_bad from pg_policy where polrelid = 'ats.interview_panelist'::regclass;
  if v_bad is distinct from 'active_organization_only:*:false,interview_panelist_read:r:true,must_change_password_guard:*:false' then
    raise exception 'FAIL: ats.interview_panelist policies are %', v_bad;
  end if;
  select string_agg(p, ', ') into v_bad from unnest(array['INSERT','UPDATE','DELETE','TRUNCATE']) p
   where has_table_privilege('authenticated', 'ats.interview_panelist', p) or has_table_privilege('anon', 'ats.interview_panelist', p);
  if v_bad is not null then raise exception 'FAIL: client write privilege on ats.interview_panelist: %', v_bad; end if;
  if has_table_privilege('anon', 'ats.interview_panelist', 'SELECT') or not has_table_privilege('authenticated', 'ats.interview_panelist', 'SELECT') then
    raise exception 'FAIL: ats.interview_panelist SELECT grants are wrong';
  end if;

  -- 5 the action CHECK ends with the 94 value.
  select pg_get_constraintdef(oid) into v_ac from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check';
  if v_ac not like '%''SUBMISSION_WITHDRAWN''::text, ''INTERVIEW_PANEL_SET''::text])))' then
    raise exception 'FAIL: audit_event_action_check is not the 94 superset';
  end if;
end $$;
select 'ats_interview_panel verify OK';
