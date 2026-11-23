-- READ-ONLY assertions for 79_ats_write_paths_PROPOSED.sql. Raises on the first failure.
do $$
declare
  r record;
  v_bad text;
begin
  -- 1 public functions: security definer (fn_sla_state: invoker, immutable), search_path, owner, ACL.
  for r in select x.sig, x.secdef, x.cfg, p.oid is not null present, p.prosecdef, p.proconfig, p.proowner::regrole::text own
             from (values
               ('ats.fn_create_assessment(uuid,text,text,text,integer)', true, array['search_path=ats, pg_temp']),
               ('ats.fn_set_assessment_status(uuid,integer,text)', true, array['search_path=ats, pg_temp']),
               ('ats.fn_record_response(uuid,uuid,uuid,text,numeric,jsonb)', true, array['search_path=ats, pg_temp']),
               ('ats.fn_record_screening_evidence(uuid,text,text,text)', true, array['search_path=ats, pg_temp']),
               ('ats.fn_request_rating_improvement(uuid,numeric)', true, array['search_path=ats, pg_temp']),
               ('ats.fn_advance_rating_request(uuid,integer,text,text)', true, array['search_path=ats, pg_temp']),
               ('ats.fn_sla_state(timestamptz,timestamptz,timestamptz,timestamptz,timestamptz)', false, array['search_path=""']),
               ('ats.fn_start_sla_clock(text,uuid,timestamptz,timestamptz)', true, array['search_path=ats, pg_temp']),
               ('ats.fn_pause_sla_clock(uuid,integer)', true, array['search_path=ats, pg_temp']),
               ('ats.fn_resume_sla_clock(uuid,integer)', true, array['search_path=ats, pg_temp']),
               ('ats.fn_complete_sla_clock(uuid,integer)', true, array['search_path=ats, pg_temp']),
               ('ats.fn_read_sla_clocks(text,uuid[])', true, array['search_path=ats, pg_temp']),
               ('ats.fn_record_vendor_metric(uuid,text,date,date,numeric,text)', true, array['search_path=ats, pg_temp'])) x(sig, secdef, cfg)
             left join pg_catalog.pg_proc p on p.oid = to_regprocedure(x.sig)
  loop
    if not r.present then raise exception 'FAIL: % missing', r.sig; end if;
    if r.prosecdef <> r.secdef then raise exception 'FAIL: % security definer = %', r.sig, r.prosecdef; end if;
    if r.proconfig is distinct from r.cfg then raise exception 'FAIL: % proconfig %', r.sig, r.proconfig; end if;
    if r.own <> 'postgres' then raise exception 'FAIL: % owner %', r.sig, r.own; end if;
    if not has_function_privilege('authenticated', r.sig, 'EXECUTE') then raise exception 'FAIL: authenticated cannot execute %', r.sig; end if;
    if has_function_privilege('anon', r.sig, 'EXECUTE') then raise exception 'FAIL: anon can execute %', r.sig; end if;
    if exists (select 1 from pg_catalog.pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
                where p.oid = to_regprocedure(r.sig) and a.grantee = 0 and a.privilege_type = 'EXECUTE') then
      raise exception 'FAIL: PUBLIC can execute %', r.sig;
    end if;
  end loop;

  -- 2 internal helpers: nobody but the owner executes them.
  foreach v_bad in array array['ats.fn_guard_79(text[],text)', 'ats.fn_lock_interview_79(bigint,uuid)', 'ats.fn_can_see_rates_79()',
                               'ats.fn_sla_interface_79(text)', 'ats.fn_sla_command_79(uuid,integer,text)'] loop
    if to_regprocedure(v_bad) is null then raise exception 'FAIL: % missing', v_bad; end if;
    if has_function_privilege('authenticated', v_bad, 'EXECUTE') or has_function_privilege('anon', v_bad, 'EXECUTE') then
      raise exception 'FAIL: % is executable by a client role', v_bad;
    end if;
    if (select proowner::regrole::text from pg_proc where oid = to_regprocedure(v_bad)) <> 'postgres' then
      raise exception 'FAIL: % owner', v_bad;
    end if;
  end loop;

  -- 2b the rate helper records a real dependency on 78's fn_can_see_rates (so 78's rollback cannot run first).
  if not exists (select 1 from pg_depend d where d.classid = 'pg_proc'::regclass and d.objid = 'ats.fn_can_see_rates_79()'::regprocedure
                   and d.refclassid = 'pg_proc'::regclass and d.refobjid = 'ats.fn_can_see_rates()'::regprocedure) then
    raise exception 'FAIL: fn_can_see_rates_79 has no pg_depend row on fn_can_see_rates';
  end if;
  -- 2c no 79 function calls 78's fn_can_see_rates directly (only through fn_can_see_rates_79, which carries the
  -- pg_depend row). pg_get_functiondef, not prosrc (empty for a `begin atomic` body); whitespace- and case-insensitive,
  -- so `FN_CAN_SEE_RATES ( )` is caught too. Every 79 function is checked; only the helper itself is exempt.
  select string_agg(x.sig, ', ') into v_bad
    from unnest(array[
      'ats.fn_create_assessment(uuid,text,text,text,integer)', 'ats.fn_set_assessment_status(uuid,integer,text)',
      'ats.fn_record_response(uuid,uuid,uuid,text,numeric,jsonb)', 'ats.fn_record_screening_evidence(uuid,text,text,text)',
      'ats.fn_request_rating_improvement(uuid,numeric)', 'ats.fn_advance_rating_request(uuid,integer,text,text)',
      'ats.fn_sla_state(timestamptz,timestamptz,timestamptz,timestamptz,timestamptz)',
      'ats.fn_start_sla_clock(text,uuid,timestamptz,timestamptz)', 'ats.fn_pause_sla_clock(uuid,integer)',
      'ats.fn_resume_sla_clock(uuid,integer)', 'ats.fn_complete_sla_clock(uuid,integer)', 'ats.fn_read_sla_clocks(text,uuid[])',
      'ats.fn_record_vendor_metric(uuid,text,date,date,numeric,text)', 'ats.fn_guard_79(text[],text)',
      'ats.fn_lock_interview_79(bigint,uuid)', 'ats.fn_sla_interface_79(text)', 'ats.fn_sla_command_79(uuid,integer,text)']) x(sig)
   where pg_get_functiondef(to_regprocedure(x.sig)) ~* 'fn_can_see_rates\s*\(';
  if v_bad is not null then raise exception 'FAIL: calls fn_can_see_rates directly: %', v_bad; end if;

  -- 2d parent-first lock order in every J1-J4 command: fn_lock_interview_79( must appear, and before the first
  -- `for update` and the first insert into / update of a child table (interview_assessment, interview_response,
  -- interview_screening_evidence, rating_improvement_request). A child-first or parent-lock-free body fails here.
  for r in select x.sig, lower(regexp_replace(pg_get_functiondef(to_regprocedure(x.sig)), '\s+', ' ', 'g')) d
             from unnest(array['ats.fn_create_assessment(uuid,text,text,text,integer)', 'ats.fn_set_assessment_status(uuid,integer,text)',
                               'ats.fn_record_response(uuid,uuid,uuid,text,numeric,jsonb)', 'ats.fn_record_screening_evidence(uuid,text,text,text)',
                               'ats.fn_request_rating_improvement(uuid,numeric)', 'ats.fn_advance_rating_request(uuid,integer,text,text)']) x(sig)
  loop
    if r.d !~ 'ats\.fn_lock_interview_79 ?\(' then raise exception 'FAIL: % does not lock the interview', r.sig; end if;
    if r.d ~ ('^.*?(\mfor update\M|\minsert into ats\.(interview_assessment|interview_response|interview_screening_evidence|rating_improvement_request)\M'
              || '|\mupdate ats\.(interview_assessment|interview_response|interview_screening_evidence|rating_improvement_request)\M)'
              || '.*ats\.fn_lock_interview_79 ?\(') then
      raise exception 'FAIL: % touches a child row before locking the interview', r.sig;
    end if;
  end loop;

  -- 3 audit CHECKs are the 79 superset.
  if (select pg_get_constraintdef(oid) from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_entity_type_check')
     not like '%''VENDOR_QUOTA''::text, ''INTERVIEW_ASSESSMENT''::text%''VENDOR_METRIC_POINT''::text])))' then
    raise exception 'FAIL: audit_event_entity_type_check is not the 79 superset';
  end if;
  if (select pg_get_constraintdef(oid) from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check')
     not like '%''QUOTA_CONSUMED''::text, ''ASSESSMENT_CREATED''::text%''VENDOR_METRIC_RECORDED''::text])))' then
    raise exception 'FAIL: audit_event_action_check is not the 79 superset';
  end if;

  -- 4 no direct writes on the six tables: authenticated holds SELECT only (core state); nothing widened.
  select string_agg(t || ':' || p, ', ') into v_bad
    from unnest(array['interview_assessment','interview_response','interview_screening_evidence',
                      'rating_improvement_request','sla_clock','vendor_metric_point','audit_event']) t,
         unnest(array['INSERT','UPDATE','DELETE','TRUNCATE']) p
   where has_table_privilege('authenticated', 'ats.' || t, p) or has_table_privilege('anon', 'ats.' || t, p);
  if v_bad is not null then raise exception 'FAIL: client write privilege on %', v_bad; end if;
  if (select count(*) from pg_catalog.pg_policy p
       where p.polrelid in ('ats.interview_assessment'::regclass, 'ats.interview_response'::regclass,
                            'ats.interview_screening_evidence'::regclass, 'ats.rating_improvement_request'::regclass,
                            'ats.sla_clock'::regclass, 'ats.vendor_metric_point'::regclass, 'ats.audit_event'::regclass)) <> 21 then
    raise exception 'FAIL: policy count on the 79 tables is not the pre-79 21';
  end if;
  if (select pg_get_expr(p.polqual, p.polrelid) from pg_catalog.pg_policy p
       where p.polrelid = 'ats.interview_screening_evidence'::regclass and p.polname = 'interview_screening_evidence_read')
     is distinct from '( SELECT ats.fn_can(''{ATS_INTERVIEW}''::text[], ''READ''::text) AS fn_can)' then
    raise exception 'FAIL: interview_screening_evidence_read is not ATS_INTERVIEW READ';
  end if;
end $$;
select 'ats_write_paths verify OK';
