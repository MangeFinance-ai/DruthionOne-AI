-- READ-ONLY assertions for 73_ats_commands_PROPOSED.sql. Raises on the first failure.
do $$
declare
  s text;
  v_oid oid;
  p record;
begin
  foreach s in array array[
    'ats.fn_create_application(uuid,uuid)',
    'ats.fn_transition_stage(uuid,integer,text,text)',
    'ats.fn_sign_rtr(uuid,text,text,text,text,text,text,date)',
    'ats.fn_prepare_submission(uuid,integer,uuid,uuid,numeric,numeric)',
    'ats.fn_send_submission(uuid,integer,uuid)',
    'ats.fn_reserve_vendor_quota(uuid,uuid,integer)',
    'ats.fn_log_submission_event(uuid,integer,text,text,text)',
    'ats.fn_schedule_interview(uuid,text,text,timestamptz,timestamptz,text,text,jsonb)',
    'ats.fn_submit_scorecard(uuid,text,text,numeric,numeric,numeric,numeric)',
    'ats.fn_decide_offer(uuid,integer,text)'] loop
    v_oid := pg_catalog.to_regprocedure(s);
    if v_oid is null then raise exception 'missing function %', s; end if;
    select * into p from pg_catalog.pg_proc where oid = v_oid;
    if pg_catalog.pg_get_function_result(v_oid) <> 'jsonb' then raise exception '% does not return jsonb', s; end if;
    if not p.prosecdef then raise exception '% is not security definer', s; end if;
    if pg_catalog.pg_get_userbyid(p.proowner) <> 'postgres' then raise exception '% not owned by postgres', s; end if;
    -- Postgres stores SET search_path = ats, pg_temp as the literal 'search_path=ats, pg_temp' (same form as live wfo.fn_cancel_leave_request).
    if not coalesce('search_path=ats, pg_temp' = any(p.proconfig), false) then
      raise exception '% search_path is not exactly ats, pg_temp: %', s, p.proconfig;
    end if;
    if exists (select 1 from unnest(p.proconfig) c where c like 'search_path=%' and c ~ '\mpublic\M') then
      raise exception '% has public on its search_path', s;
    end if;
    -- NULL proacl means default privileges, which give PUBLIC execute.
    if p.proacl is null or exists (select 1 from pg_catalog.aclexplode(p.proacl) a where a.grantee = 0 and a.privilege_type = 'EXECUTE') then
      raise exception '% is executable by PUBLIC', s;
    end if;
    if pg_catalog.has_function_privilege('anon', v_oid, 'EXECUTE') then raise exception '% is executable by anon', s; end if;
    -- 74_ats_commands_gaps_PROPOSED.sql revokes authenticated's EXECUTE on fn_reserve_vendor_quota (it creates
    -- ats.audit_event, so to_regclass('ats.audit_event') is not null means 74 is applied). Before 74 authenticated
    -- must execute it; after 74 it must NOT. Every other function must stay executable by authenticated.
    if s = 'ats.fn_reserve_vendor_quota(uuid,uuid,integer)' and pg_catalog.to_regclass('ats.audit_event') is not null then
      if pg_catalog.has_function_privilege('authenticated', v_oid, 'EXECUTE') then
        raise exception '% executable by authenticated after 74', s;
      end if;
    elsif not pg_catalog.has_function_privilege('authenticated', v_oid, 'EXECUTE') then
      raise exception '% not executable by authenticated', s;
    end if;
  end loop;
end $$;

select 'ats_commands verify OK' as result;
