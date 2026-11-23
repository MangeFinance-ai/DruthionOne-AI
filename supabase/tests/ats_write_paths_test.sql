-- TEST ONLY — runs after ats_rate_visibility_test.sql and 79_ats_write_paths_PROPOSED.sql (reuses the ats_test helpers
-- from ats_commands_test.sql). Same convention: one DO block per test, then `select 'PASS: <name>'`.
-- Fixture rows added here (additive, as postgres):
--   w_vendor_only  aaaaaaaa-0000-0000-0000-0000000000d1  org 1, ATS_VENDOR CREATE only (no rate visibility)
--   w_opening_only aaaaaaaa-0000-0000-0000-0000000000d2  org 1, ATS_OPENING READ/CREATE/UPDATE only
--   interviews     ...0161 SCHEDULED (app 032), ...0162 CANCELLED (app 032), ...0163 COMPLETED (app 033, scorecards)
--   question       ...0170 org 1;  0000000b-...-0170 org 2
insert into admin.test_membership values ('aaaaaaaa-0000-0000-0000-0000000000d1', 1, false), ('aaaaaaaa-0000-0000-0000-0000000000d2', 1, false);
insert into admin.test_interface_grant values
  ('aaaaaaaa-0000-0000-0000-0000000000d1', 1, 'ATS_VENDOR', 'CREATE'),
  ('aaaaaaaa-0000-0000-0000-0000000000d2', 1, 'ATS_OPENING', 'READ'),
  ('aaaaaaaa-0000-0000-0000-0000000000d2', 1, 'ATS_OPENING', 'CREATE'),
  ('aaaaaaaa-0000-0000-0000-0000000000d2', 1, 'ATS_OPENING', 'UPDATE');
insert into ats.interview (id, organization_id, application_id, round_label, mode, starts_at, ends_at, status) values
  ('0000000a-0000-0000-0000-000000000161', 1, '0000000a-0000-0000-0000-000000000032', 'W1', 'VIDEO', now() + interval '1 day', now() + interval '25 hours', 'SCHEDULED'),
  ('0000000a-0000-0000-0000-000000000162', 1, '0000000a-0000-0000-0000-000000000032', 'W2', 'VIDEO', now() + interval '1 day', now() + interval '25 hours', 'CANCELLED'),
  ('0000000a-0000-0000-0000-000000000163', 1, '0000000a-0000-0000-0000-000000000033', 'W3', 'VIDEO', now() - interval '2 days', now() - interval '47 hours', 'COMPLETED');
-- Hand-computed recorded_score for ...0163: card1 mean (4.0+3.0+5.0)/3 = 4.0; card2 mean (2.5+3.5+3.1)/3 = 3.0333..;
-- card3 not submitted (excluded); card4 submitted with no scores (excluded). (4.0 + 3.0333..)/2 = 3.5166.. -> 3.52.
insert into ats.interview_scorecard (organization_id, interview_id, interviewer_auth_user_id, identity_score, depth_score,
                                     communication_score, technical_score, recommendation, decision_evidence, submitted_at) values
  (1, '0000000a-0000-0000-0000-000000000163', 'aaaaaaaa-0000-0000-0000-0000000000c1', 4.0, 3.0, null, 5.0, 'ADVANCE', 'e1', now()),
  (1, '0000000a-0000-0000-0000-000000000163', 'aaaaaaaa-0000-0000-0000-0000000000c2', 2.5, 3.5, 3.1, null, 'HOLD', 'e2', now()),
  (1, '0000000a-0000-0000-0000-000000000163', 'aaaaaaaa-0000-0000-0000-0000000000c3', 0, 0, 0, 0, 'REJECT', 'e3', null),
  (1, '0000000a-0000-0000-0000-000000000163', 'aaaaaaaa-0000-0000-0000-0000000000c4', null, null, null, null, 'HOLD', 'e4', now());
insert into ats.interview_question (id, organization_id, role_family, question_type, prompt, probe_json, rubric_json, display_order, is_active) values
  ('0000000a-0000-0000-0000-000000000170', 1, 'DATA', 'TECHNICAL', 'Q?', '[]', '{}', 1, true),
  ('0000000b-0000-0000-0000-000000000170', 2, 'DATA', 'TECHNICAL', 'QB?', '[]', '{}', 1, true);

-- side-effect snapshot: application stage/status/revision, interview status/revision, scorecards.
create table ats_test.snap79 as
select (select md5(string_agg(format('%s|%s|%s|%s', id, current_stage, status, revision), ',' order by id)) from ats.candidate_application) apps,
       (select md5(string_agg(format('%s|%s|%s', id, status, revision), ',' order by id)) from ats.interview) ivs,
       (select md5(string_agg(to_jsonb(s)::text, ',' order by id)) from ats.interview_scorecard s) cards;

create function ats_test.c79(p_uid uuid, p_sql text) returns jsonb language plpgsql as $$
declare r jsonb;
begin
  perform ats_test.t_as(p_uid);
  r := ats_test.t_run(p_sql);
  perform ats_test.t_admin();
  return r;
end $$;
create function ats_test.e79(p_uid uuid, p_sql text) returns text language plpgsql as $$
declare r text;
begin
  perform ats_test.t_as(p_uid);
  r := ats_test.t_err(p_sql);
  perform ats_test.t_admin();
  return r;
end $$;
create function ats_test.x79(p_uid uuid, p_sql text, p_state text) returns void language plpgsql as $$
declare r text := ats_test.e79(p_uid, p_sql);
begin
  if split_part(r, '|', 1) <> p_state then raise exception 'expected % got % for: %', p_state, r, p_sql; end if;
end $$;
-- exactly one audit row for the call; detail holds no sensitive key and never the secret text.
create function ats_test.a79(p_r jsonb, p_secret text) returns ats.audit_event language plpgsql as $$
declare a ats.audit_event; n int;
begin
  select count(*) into n from ats.audit_event where correlation_id = (p_r->>'correlation_id')::uuid;
  if n <> 1 then raise exception 'expected 1 audit row, got % for %', n, p_r; end if;
  select * into a from ats.audit_event where correlation_id = (p_r->>'correlation_id')::uuid;
  if exists (select 1 from jsonb_object_keys(a.detail) k
              where k in ('notes','response_notes','decision_notes','rating','value','numeric_value','score','recorded_score',
                          'target_score','hypothetical_lift','evidence','evidence_json')) then
    raise exception 'sensitive key in audit detail %', a.detail;
  end if;
  if p_secret is not null and position(p_secret in a.detail::text) > 0 then raise exception 'secret in audit %', a.detail; end if;
  return a;
end $$;
grant execute on all functions in schema ats_test to authenticated;

-- @test w79_guards_unprivileged_mustchange_crosstenant
-- Every command: a_unprivileged -> 42501; a_must_change -> 42501 + hint; b_recruiter on org A ids -> P0002. No audit row.
do $$
declare
  c text[] := array[
    $q$select ats.fn_create_assessment('0000000a-0000-0000-0000-000000000161','LIVE_CODING','T','I',30)$q$,
    $q$select ats.fn_set_assessment_status('0000000a-0000-0000-0000-0000000001a0',1,'ASSIGNED')$q$,
    $q$select ats.fn_record_response('0000000a-0000-0000-0000-000000000161','0000000a-0000-0000-0000-000000000170',null,'n',3,'{}')$q$,
    $q$select ats.fn_record_screening_evidence('0000000a-0000-0000-0000-000000000161','IDENTITY','VERIFIED','n')$q$,
    $q$select ats.fn_request_rating_improvement('0000000a-0000-0000-0000-000000000163',4.5)$q$,
    $q$select ats.fn_advance_rating_request('0000000a-0000-0000-0000-0000000001b0',1,'REQUESTED',null)$q$,
    $q$select ats.fn_start_sla_clock('OPENING','0000000a-0000-0000-0000-000000000010',now(),now()+interval '1 day')$q$,
    $q$select ats.fn_pause_sla_clock('0000000a-0000-0000-0000-0000000001c0',1)$q$,
    $q$select ats.fn_resume_sla_clock('0000000a-0000-0000-0000-0000000001c0',1)$q$,
    $q$select ats.fn_complete_sla_clock('0000000a-0000-0000-0000-0000000001c0',1)$q$,
    $q$select ats.fn_read_sla_clocks('OPENING',array['0000000a-0000-0000-0000-000000000010'::uuid])$q$,
    $q$select ats.fn_record_vendor_metric('0000000a-0000-0000-0000-000000000001','CASHFLOW','2026-10-01','2026-10-31',1,'r1')$q$];
  s text; e text; n0 bigint;
begin
  -- targets for the id-based commands (inserted directly so cross-tenant has a real org A row to probe)
  insert into ats.interview_assessment (id, organization_id, interview_id, assessment_type, title, instructions, created_by)
  values ('0000000a-0000-0000-0000-0000000001a0', 1, '0000000a-0000-0000-0000-000000000161', 'TAKE_HOME', 't', 'i', 'aaaaaaaa-0000-0000-0000-000000000001');
  insert into ats.rating_improvement_request (id, organization_id, interview_id, recorded_score, target_score, requested_by)
  values ('0000000a-0000-0000-0000-0000000001b0', 1, '0000000a-0000-0000-0000-000000000163', 3.52, 4, 'aaaaaaaa-0000-0000-0000-000000000001');
  insert into ats.sla_clock (id, organization_id, entity_type, entity_id, starts_at, due_at)
  values ('0000000a-0000-0000-0000-0000000001c0', 1, 'SUBMISSION', '0000000a-0000-0000-0000-000000000070', now(), now() + interval '2 days');
  select count(*) into n0 from ats.audit_event;
  foreach s in array c loop
    perform ats_test.x79('aaaaaaaa-0000-0000-0000-000000000002', s, '42501');
    e := ats_test.e79('aaaaaaaa-0000-0000-0000-000000000003', s);
    if e <> '42501|must_change_password' then raise exception 'must-change got % for %', e, s; end if;
    if s like '%fn_read_sla_clocks%' then
      -- read: org B sees nothing of org A (absent, not an error)
      if ats_test.c79('bbbbbbbb-0000-0000-0000-000000000001', s) <> '[]'::jsonb then raise exception 'cross-tenant read leaked'; end if;
    else
      perform ats_test.x79('bbbbbbbb-0000-0000-0000-000000000001', s, 'P0002');
    end if;
  end loop;
  if (select count(*) from ats.audit_event) <> n0 then raise exception 'audit written on refusal'; end if;
  if (select (status, revision) from ats.interview_assessment where id = '0000000a-0000-0000-0000-0000000001a0') <> ('DRAFT'::text, 1)
     or (select (state, revision) from ats.rating_improvement_request where id = '0000000a-0000-0000-0000-0000000001b0') <> ('DRAFT'::text, 1)
     or (select (state, revision) from ats.sla_clock where id = '0000000a-0000-0000-0000-0000000001c0') <> ('HEALTHY'::text, 1)
     or exists (select 1 from ats.interview_screening_evidence where interview_id = '0000000a-0000-0000-0000-000000000161')
     or exists (select 1 from ats.interview_response where interview_id = '0000000a-0000-0000-0000-000000000161')
     or exists (select 1 from ats.vendor_metric_point where organization_id = 1 and source_revision = 'r1') then
    raise exception 'a refused call changed data';
  end if;
end $$;
select 'PASS: w79_guards_unprivileged_mustchange_crosstenant';

-- @test w79_assessment_create_validation_audit
do $$
declare r jsonb; r2 jsonb; ru uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
begin
  r := ats_test.c79(ru, $q$select ats.fn_create_assessment('0000000a-0000-0000-0000-000000000161','LIVE_CODING',' Title ','Secret instructions XYZ',30)$q$);
  if r->'entity'->>'status' <> 'DRAFT' or (r->>'revision')::int <> 1 or (r->>'replayed')::boolean
     or (r->'entity'->>'created_by')::uuid <> ru or r->'entity'->>'title' <> 'Title' then raise exception 'create %', r; end if;
  perform ats_test.a79(r, 'Secret instructions');
  -- not idempotent by design: the same call makes a second row
  r2 := ats_test.c79(ru, $q$select ats.fn_create_assessment('0000000a-0000-0000-0000-000000000161','LIVE_CODING',' Title ','Secret instructions XYZ',30)$q$);
  if r2->'entity'->>'id' = r->'entity'->>'id' then raise exception 'expected a new row'; end if;
  perform ats_test.x79(ru, $q$select ats.fn_create_assessment('0000000a-0000-0000-0000-000000000162','LIVE_CODING','T','I',30)$q$, '55000');
  perform ats_test.x79(ru, $q$select ats.fn_create_assessment('0000000a-0000-0000-0000-000000000161','ORAL','T','I',30)$q$, '23514');
  perform ats_test.x79(ru, $q$select ats.fn_create_assessment('0000000a-0000-0000-0000-000000000161','LIVE_CODING',' ','I',30)$q$, '23514');
  perform ats_test.x79(ru, $q$select ats.fn_create_assessment('0000000a-0000-0000-0000-000000000161','LIVE_CODING','T','I',4)$q$, '23514');
  perform ats_test.x79(ru, $q$select ats.fn_create_assessment('0000000a-0000-0000-0000-000000000161','LIVE_CODING','T','I',241)$q$, '23514');
  perform ats_test.x79(ru, $q$select ats.fn_create_assessment('0000000a-0000-0000-0000-0000000001ff','LIVE_CODING','T','I',30)$q$, 'P0002');
end $$;
select 'PASS: w79_assessment_create_validation_audit';

-- @test w79_assessment_every_transition_and_stale_revision
-- Every (from, to) pair over the 6 statuses: the 7 map pairs succeed (+1 revision, one audit row), the other 29 -> 55000.
do $$
declare
  st text[] := array['DRAFT','ASSIGNED','IN_PROGRESS','SUBMITTED','REVIEWED','CANCELLED'];
  ok text[] := array['DRAFT>ASSIGNED','ASSIGNED>IN_PROGRESS','IN_PROGRESS>SUBMITTED','SUBMITTED>REVIEWED',
                     'DRAFT>CANCELLED','ASSIGNED>CANCELLED','IN_PROGRESS>CANCELLED'];
  f text; t text; v_id uuid; r jsonb; a ats.audit_event; nok int := 0; nbad int := 0; ru uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
begin
  foreach f in array st loop foreach t in array st loop
    insert into ats.interview_assessment (organization_id, interview_id, assessment_type, title, instructions, status, created_by)
    values (1, '0000000a-0000-0000-0000-000000000161', 'QUESTION_SET', 't', 'i', f, ru) returning id into v_id;
    if (f || '>' || t) = any (ok) then
      r := ats_test.c79(ru, format('select ats.fn_set_assessment_status(%L,1,%L)', v_id, t));
      if r->'entity'->>'status' <> t or (r->>'revision')::int <> 2 then raise exception '% -> % gave %', f, t, r; end if;
      a := ats_test.a79(r, null);
      if a.detail->>'from_status' <> f or a.detail->>'to_status' <> t or a.action <> 'ASSESSMENT_STATUS_CHANGED' then raise exception 'audit %', a.detail; end if;
      nok := nok + 1;
    else
      perform ats_test.x79(ru, format('select ats.fn_set_assessment_status(%L,1,%L)', v_id, t), '55000');
      if (select (status, revision) from ats.interview_assessment where id = v_id) <> (f, 1) then raise exception 'changed on refusal'; end if;
      nbad := nbad + 1;
    end if;
  end loop; end loop;
  if (nok, nbad) <> (7, 29) then raise exception 'counts % %', nok, nbad; end if;
  -- stale revision and unknown status
  insert into ats.interview_assessment (organization_id, interview_id, assessment_type, title, instructions, created_by)
  values (1, '0000000a-0000-0000-0000-000000000161', 'QUESTION_SET', 't', 'i', ru) returning id into v_id;
  perform ats_test.x79(ru, format('select ats.fn_set_assessment_status(%L,2,%L)', v_id, 'ASSIGNED'), '40001');
  perform ats_test.x79(ru, format('select ats.fn_set_assessment_status(%L,1,%L)', v_id, 'DONE'), '23514');
  -- full chain on one row
  perform ats_test.c79(ru, format('select ats.fn_set_assessment_status(%L,1,%L)', v_id, 'ASSIGNED'));
  perform ats_test.c79(ru, format('select ats.fn_set_assessment_status(%L,2,%L)', v_id, 'IN_PROGRESS'));
  perform ats_test.c79(ru, format('select ats.fn_set_assessment_status(%L,3,%L)', v_id, 'SUBMITTED'));
  r := ats_test.c79(ru, format('select ats.fn_set_assessment_status(%L,4,%L)', v_id, 'REVIEWED'));
  if (r->>'revision')::int <> 5 or r->'entity'->>'status' <> 'REVIEWED' then raise exception 'chain %', r; end if;
end $$;
select 'PASS: w79_assessment_every_transition_and_stale_revision';

-- @test w79_response_append_only_validation_audit
do $$
declare r jsonb; r2 jsonb; v_as uuid; v_other uuid; ru uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
begin
  insert into ats.interview_assessment (organization_id, interview_id, assessment_type, title, instructions, created_by)
  values (1, '0000000a-0000-0000-0000-000000000161', 'DEBUGGING', 't', 'i', ru) returning id into v_as;
  insert into ats.interview_assessment (organization_id, interview_id, assessment_type, title, instructions, created_by)
  values (1, '0000000a-0000-0000-0000-000000000163', 'DEBUGGING', 't', 'i', ru) returning id into v_other;
  r := ats_test.c79(ru, format($q$select ats.fn_record_response(%L,%L,null,'Candidate said SECRETNOTE',4.5,'{"clip":"SECRETEVID"}')$q$,
                               '0000000a-0000-0000-0000-000000000161', '0000000a-0000-0000-0000-000000000170'));
  if (r->'entity'->>'rating')::numeric <> 4.5 or (r->'entity'->>'recorded_by')::uuid <> ru or r->'revision' <> 'null'::jsonb then
    raise exception 'response %', r; end if;
  perform ats_test.a79(r, 'SECRETNOTE');
  perform ats_test.a79(r, 'SECRETEVID');
  if position('4.5' in (select detail::text from ats.audit_event where correlation_id = (r->>'correlation_id')::uuid)) > 0 then
    raise exception 'rating in audit'; end if;
  -- append-only: same call again is a second row
  r2 := ats_test.c79(ru, format($q$select ats.fn_record_response(%L,%L,null,'Candidate said SECRETNOTE',4.5,'{"clip":"SECRETEVID"}')$q$,
                                '0000000a-0000-0000-0000-000000000161', '0000000a-0000-0000-0000-000000000170'));
  if r2->'entity'->>'id' = r->'entity'->>'id' then raise exception 'not append-only'; end if;
  -- assessment of this interview: ok (rating 5 and 0 boundaries, null evidence -> {})
  r := ats_test.c79(ru, format('select ats.fn_record_response(%L,null,%L,null,5,null)', '0000000a-0000-0000-0000-000000000161', v_as));
  if r->'entity'->'evidence_json' <> '{}'::jsonb then raise exception 'evidence default %', r; end if;
  perform ats_test.c79(ru, format('select ats.fn_record_response(%L,null,%L,null,0,null)', '0000000a-0000-0000-0000-000000000161', v_as));
  -- assessment of another interview -> P0002; org B question -> P0002; neither -> 23514; rating out of range -> 23514
  perform ats_test.x79(ru, format('select ats.fn_record_response(%L,null,%L,null,3,null)', '0000000a-0000-0000-0000-000000000161', v_other), 'P0002');
  perform ats_test.x79(ru, format('select ats.fn_record_response(%L,%L,null,null,3,null)', '0000000a-0000-0000-0000-000000000161', '0000000b-0000-0000-0000-000000000170'), 'P0002');
  perform ats_test.x79(ru, format('select ats.fn_record_response(%L,null,null,null,3,null)', '0000000a-0000-0000-0000-000000000161'), '23514');
  perform ats_test.x79(ru, format('select ats.fn_record_response(%L,%L,null,null,5.1,null)', '0000000a-0000-0000-0000-000000000161', '0000000a-0000-0000-0000-000000000170'), '23514');
  perform ats_test.x79(ru, format('select ats.fn_record_response(%L,%L,null,null,-0.1,null)', '0000000a-0000-0000-0000-000000000161', '0000000a-0000-0000-0000-000000000170'), '23514');
  perform ats_test.x79(ru, format($q$select ats.fn_record_response(%L,%L,null,null,1,'[1]')$q$, '0000000a-0000-0000-0000-000000000161', '0000000a-0000-0000-0000-000000000170'), '23514');
  -- cancelled interview -> 55000
  perform ats_test.x79(ru, format('select ats.fn_record_response(%L,%L,null,null,3,null)', '0000000a-0000-0000-0000-000000000162', '0000000a-0000-0000-0000-000000000170'), '55000');
end $$;
select 'PASS: w79_response_append_only_validation_audit';

-- @test w79_screening_evidence_upsert_replay_immutable
do $$
declare r jsonb; a ats.audit_event; n0 bigint; ru uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
begin
  r := ats_test.c79(ru, $q$select ats.fn_record_screening_evidence('0000000a-0000-0000-0000-000000000161','IDENTITY','VERIFIED','PROXYSECRET seen')$q$);
  if r->'entity'->>'status' <> 'VERIFIED' or (r->'entity'->>'recorded_by')::uuid <> ru or (r->>'replayed')::boolean then raise exception 'first %', r; end if;
  a := ats_test.a79(r, 'PROXYSECRET');
  if a.detail->>'from_status' is not null or a.detail->>'to_status' <> 'VERIFIED' or a.detail->>'evidence_type' <> 'IDENTITY' then raise exception 'audit %', a.detail; end if;
  -- identical -> replay, no audit
  select count(*) into n0 from ats.audit_event;
  r := ats_test.c79(ru, $q$select ats.fn_record_screening_evidence('0000000a-0000-0000-0000-000000000161','IDENTITY','VERIFIED','PROXYSECRET seen')$q$);
  if not (r->>'replayed')::boolean or (select count(*) from ats.audit_event) <> n0 then raise exception 'replay %', r; end if;
  -- different while open -> update + audit from/to
  r := ats_test.c79('aaaaaaaa-0000-0000-0000-000000000004', $q$select ats.fn_record_screening_evidence('0000000a-0000-0000-0000-000000000161','IDENTITY','CONCERN','PROXYSECRET2')$q$);
  a := ats_test.a79(r, 'PROXYSECRET2');
  if a.detail->>'from_status' <> 'VERIFIED' or a.detail->>'to_status' <> 'CONCERN'
     or (r->'entity'->>'recorded_by')::uuid <> 'aaaaaaaa-0000-0000-0000-000000000004' then raise exception 'update %', r; end if;
  if (select count(*) from ats.interview_screening_evidence where interview_id = '0000000a-0000-0000-0000-000000000161') <> 1 then raise exception 'one row per type'; end if;
  -- closed (COMPLETED) interview: identical replays, different -> 55000, new type -> 55000
  insert into ats.interview_screening_evidence (organization_id, interview_id, evidence_type, status, notes, recorded_by)
  values (1, '0000000a-0000-0000-0000-000000000163', 'ENVIRONMENT', 'CLEARED', 'n', ru);
  r := ats_test.c79(ru, $q$select ats.fn_record_screening_evidence('0000000a-0000-0000-0000-000000000163','ENVIRONMENT','CLEARED','n')$q$);
  if not (r->>'replayed')::boolean then raise exception 'closed replay'; end if;
  perform ats_test.x79(ru, $q$select ats.fn_record_screening_evidence('0000000a-0000-0000-0000-000000000163','ENVIRONMENT','MISMATCH','n')$q$, '55000');
  perform ats_test.x79(ru, $q$select ats.fn_record_screening_evidence('0000000a-0000-0000-0000-000000000163','ENVIRONMENT','CLEARED','other')$q$, '55000');
  perform ats_test.x79(ru, $q$select ats.fn_record_screening_evidence('0000000a-0000-0000-0000-000000000163','IDENTITY','VERIFIED',null)$q$, '55000');
  perform ats_test.x79(ru, $q$select ats.fn_record_screening_evidence('0000000a-0000-0000-0000-000000000162','IDENTITY','VERIFIED',null)$q$, '55000');
  perform ats_test.x79(ru, $q$select ats.fn_record_screening_evidence('0000000a-0000-0000-0000-000000000161','FACE','VERIFIED',null)$q$, '23514');
  perform ats_test.x79(ru, $q$select ats.fn_record_screening_evidence('0000000a-0000-0000-0000-000000000161','IDENTITY','OK',null)$q$, '23514');
  -- reads: an ATS_INTERVIEW reader sees it, a user without ATS_INTERVIEW READ (vendor-only) sees nothing
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-0000000000d1');
  if exists (select 1 from ats.interview_screening_evidence) then raise exception 'non-reader sees evidence'; end if;
  perform ats_test.t_as(ru);
  if not exists (select 1 from ats.interview_screening_evidence) then raise exception 'reader sees nothing'; end if;
  perform ats_test.t_admin();
end $$;
select 'PASS: w79_screening_evidence_upsert_replay_immutable';

-- @test w79_rating_request_derivation_and_validation
do $$
declare r jsonb; a ats.audit_event; ru uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  cards_before text := (select md5(string_agg(to_jsonb(s)::text, ',' order by id)) from ats.interview_scorecard s);
begin
  r := ats_test.c79(ru, $q$select ats.fn_request_rating_improvement('0000000a-0000-0000-0000-000000000163',4.25)$q$);
  if (r->'entity'->>'recorded_score')::numeric <> 3.52 or (r->'entity'->>'hypothetical_lift')::numeric <> 0.73
     or r->'entity'->>'state' <> 'DRAFT' or r->'entity'->>'requested_at' is not null or (r->'entity'->>'requested_by')::uuid <> ru then
    raise exception 'derivation %', r; end if;
  a := ats_test.a79(r, '3.52');
  perform ats_test.a79(r, '4.25');
  perform ats_test.x79(ru, $q$select ats.fn_request_rating_improvement('0000000a-0000-0000-0000-000000000163',3.52)$q$, '23514');
  perform ats_test.x79(ru, $q$select ats.fn_request_rating_improvement('0000000a-0000-0000-0000-000000000163',3.515)$q$, '23514');
  perform ats_test.x79(ru, $q$select ats.fn_request_rating_improvement('0000000a-0000-0000-0000-000000000163',5.01)$q$, '23514');
  perform ats_test.x79(ru, $q$select ats.fn_request_rating_improvement('0000000a-0000-0000-0000-000000000163',null)$q$, '23514');
  perform ats_test.x79(ru, $q$select ats.fn_request_rating_improvement('0000000a-0000-0000-0000-000000000161',4)$q$, '55000');
  perform ats_test.x79(ru, $q$select ats.fn_request_rating_improvement('0000000a-0000-0000-0000-000000000162',4)$q$, '55000');
  if (select md5(string_agg(to_jsonb(s)::text, ',' order by id)) from ats.interview_scorecard s) <> cards_before then raise exception 'scorecards changed'; end if;
end $$;
select 'PASS: w79_rating_request_derivation_and_validation';

-- @test w79_rating_request_every_transition
do $$
declare
  st text[] := array['DRAFT','REQUESTED','DEFENSE_SCHEDULED','DECIDED','CANCELLED'];
  ok text[] := array['DRAFT>REQUESTED','REQUESTED>DEFENSE_SCHEDULED','DEFENSE_SCHEDULED>DECIDED',
                     'DRAFT>CANCELLED','REQUESTED>CANCELLED','DEFENSE_SCHEDULED>CANCELLED'];
  f text; t text; v_id uuid; r jsonb; a ats.audit_event; nok int := 0; nbad int := 0; ru uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
begin
  foreach f in array st loop foreach t in array st loop
    insert into ats.rating_improvement_request (organization_id, interview_id, recorded_score, target_score, state, requested_by)
    values (1, '0000000a-0000-0000-0000-000000000163', 3.52, 4.5, f, ru) returning id into v_id;
    if (f || '>' || t) = any (ok) then
      r := ats_test.c79(ru, format('select ats.fn_advance_rating_request(%L,1,%L,%L)', v_id, t, 'DECISIONSECRET'));
      if r->'entity'->>'state' <> t or (r->>'revision')::int <> 2 then raise exception '% -> % gave %', f, t, r; end if;
      a := ats_test.a79(r, 'DECISIONSECRET');
      if a.detail->>'from_state' <> f or a.detail->>'to_state' <> t then raise exception 'audit %', a.detail; end if;
      if (t = 'REQUESTED') <> (r->'entity'->>'requested_at' is not null) then raise exception 'requested_at %', r; end if;
      if (t = 'DECIDED') <> (r->'entity'->>'decision_notes' is not null) then raise exception 'decision_notes %', r; end if;
      nok := nok + 1;
    else
      perform ats_test.x79(ru, format('select ats.fn_advance_rating_request(%L,1,%L,%L)', v_id, t, 'n'), '55000');
      if (select (state, revision) from ats.rating_improvement_request where id = v_id) <> (f, 1) then raise exception 'changed on refusal'; end if;
      nbad := nbad + 1;
    end if;
  end loop; end loop;
  if (nok, nbad) <> (6, 19) then raise exception 'counts % %', nok, nbad; end if;
  insert into ats.rating_improvement_request (organization_id, interview_id, recorded_score, target_score, state, requested_by)
  values (1, '0000000a-0000-0000-0000-000000000163', 3.52, 4.5, 'DEFENSE_SCHEDULED', ru) returning id into v_id;
  perform ats_test.x79(ru, format('select ats.fn_advance_rating_request(%L,1,%L,%L)', v_id, 'DECIDED', '  '), '23514');
  perform ats_test.x79(ru, format('select ats.fn_advance_rating_request(%L,1,%L,null)', v_id, 'DECIDED'), '23514');
  perform ats_test.x79(ru, format('select ats.fn_advance_rating_request(%L,2,%L,%L)', v_id, 'DECIDED', 'x'), '40001');
  perform ats_test.x79(ru, format('select ats.fn_advance_rating_request(%L,1,%L,%L)', v_id, 'DONE', 'x'), '23514');
end $$;
select 'PASS: w79_rating_request_every_transition';

-- @test w79_sla_state_thresholds
-- window 0h..100h: <75% HEALTHY, [75%,90%) WARNING, [90%, due] CRITICAL, after due BREACHED; PAUSED; COMPLETED wins.
do $$
declare s timestamptz := '2026-01-01 00:00+00'; d timestamptz := '2026-01-05 04:00+00'; -- +100h
begin
  if ats.fn_sla_state(s, d, null, null, s - interval '1 hour') <> 'HEALTHY' then raise exception 'before start'; end if;
  if ats.fn_sla_state(s, d, null, null, s + interval '74 hours 59 minutes 59 seconds') <> 'HEALTHY' then raise exception '74.99'; end if;
  if ats.fn_sla_state(s, d, null, null, s + interval '75 hours') <> 'WARNING' then raise exception '75'; end if;
  if ats.fn_sla_state(s, d, null, null, s + interval '89 hours 59 minutes 59 seconds') <> 'WARNING' then raise exception '89.99'; end if;
  if ats.fn_sla_state(s, d, null, null, s + interval '90 hours') <> 'CRITICAL' then raise exception '90'; end if;
  if ats.fn_sla_state(s, d, null, null, d) <> 'CRITICAL' then raise exception 'at due'; end if;
  if ats.fn_sla_state(s, d, null, null, d + interval '1 second') <> 'BREACHED' then raise exception 'after due'; end if;
  if ats.fn_sla_state(s, d, d, null, d + interval '1 day') <> 'PAUSED' then raise exception 'paused'; end if;
  if ats.fn_sla_state(s, d, d, d, d + interval '1 day') <> 'COMPLETED' then raise exception 'completed'; end if;
end $$;
select 'PASS: w79_sla_state_thresholds';

-- @test w79_sla_start_replay_validation_privilege
do $$
declare r jsonb; n0 bigint; ru uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
begin
  r := ats_test.c79(ru, $q$select ats.fn_start_sla_clock('OPENING','0000000a-0000-0000-0000-000000000010','2026-11-01 00:00+00','2099-01-01 00:00+00')$q$);
  if r->'entity'->>'state' <> 'HEALTHY' or (r->>'revision')::int <> 1 or (r->>'replayed')::boolean then raise exception 'start %', r; end if;
  perform ats_test.a79(r, null);
  select count(*) into n0 from ats.audit_event;
  r := ats_test.c79(ru, $q$select ats.fn_start_sla_clock('OPENING','0000000a-0000-0000-0000-000000000010','2026-11-01 00:00+00','2099-01-01 00:00+00')$q$);
  if not (r->>'replayed')::boolean or (select count(*) from ats.audit_event) <> n0 then raise exception 'replay %', r; end if;
  perform ats_test.x79(ru, $q$select ats.fn_start_sla_clock('OPENING','0000000a-0000-0000-0000-000000000010','2026-11-01 00:00+00','2099-01-02 00:00+00')$q$, '55000');
  perform ats_test.x79(ru, $q$select ats.fn_start_sla_clock('OPENING','0000000a-0000-0000-0000-0000000000ff',now(),now()+interval '1 day')$q$, 'P0002');
  -- entity type mapping: an interview id is not an OPENING, a submission id is a SUBMISSION / VENDOR_RESPONSE
  perform ats_test.x79(ru, $q$select ats.fn_start_sla_clock('OPENING','0000000a-0000-0000-0000-000000000161',now(),now()+interval '1 day')$q$, 'P0002');
  perform ats_test.c79(ru, $q$select ats.fn_start_sla_clock('INTERVIEW_FEEDBACK','0000000a-0000-0000-0000-000000000161',now(),now()+interval '1 day')$q$);
  perform ats_test.c79(ru, $q$select ats.fn_start_sla_clock('VENDOR_RESPONSE','0000000a-0000-0000-0000-000000000070',now(),now()+interval '1 day')$q$);
  perform ats_test.x79(ru, $q$select ats.fn_start_sla_clock('OFFER','0000000a-0000-0000-0000-000000000050',now(),now()+interval '1 day')$q$, '23514');
  perform ats_test.x79(ru, $q$select ats.fn_start_sla_clock('INTERVIEW_FEEDBACK','0000000a-0000-0000-0000-000000000060',now(),now())$q$, '23514');
  -- opening-only user: may start an OPENING clock, not a SUBMISSION clock
  perform ats_test.x79('aaaaaaaa-0000-0000-0000-0000000000d2', $q$select ats.fn_start_sla_clock('SUBMISSION','0000000a-0000-0000-0000-000000000070',now(),now()+interval '1 day')$q$, '42501');
end $$;
select 'PASS: w79_sla_start_replay_validation_privilege';

-- @test w79_sla_pause_resume_complete
do $$
declare r jsonb; a ats.audit_event; v_id uuid; v_due timestamptz; ru uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
begin
  r := ats_test.c79(ru, $q$select ats.fn_start_sla_clock('INTERVIEW_FEEDBACK','0000000a-0000-0000-0000-000000000060',now()-interval '1 hour',now()+interval '10 days')$q$);
  v_id := (r->'entity'->>'id')::uuid;
  -- opening-only user holds UPDATE on ATS_OPENING, not on this clock's ATS_INTERVIEW
  perform ats_test.x79('aaaaaaaa-0000-0000-0000-0000000000d2', format('select ats.fn_pause_sla_clock(%L,1)', v_id), '42501');
  perform ats_test.x79(ru, format('select ats.fn_resume_sla_clock(%L,1)', v_id), '55000');   -- not paused
  perform ats_test.x79(ru, format('select ats.fn_pause_sla_clock(%L,2)', v_id), '40001');
  r := ats_test.c79(ru, format('select ats.fn_pause_sla_clock(%L,1)', v_id));
  a := ats_test.a79(r, null);
  if r->'entity'->>'state' <> 'PAUSED' or a.detail->>'from_state' <> 'HEALTHY' or a.detail->>'to_state' <> 'PAUSED' then raise exception 'pause %', r; end if;
  perform ats_test.x79(ru, format('select ats.fn_pause_sla_clock(%L,2)', v_id), '55000');    -- already paused
  -- pretend the pause began 3 hours ago (postgres, revision untouched): resume must push due_at by ~3h
  update ats.sla_clock set paused_at = paused_at - interval '3 hours' where id = v_id returning due_at into v_due;
  r := ats_test.c79(ru, format('select ats.fn_resume_sla_clock(%L,2)', v_id));
  perform ats_test.a79(r, null);
  if (r->'entity'->>'due_at')::timestamptz - v_due not between interval '3 hours' and interval '3 hours 1 minute'
     or r->'entity'->>'paused_at' is not null or r->'entity'->>'state' <> 'HEALTHY' then raise exception 'resume %', r; end if;
  r := ats_test.c79(ru, format('select ats.fn_complete_sla_clock(%L,3)', v_id));
  perform ats_test.a79(r, null);
  if r->'entity'->>'state' <> 'COMPLETED' or r->'entity'->>'completed_at' is null or (r->>'revision')::int <> 4 then raise exception 'complete %', r; end if;
  perform ats_test.x79(ru, format('select ats.fn_pause_sla_clock(%L,4)', v_id), '55000');
  perform ats_test.x79(ru, format('select ats.fn_resume_sla_clock(%L,4)', v_id), '55000');
  perform ats_test.x79(ru, format('select ats.fn_complete_sla_clock(%L,4)', v_id), '55000');
end $$;
select 'PASS: w79_sla_pause_resume_complete';

-- @test w79_sla_read_recomputes_filters_limits
do $$
declare r jsonb; ru uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; ids uuid[];
begin
  -- stored HEALTHY, but due long past: read says BREACHED
  insert into ats.sla_clock (organization_id, entity_type, entity_id, starts_at, due_at, state)
  values (1, 'OPENING', '0000000a-0000-0000-0000-0000000000e9', now() - interval '10 days', now() - interval '1 day', 'HEALTHY');
  r := ats_test.c79(ru, $q$select ats.fn_read_sla_clocks('OPENING', array['0000000a-0000-0000-0000-0000000000e9','0000000a-0000-0000-0000-000000000010','0000000a-0000-0000-0000-0000000000ff']::uuid[])$q$);
  if jsonb_array_length(r) <> 2 or r->1->>'entity_id' <> '0000000a-0000-0000-0000-0000000000e9'
     or r->1->>'state' <> 'BREACHED' or r->1->>'stored_state' <> 'HEALTHY' or r->0->>'state' <> 'HEALTHY' then raise exception 'read %', r; end if;
  if ats_test.c79('bbbbbbbb-0000-0000-0000-000000000001', $q$select ats.fn_read_sla_clocks('OPENING', array['0000000a-0000-0000-0000-0000000000e9']::uuid[])$q$) <> '[]' then
    raise exception 'org B sees org A clock'; end if;
  select array_agg(gen_random_uuid()) into ids from generate_series(1, 201);
  perform ats_test.x79(ru, format('select ats.fn_read_sla_clocks(%L, %L::uuid[])', 'OPENING', ids), '23514');
  perform ats_test.c79(ru, format('select ats.fn_read_sla_clocks(%L, %L::uuid[])', 'OPENING', ids[1:200]));
  perform ats_test.x79(ru, $q$select ats.fn_read_sla_clocks('OPENING', array[]::uuid[])$q$, '23514');
  perform ats_test.x79(ru, $q$select ats.fn_read_sla_clocks('OFFER', array['0000000a-0000-0000-0000-000000000010']::uuid[])$q$, '23514');
  perform ats_test.x79('aaaaaaaa-0000-0000-0000-0000000000d2', $q$select ats.fn_read_sla_clocks('SUBMISSION', array['0000000a-0000-0000-0000-000000000070']::uuid[])$q$, '42501');
  r := ats_test.c79('aaaaaaaa-0000-0000-0000-0000000000d2', $q$select ats.fn_read_sla_clocks('OPENING', array['0000000a-0000-0000-0000-0000000000e9']::uuid[])$q$);
  if jsonb_array_length(r) <> 1 then raise exception 'opening reader %', r; end if;
end $$;
select 'PASS: w79_sla_read_recomputes_filters_limits';

-- @test w79_vendor_metric_insert_replay_immutable_masking
do $$
declare r jsonb; a ats.audit_event; n0 bigint; q text; e text; ru uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; vo uuid := 'aaaaaaaa-0000-0000-0000-0000000000d1';
begin
  -- recruiter (ATS_SUBMISSION READ = rate visibility): value returned
  r := ats_test.c79(ru, $q$select ats.fn_record_vendor_metric('0000000a-0000-0000-0000-000000000001','GROSS_BILLING','2026-09-01','2026-09-30',12345.67,' src-1 ')$q$);
  if (r->'entity'->>'numeric_value')::numeric <> 12345.67 or r->'entity'->>'source_revision' <> 'src-1' then raise exception 'insert %', r; end if;
  a := ats_test.a79(r, '12345');
  if a.entity_id <> '0000000a-0000-0000-0000-000000000001' or a.detail->>'metric_code' <> 'GROSS_BILLING'
     or (a.detail->>'metric_point_id')::bigint <> (r->'entity'->>'id')::bigint then raise exception 'audit %', a.detail; end if;
  select count(*) into n0 from ats.audit_event;
  r := ats_test.c79(ru, $q$select ats.fn_record_vendor_metric('0000000a-0000-0000-0000-000000000001','GROSS_BILLING','2026-09-01','2026-09-30',12345.670,'src-1')$q$);
  if not (r->>'replayed')::boolean or (select count(*) from ats.audit_event) <> n0 then raise exception 'replay %', r; end if;
  perform ats_test.x79(ru, $q$select ats.fn_record_vendor_metric('0000000a-0000-0000-0000-000000000001','GROSS_BILLING','2026-09-01','2026-09-30',12345.68,'src-1')$q$, '55000');
  perform ats_test.x79(ru, $q$select ats.fn_record_vendor_metric('0000000a-0000-0000-0000-000000000001','GROSS_BILLING','2026-09-01','2026-09-30',12345.67,'src-2')$q$, '55000');
  -- vendor-only user (no rate visibility): GROSS_BILLING / BILLED_HOURS refused 42501 BEFORE any lookup -- the same
  -- answer for a fresh period, the right value of an existing one and a wrong value (no 55000, no replay oracle) -- and
  -- no audit row. CASHFLOW still records.
  select count(*) into n0 from ats.audit_event;
  foreach q in array array[
    $x$select ats.fn_record_vendor_metric('0000000a-0000-0000-0000-000000000001','GROSS_BILLING','2026-09-01','2026-09-30',12345.67,'src-1')$x$,
    $x$select ats.fn_record_vendor_metric('0000000a-0000-0000-0000-000000000001','GROSS_BILLING','2026-09-01','2026-09-30',1.00,'src-1')$x$,
    $x$select ats.fn_record_vendor_metric('0000000a-0000-0000-0000-000000000001','GROSS_BILLING','2026-07-01','2026-07-31',1.00,'src-1')$x$,
    $x$select ats.fn_record_vendor_metric('0000000a-0000-0000-0000-000000000001','BILLED_HOURS','2026-09-01','2026-09-30',160,'src-1')$x$,
    $x$select ats.fn_record_vendor_metric('0000000b-0000-0000-0000-000000000001','BILLED_HOURS','2026-09-01','2026-09-30',160,'src-1')$x$] loop
    e := ats_test.e79(vo, q);
    if e <> '42501|ATS_RATE_VISIBILITY_REQUIRED' then raise exception 'no-visibility writer got % for %', e, q; end if;
  end loop;
  if (select count(*) from ats.audit_event) <> n0 then raise exception 'audit written on rate refusal'; end if;
  if exists (select 1 from ats.vendor_metric_point where metric_code = 'GROSS_BILLING' and period_start = '2026-07-01')
     or exists (select 1 from ats.vendor_metric_point where metric_code = 'BILLED_HOURS' and source_revision = 'src-1') then
    raise exception 'refused write landed'; end if;
  r := ats_test.c79(vo, $q$select ats.fn_record_vendor_metric('0000000a-0000-0000-0000-000000000001','CASHFLOW','2026-09-01','2026-09-30',-50.5,'src-1')$q$);
  if (r->'entity'->>'numeric_value')::numeric <> -50.5 then raise exception 'cashflow %', r; end if;
  perform ats_test.a79(r, '50.5');
  -- rate-visible writer: BILLED_HOURS records, value returned, not in audit
  r := ats_test.c79(ru, $q$select ats.fn_record_vendor_metric('0000000a-0000-0000-0000-000000000001','BILLED_HOURS','2026-09-01','2026-09-30',160,'src-1')$q$);
  if (r->'entity'->>'numeric_value')::numeric <> 160 or (r->>'replayed')::boolean then raise exception 'billed hours %', r; end if;
  perform ats_test.a79(r, '160');
  -- validation and tenancy
  perform ats_test.x79(ru, $q$select ats.fn_record_vendor_metric('0000000b-0000-0000-0000-000000000001','CASHFLOW','2026-09-01','2026-09-30',1,'s')$q$, 'P0002');
  perform ats_test.x79(ru, $q$select ats.fn_record_vendor_metric('0000000a-0000-0000-0000-000000000001','CASHFLOW','2026-09-30','2026-09-01',1,'s')$q$, '23514');
  perform ats_test.x79(ru, $q$select ats.fn_record_vendor_metric('0000000a-0000-0000-0000-000000000001','REVENUE','2026-09-01','2026-09-30',1,'s')$q$, '23514');
  perform ats_test.x79(ru, $q$select ats.fn_record_vendor_metric('0000000a-0000-0000-0000-000000000001','CASHFLOW','2026-09-01','2026-09-30',null,'s')$q$, '23514');
  perform ats_test.x79(ru, $q$select ats.fn_record_vendor_metric('0000000a-0000-0000-0000-000000000001','CASHFLOW','2026-08-01','2026-08-31',1,' ')$q$, '23514');
end $$;
select 'PASS: w79_vendor_metric_insert_replay_immutable_masking';

-- @test w79_response_rating_never_rounded
-- rating is numeric(2,1): anything the column would round or overflow -> 23514, nothing stored; exact values store as given.
do $$
declare r jsonb; v numeric; n0 bigint; ru uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  iv uuid := '0000000a-0000-0000-0000-000000000161'; q uuid := '0000000a-0000-0000-0000-000000000170';
begin
  select count(*) into n0 from ats.interview_response;
  foreach v in array array[4.96, 4.25, -0.1, 5.1, 4.55, 0.01]::numeric[] loop
    perform ats_test.x79(ru, format('select ats.fn_record_response(%L,%L,null,null,%s,null)', iv, q, v), '23514');
  end loop;
  if (select count(*) from ats.interview_response) <> n0 then raise exception 'a refused rating was stored'; end if;
  r := ats_test.c79(ru, format('select ats.fn_record_response(%L,%L,null,null,4.5,null)', iv, q));
  if (select rating from ats.interview_response where id = (r->'entity'->>'id')::uuid) <> 4.5 then raise exception '4.5 %', r; end if;
  r := ats_test.c79(ru, format('select ats.fn_record_response(%L,%L,null,null,5.0,null)', iv, q));
  if (select rating from ats.interview_response where id = (r->'entity'->>'id')::uuid) <> 5.0 then raise exception '5.0 %', r; end if;
end $$;
select 'PASS: w79_response_rating_never_rounded';

-- @test w79_vendor_metric_range_and_scale
-- numeric_value is numeric(16,2): |value| >= 10^14 (would be 22003) and > 2 decimals (would round) -> 23514, nothing stored.
do $$
declare r jsonb; v text; ru uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
begin
  foreach v in array array['100000000000000', '-100000000000000', '1e20', '99999999999999.995', '1.005', '0.001'] loop
    perform ats_test.x79(ru, format($q$select ats.fn_record_vendor_metric('0000000a-0000-0000-0000-000000000001','CASHFLOW','2026-05-01','2026-05-31',%s,'rng')$q$, v), '23514');
  end loop;
  if exists (select 1 from ats.vendor_metric_point where source_revision = 'rng') then raise exception 'refused value stored'; end if;
  r := ats_test.c79(ru, $q$select ats.fn_record_vendor_metric('0000000a-0000-0000-0000-000000000001','CASHFLOW','2026-05-01','2026-05-31',-99999999999999.99,'rng')$q$);
  if (r->'entity'->>'numeric_value')::numeric <> -99999999999999.99 then raise exception 'max %', r; end if;
  r := ats_test.c79(ru, $q$select ats.fn_record_vendor_metric('0000000a-0000-0000-0000-000000000001','CASHFLOW','2026-06-01','2026-06-30',1.50,'rng')$q$);
  if (r->'entity'->>'numeric_value')::numeric <> 1.5 then raise exception '1.50 %', r; end if;
end $$;
select 'PASS: w79_vendor_metric_range_and_scale';

-- @test w79_null_expected_revision_is_stale
-- Convention shared with 73-75 (`is distinct from`): a NULL expected revision is a stale write -> 40001, nothing changes.
do $$
declare v_a uuid; v_rq uuid; v_c uuid; r jsonb; ru uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
begin
  insert into ats.interview_assessment (organization_id, interview_id, assessment_type, title, instructions, created_by)
  values (1, '0000000a-0000-0000-0000-000000000161', 'QUESTION_SET', 't', 'i', ru) returning id into v_a;
  insert into ats.rating_improvement_request (organization_id, interview_id, recorded_score, target_score, requested_by)
  values (1, '0000000a-0000-0000-0000-000000000163', 3.52, 4, ru) returning id into v_rq;
  v_c := '0000000a-0000-0000-0000-0000000001c0';   -- the SUBMISSION clock from the guards test (revision 1, untouched)
  perform ats_test.x79(ru, format('select ats.fn_set_assessment_status(%L,null,%L)', v_a, 'ASSIGNED'), '40001');
  perform ats_test.x79(ru, format('select ats.fn_advance_rating_request(%L,null,%L,null)', v_rq, 'REQUESTED'), '40001');
  perform ats_test.x79(ru, format('select ats.fn_pause_sla_clock(%L,null)', v_c), '40001');
  if (select (status, revision) from ats.interview_assessment where id = v_a) <> ('DRAFT'::text, 1)
     or (select (state, revision) from ats.rating_improvement_request where id = v_rq) <> ('DRAFT'::text, 1)
     or (select revision from ats.sla_clock where id = v_c) <> 1 then raise exception 'changed on null revision'; end if;
end $$;
select 'PASS: w79_null_expected_revision_is_stale';

-- @test w79_no_stage_or_status_side_effects_and_no_sensitive_audit
do $$
begin
  if (select (apps, ivs, cards) from ats_test.snap79) is distinct from
     ((select md5(string_agg(format('%s|%s|%s|%s', id, current_stage, status, revision), ',' order by id)) from ats.candidate_application),
      (select md5(string_agg(format('%s|%s|%s', id, status, revision), ',' order by id)) from ats.interview),
      (select md5(string_agg(to_jsonb(s)::text, ',' order by id)) from ats.interview_scorecard s)) then
    raise exception 'an application, interview or scorecard changed';
  end if;
  if exists (select 1 from ats.audit_event e, jsonb_object_keys(e.detail) k
              where e.action in ('ASSESSMENT_CREATED','ASSESSMENT_STATUS_CHANGED','RESPONSE_RECORDED','SCREENING_EVIDENCE_RECORDED',
                                 'RATING_REQUEST_CREATED','RATING_REQUEST_ADVANCED','SLA_CLOCK_STARTED','SLA_CLOCK_PAUSED',
                                 'SLA_CLOCK_RESUMED','SLA_CLOCK_COMPLETED','VENDOR_METRIC_RECORDED')
                and k not in ('assessment_id','interview_id','response_id','question_id','evidence_id','evidence_type','request_id',
                              'clock_id','entity_type','entity_id','metric_point_id','vendor_id','metric_code','period_start','period_end',
                              'from_status','to_status','from_state','to_state')) then
    raise exception 'audit detail key outside the allowed id/status set';
  end if;
  if exists (select 1 from ats.audit_event where detail::text ~ '(SECRET|Secret|instructions|12345)') then
    raise exception 'sensitive text in audit';
  end if;
  -- for the rollback test: 79 audit rows must survive the rollback untouched
  create table ats_test.rows79 as select count(*) n, md5(string_agg(to_jsonb(e)::text, ',' order by id)) h
    from ats.audit_event e where e.entity_type not in ('OFFER','INTERVIEW','INTERVIEW_SCORECARD','VENDOR_QUOTA');
end $$;
select 'PASS: w79_no_stage_or_status_side_effects_and_no_sensitive_audit';
