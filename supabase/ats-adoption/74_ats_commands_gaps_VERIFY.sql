-- READ-ONLY assertions for 74_ats_commands_gaps_PROPOSED.sql. Raises on the first failure.
do $$
declare
  s text;
  v_oid oid;
  p record;
  n int;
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
    'ats.fn_decide_offer(uuid,integer,text)',
    'ats.fn_complete_interview(uuid,integer,text)',
    'ats.fn_create_offer(uuid,integer,text,numeric,numeric,text,text,date,date)',
    'ats.fn_submit_offer_for_approval(uuid,integer)'] loop
    v_oid := pg_catalog.to_regprocedure(s);
    if v_oid is null then raise exception 'missing function %', s; end if;
    select * into p from pg_catalog.pg_proc where oid = v_oid;
    if pg_catalog.pg_get_function_result(v_oid) <> 'jsonb' then raise exception '% does not return jsonb', s; end if;
    if not p.prosecdef then raise exception '% is not security definer', s; end if;
    if pg_catalog.pg_get_userbyid(p.proowner) <> 'postgres' then raise exception '% not owned by postgres', s; end if;
    if not coalesce('search_path=ats, pg_temp' = any(p.proconfig), false) then
      raise exception '% search_path is not exactly ats, pg_temp: %', s, p.proconfig;
    end if;
    if exists (select 1 from unnest(p.proconfig) c where c like 'search_path=%' and c ~ '\mpublic\M') then
      raise exception '% has public on its search_path', s;
    end if;
    if p.proacl is null or exists (select 1 from pg_catalog.aclexplode(p.proacl) a where a.grantee = 0 and a.privilege_type = 'EXECUTE') then
      raise exception '% is executable by PUBLIC', s;
    end if;
    if pg_catalog.has_function_privilege('anon', v_oid, 'EXECUTE') then raise exception '% is executable by anon', s; end if;
    if s = 'ats.fn_reserve_vendor_quota(uuid,uuid,integer)' then
      if pg_catalog.has_function_privilege('authenticated', v_oid, 'EXECUTE') then raise exception '% must NOT be executable by authenticated', s; end if;
    elsif not pg_catalog.has_function_privilege('authenticated', v_oid, 'EXECUTE') then
      raise exception '% not executable by authenticated', s;
    end if;
  end loop;

  -- audit_event: RLS enabled + forced, exactly the three policies
  select * into p from pg_catalog.pg_class where oid = 'ats.audit_event'::regclass;
  if not p.relrowsecurity or not p.relforcerowsecurity then raise exception 'audit_event RLS not enabled+forced'; end if;
  select count(*) into n from pg_catalog.pg_policies where schemaname = 'ats' and tablename = 'audit_event';
  if n <> 3 then raise exception 'audit_event has % policies, want 3', n; end if;
  if not exists (select 1 from pg_policies where schemaname='ats' and tablename='audit_event' and policyname='active_organization_only' and permissive='RESTRICTIVE' and cmd='ALL')
     or not exists (select 1 from pg_policies where schemaname='ats' and tablename='audit_event' and policyname='must_change_password_guard' and permissive='RESTRICTIVE' and cmd='ALL')
     or not exists (select 1 from pg_policies where schemaname='ats' and tablename='audit_event' and policyname='audit_event_read' and permissive='PERMISSIVE' and cmd='SELECT') then
    raise exception 'audit_event policy shapes wrong';
  end if;
  -- authenticated: SELECT only; anon/PUBLIC nothing
  select count(*) into n from information_schema.role_table_grants
   where table_schema = 'ats' and table_name = 'audit_event' and grantee = 'authenticated' and privilege_type <> 'SELECT';
  if n <> 0 or not has_table_privilege('authenticated', 'ats.audit_event', 'SELECT') then raise exception 'authenticated grants on audit_event wrong'; end if;
  if exists (select 1 from information_schema.role_table_grants where table_schema='ats' and table_name='audit_event' and grantee in ('anon','PUBLIC')) then
    raise exception 'anon/PUBLIC has a grant on audit_event';
  end if;

  if to_regclass('ats.vendor_contact_vendor_id_idx') is null then raise exception 'vendor_contact_vendor_id_idx missing'; end if;
  if to_regclass('ats.offer_one_accepted_per_application_uidx') is null then raise exception 'offer_one_accepted_per_application_uidx missing'; end if;
  if to_regclass('ats.audit_event_entity_idx') is null then raise exception 'audit_event_entity_idx missing'; end if;
  if not exists (select 1 from pg_trigger where tgname = 'interview_scorecard_immutable_after_submit' and tgrelid = 'ats.interview_scorecard'::regclass) then
    raise exception 'scorecard immutability trigger missing';
  end if;

  if pg_get_functiondef('ats.fn_submit_scorecard(uuid,text,text,numeric,numeric,numeric,numeric)'::regprocedure) ~* 'candidate_application' then
    raise exception 'fn_submit_scorecard references candidate_application';
  end if;
end $$;

select 'ats_commands_gaps verify OK' as result;
