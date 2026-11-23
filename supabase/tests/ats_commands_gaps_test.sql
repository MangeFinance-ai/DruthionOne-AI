-- TEST ONLY — runs after ats_commands_test.sql (reuses its ats_test helpers and the state it leaves):
--   app 32 SUBMITTED; app 33 OFFER with offer 50 ACCEPTED; app 34 INTERVIEW with interview 60 COMPLETED + REJECT scorecard,
--   interview 'Round 2' SCHEDULED, offer 51 (v1, created_by a_approver since 75_ats_commands_fixes_PROPOSED.sql) APPROVED, submission 70 SENT; quota 2/2.
-- Same convention: one DO block per test followed by `select 'PASS: <name>'`.

-- @test gaps_unprivileged_42501
do $$
declare
  c text[] := array[
    $q$select ats.fn_complete_interview('0000000a-0000-0000-0000-000000000060',1,'COMPLETED')$q$,
    $q$select ats.fn_create_offer('0000000a-0000-0000-0000-000000000033',1,'W2',50,80,'HOUR','USD',null,null)$q$,
    $q$select ats.fn_submit_offer_for_approval('0000000a-0000-0000-0000-000000000051',1)$q$];
  s text;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000002');
  foreach s in array c loop perform ats_test.t_expect(s, '42501'); end loop;
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000003');
  foreach s in array c loop
    if ats_test.t_err(s) <> '42501|must_change_password' then raise exception 'must_change not enforced for %', s; end if;
  end loop;
end $$;
select 'PASS: gaps_unprivileged_42501';

-- @test gaps_cross_tenant_P0002
do $$
declare
  v_iv uuid; c text[]; s text; n0 bigint;
begin
  select count(*) into n0 from ats.audit_event;
  select id into v_iv from ats.interview where round_label = 'Round 2';
  c := array[
    format('select ats.fn_complete_interview(%L,1,%L)', v_iv, 'COMPLETED'),
    $q$select ats.fn_create_offer('0000000a-0000-0000-0000-000000000033',1,'W2',50,80,'HOUR','USD',null,null)$q$,
    $q$select ats.fn_submit_offer_for_approval('0000000a-0000-0000-0000-000000000051',1)$q$];
  perform ats_test.t_as('bbbbbbbb-0000-0000-0000-000000000001');
  foreach s in array c loop perform ats_test.t_expect(s, 'P0002'); end loop;
  perform ats_test.t_admin();
  if (select status from ats.interview where id = v_iv) <> 'SCHEDULED' then raise exception 'interview changed'; end if;
  if (select count(*) from ats.offer) <> 2 then raise exception 'offer created cross-tenant'; end if;
  if (select count(*) from ats.audit_event) <> n0 then raise exception 'audit written on refusal'; end if;
end $$;
select 'PASS: gaps_cross_tenant_P0002';

-- @test reserve_vendor_quota_not_executable_by_authenticated
do $$
declare r text;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  r := ats_test.t_err($q$select ats.fn_reserve_vendor_quota('0000000a-0000-0000-0000-000000000010','0000000a-0000-0000-0000-000000000001',3)$q$);
  raise notice 'reserve as authenticated -> %', r;
  if split_part(r, '|', 1) <> '42501' then raise exception 'expected 42501 got %', r; end if;
end $$;
select 'PASS: reserve_vendor_quota_not_executable_by_authenticated';

-- @test complete_interview_map
do $$
declare v_iv uuid; r jsonb; d text; a ats.audit_event%rowtype;
begin
  select id into v_iv from ats.interview where round_label = 'Round 2';
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  perform ats_test.t_expect(format('select ats.fn_complete_interview(%L,99,%L)', v_iv, 'COMPLETED'), '40001');
  perform ats_test.t_expect(format('select ats.fn_complete_interview(%L,1,%L)', v_iv, 'BOGUS'), '23514');
  foreach d in array array['REQUESTED','SCHEDULED','RESCHEDULED','CANCELLED'] loop
    perform ats_test.t_expect(format('select ats.fn_complete_interview(%L,1,%L)', v_iv, d), '55000');
  end loop;
  r := ats_test.t_run(format('select ats.fn_complete_interview(%L,1,%L)', v_iv, 'FEEDBACK_DUE'));
  if r->'entity'->>'status' <> 'FEEDBACK_DUE' or (r->>'revision')::int <> 2 then raise exception 'to FEEDBACK_DUE %', r; end if;
  foreach d in array array['NO_SHOW','FEEDBACK_DUE','SCHEDULED','CANCELLED'] loop
    perform ats_test.t_expect(format('select ats.fn_complete_interview(%L,2,%L)', v_iv, d), '55000');
  end loop;
  r := ats_test.t_run(format('select ats.fn_complete_interview(%L,2,%L)', v_iv, 'COMPLETED'));
  if r->'entity'->>'status' <> 'COMPLETED' then raise exception 'to COMPLETED %', r; end if;
  foreach d in array array['REQUESTED','SCHEDULED','COMPLETED','FEEDBACK_DUE','RESCHEDULED','CANCELLED','NO_SHOW'] loop
    perform ats_test.t_expect(format('select ats.fn_complete_interview(%L,3,%L)', v_iv, d), '55000');
  end loop;
  perform ats_test.t_admin();
  if (select count(*) from ats.audit_event where action = 'INTERVIEW_COMPLETED' and entity_id = v_iv) <> 2 then raise exception 'interview audit count'; end if;
  select * into a from ats.audit_event where action = 'INTERVIEW_COMPLETED' order by id desc limit 1;
  if (select array_agg(k order by k) from jsonb_object_keys(a.detail) k) <> array['application_id','from_status','interview_id','to_status']
     or a.detail->>'to_status' <> 'COMPLETED' or a.correlation_id::text <> r->>'correlation_id' then
    raise exception 'interview audit row %', to_jsonb(a);
  end if;
end $$;
select 'PASS: complete_interview_map';

-- @test scorecard_advance_cannot_move_stage_and_audits
do $$
declare v_iv uuid; before record; after record; r jsonb; a ats.audit_event%rowtype;
begin
  select id into v_iv from ats.interview where round_label = 'Round 2';
  select current_stage, status, revision, offer_accepted_at into before from ats.candidate_application where id = '0000000a-0000-0000-0000-000000000034';
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000004');
  r := ats_test.t_run(format('select ats.fn_submit_scorecard(%L,%L,%L,5,5,5,5)', v_iv, 'ADVANCE', 'strong secret evidence'));
  perform ats_test.t_admin();
  select current_stage, status, revision, offer_accepted_at into after from ats.candidate_application where id = '0000000a-0000-0000-0000-000000000034';
  if before is distinct from after then raise exception 'ADVANCE scorecard changed application % -> %', before, after; end if;
  select * into a from ats.audit_event where action = 'SCORECARD_SUBMITTED' and actor_auth_user_id = 'aaaaaaaa-0000-0000-0000-000000000004';
  if (select array_agg(k order by k) from jsonb_object_keys(a.detail) k) <> array['interview_id','scorecard_id']
     or a.entity_type <> 'INTERVIEW_SCORECARD' or a.actor_auth_user_id <> 'aaaaaaaa-0000-0000-0000-000000000004'
     or a.detail::text ~ '(secret|ADVANCE)' then
    raise exception 'scorecard audit row %', to_jsonb(a);
  end if;
  -- replay writes no second audit row
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000004');
  r := ats_test.t_run(format('select ats.fn_submit_scorecard(%L,%L,%L,5,5,5,5)', v_iv, 'ADVANCE', 'strong secret evidence'));
  perform ats_test.t_admin();
  if not (r->>'replayed')::boolean or (select count(*) from ats.audit_event where action = 'SCORECARD_SUBMITTED' and actor_auth_user_id = 'aaaaaaaa-0000-0000-0000-000000000004') <> 1 then raise exception 'scorecard replay audit'; end if;
end $$;
select 'PASS: scorecard_advance_cannot_move_stage_and_audits';

-- @test scorecard_update_after_submit_rejected_and_duplicate_insert
do $$
declare r text;
begin
  -- as postgres (superuser): the trigger still refuses
  r := ats_test.t_err($q$update ats.interview_scorecard set recommendation = 'ADVANCE' where interview_id = '0000000a-0000-0000-0000-000000000060'$q$);
  raise notice 'update after submit -> %', r;
  if r <> '55000|ATS_SCORECARD_SUBMITTED' then raise exception 'update after submit gave %', r; end if;
  r := ats_test.t_err($q$insert into ats.interview_scorecard (organization_id, interview_id, interviewer_auth_user_id, recommendation, decision_evidence, submitted_at)
                        values (1,'0000000a-0000-0000-0000-000000000060','aaaaaaaa-0000-0000-0000-000000000001','HOLD','dup',now())$q$);
  raise notice 'duplicate scorecard insert -> %', r;
  if split_part(r, '|', 1) <> '23505' then raise exception 'duplicate insert gave %', r; end if;
  if (select recommendation from ats.interview_scorecard where interview_id = '0000000a-0000-0000-0000-000000000060') <> 'REJECT' then raise exception 'scorecard changed'; end if;
end $$;
select 'PASS: scorecard_update_after_submit_rejected_and_duplicate_insert';

-- @test create_offer_preconditions
do $$
declare v_rev int;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  perform ats_test.t_expect($q$select ats.fn_create_offer('0000000a-0000-0000-0000-000000000032',3,'W2',50,80,'HOUR','USD',null,null)$q$, '55000');
  perform ats_test.t_admin();
  select revision into v_rev from ats.candidate_application where id = '0000000a-0000-0000-0000-000000000033';
  update ats.candidate_application set status = 'ON_HOLD' where id = '0000000a-0000-0000-0000-000000000033';
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  perform ats_test.t_expect(format('select ats.fn_create_offer(%L,%s,%L,50,80,%L,%L,null,null)', '0000000a-0000-0000-0000-000000000033', v_rev, 'W2', 'HOUR', 'USD'), '55000');
  perform ats_test.t_admin();
  update ats.candidate_application set status = 'ACTIVE' where id = '0000000a-0000-0000-0000-000000000033';
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  perform ats_test.t_expect(format('select ats.fn_create_offer(%L,99,%L,50,80,%L,%L,null,null)', '0000000a-0000-0000-0000-000000000033', 'W2', 'HOUR', 'USD'), '40001');
  perform ats_test.t_expect(format('select ats.fn_create_offer(%L,%s,%L,50,80,%L,%L,null,null)', '0000000a-0000-0000-0000-000000000033', v_rev, 'W2', 'WEEK', 'USD'), '23514');
  perform ats_test.t_expect(format('select ats.fn_create_offer(%L,%s,%L,50,80,%L,%L,null,null)', '0000000a-0000-0000-0000-000000000033', v_rev, 'W2', 'HOUR', 'usd'), '23514');
  perform ats_test.t_expect(format('select ats.fn_create_offer(%L,%s,%L,50,80,%L,%L,null,null)', '0000000a-0000-0000-0000-000000000033', v_rev, 'CONTRACT', 'HOUR', 'USD'), '23514');
  perform ats_test.t_admin();
  if (select count(*) from ats.offer) <> 2 then raise exception 'offer written on refusal'; end if;
end $$;
select 'PASS: create_offer_preconditions';

-- @test offer_create_submit_sod_approve_send_accept
do $$
declare v_rev int; r jsonb; v2 uuid; v3 uuid; a record; e text;
begin
  select revision into v_rev from ats.candidate_application where id = '0000000a-0000-0000-0000-000000000034';
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  r := ats_test.t_run(format('select ats.fn_transition_stage(%L,%s,%L,%L)', '0000000a-0000-0000-0000-000000000034', v_rev, 'OFFER', 'interview completed'));
  v_rev := (r->>'revision')::int;
  -- Changed for 75 ATS_OFFER_LIVE_EXISTS (one live offer per application): fixture offer 51 is APPROVED (live), so it
  -- is parked as WITHDRAWN while v2 is created and restored to APPROVED afterwards (the next tests use it as live).
  -- v3 can no longer be created through the command while v2 is DRAFT; that refusal is asserted, and v3 is inserted
  -- directly as postgres so the DRAFT -> WITHDRAWN check below still runs on a version-3 offer.
  perform ats_test.t_admin();
  update ats.offer set status = 'WITHDRAWN' where id = '0000000a-0000-0000-0000-000000000051';
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  r := ats_test.t_run(format('select ats.fn_create_offer(%L,%s,%L,50,80,%L,%L,%L,%L)', '0000000a-0000-0000-0000-000000000034', v_rev, 'C2C', 'HOUR', 'USD', '2027-01-01', '2027-12-31'));
  v2 := (r->'entity'->>'id')::uuid;
  if (r->'entity'->>'version_no')::int <> 2 or r->'entity'->>'status' <> 'DRAFT' or r->'entity'->>'created_by' <> 'aaaaaaaa-0000-0000-0000-000000000001' then raise exception 'create v2 %', r; end if;
  e := ats_test.t_err(format('select ats.fn_create_offer(%L,%s,%L,50,80,%L,%L,null,null)', '0000000a-0000-0000-0000-000000000034', v_rev, 'W2', 'DAY', 'EUR'));
  if e <> '55000|ATS_OFFER_LIVE_EXISTS' then raise exception 'create v3 while v2 DRAFT gave %', e; end if;
  perform ats_test.t_admin();
  update ats.offer set status = 'APPROVED' where id = '0000000a-0000-0000-0000-000000000051';
  insert into ats.offer (organization_id, application_id, version_no, engagement_type, rate_unit, currency_code, status, created_by)
  values (1, '0000000a-0000-0000-0000-000000000034', 3, 'W2', 'DAY', 'EUR', 'DRAFT', 'aaaaaaaa-0000-0000-0000-000000000001')
  returning id into v3;
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  -- submit for approval
  perform ats_test.t_expect(format('select ats.fn_submit_offer_for_approval(%L,99)', v2), '40001');
  r := ats_test.t_run(format('select ats.fn_submit_offer_for_approval(%L,1)', v2));
  if r->'entity'->>'status' <> 'PENDING_APPROVAL' then raise exception 'submit %', r; end if;
  perform ats_test.t_expect(format('select ats.fn_submit_offer_for_approval(%L,2)', v2), '55000');
  -- separation of duty: creator cannot approve
  e := ats_test.t_err(format('select ats.fn_decide_offer(%L,2,%L)', v2, 'APPROVED'));
  raise notice 'creator approves -> %', e;
  if e <> '42501|ATS_OFFER_SEPARATION_OF_DUTY' then raise exception 'SoD gave %', e; end if;
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000004');
  r := ats_test.t_run(format('select ats.fn_decide_offer(%L,2,%L)', v2, 'APPROVED'));
  if r->'entity'->>'status' <> 'APPROVED' or r->'entity'->>'approved_by' <> 'aaaaaaaa-0000-0000-0000-000000000004' or r->'entity'->>'approved_at' is null then raise exception 'approve %', r; end if;
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  r := ats_test.t_run(format('select ats.fn_decide_offer(%L,3,%L)', v2, 'SENT'));
  if r->'entity'->>'accepted_at' is not null then raise exception 'accepted_at set on SENT'; end if;
  r := ats_test.t_run(format('select ats.fn_decide_offer(%L,4,%L)', v2, 'ACCEPTED'));
  if r->'entity'->>'status' <> 'ACCEPTED' or r->'entity'->>'accepted_at' is null then raise exception 'accept %', r; end if;
  -- v3: DRAFT -> WITHDRAWN keeps accepted_at null
  r := ats_test.t_run(format('select ats.fn_decide_offer(%L,1,%L)', v3, 'WITHDRAWN'));
  if r->'entity'->>'accepted_at' is not null then raise exception 'withdrawn accepted_at'; end if;
  perform ats_test.t_admin();
  select o.accepted_at, ap.offer_accepted_at, ap.current_stage into a from ats.offer o join ats.candidate_application ap on ap.id = o.application_id where o.id = v2;
  if a.offer_accepted_at is null or a.accepted_at is null or a.current_stage <> 'OFFER' then raise exception 'accept not persisted %', a; end if;
  if (select count(*) from ats.audit_event where entity_id = v2) <> 5 then raise exception 'v2 audit rows %', (select count(*) from ats.audit_event where entity_id = v2); end if;
  if (select array_agg(detail->>'to_status' order by id) from ats.audit_event where entity_id = v2)
     <> array['DRAFT','PENDING_APPROVAL','APPROVED','SENT','ACCEPTED']::text[] then
    raise exception 'v2 audit trail %', (select array_agg(detail->>'to_status' order by id) from ats.audit_event where entity_id = v2);
  end if;
end $$;
select 'PASS: offer_create_submit_sod_approve_send_accept';

-- @test one_accepted_per_application_named_error_rolls_back
do $$
declare before record; after record; e text; v_rev int;
begin
  select revision, offer_accepted_at into before from ats.candidate_application where id = '0000000a-0000-0000-0000-000000000034';
  select revision into v_rev from ats.offer where id = '0000000a-0000-0000-0000-000000000051';
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  perform ats_test.t_run(format('select ats.fn_decide_offer(%L,%s,%L)', '0000000a-0000-0000-0000-000000000051', v_rev, 'SENT'));
  e := ats_test.t_err(format('select ats.fn_decide_offer(%L,%s,%L)', '0000000a-0000-0000-0000-000000000051', v_rev + 1, 'ACCEPTED'));
  raise notice 'second accept -> %', e;
  if e <> '23505|ATS_OFFER_ALREADY_ACCEPTED' then raise exception 'second accept gave %', e; end if;
  perform ats_test.t_admin();
  select revision, offer_accepted_at into after from ats.candidate_application where id = '0000000a-0000-0000-0000-000000000034';
  if before is distinct from after then raise exception 'application not rolled back % -> %', before, after; end if;
  if (select status from ats.offer where id = '0000000a-0000-0000-0000-000000000051') <> 'SENT'
     or (select accepted_at from ats.offer where id = '0000000a-0000-0000-0000-000000000051') is not null then raise exception 'offer 51 not rolled back'; end if;
  if (select count(*) from ats.audit_event where entity_id = '0000000a-0000-0000-0000-000000000051' and detail->>'to_status' = 'ACCEPTED') <> 0 then raise exception 'audit for failed accept'; end if;
end $$;
select 'PASS: one_accepted_per_application_named_error_rolls_back';

-- @test offer_check_every_transition
-- Into ACCEPTED: only SENT->ACCEPTED (sets accepted_at). Out of ACCEPTED: refused 55000 for every target.
-- SENT->DECLINED and DRAFT->WITHDRAWN null accepted_at. Invariant checked over every offer row afterwards.
do $$
declare d text; v2 uuid; r jsonb; v_rev int;
begin
  select revision into v_rev from ats.offer where id = '0000000a-0000-0000-0000-000000000051';
  select id into v2 from ats.offer where application_id = '0000000a-0000-0000-0000-000000000034' and version_no = 2;
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  foreach d in array array['DRAFT','PENDING_APPROVAL','SENT','DECLINED','WITHDRAWN','EXPIRED','ACCEPTED'] loop
    perform ats_test.t_expect(format('select ats.fn_decide_offer(%L,5,%L)', v2, d), '55000');
  end loop;
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000004');
  foreach d in array array['APPROVED','REJECTED'] loop
    perform ats_test.t_expect(format('select ats.fn_decide_offer(%L,5,%L)', v2, d), '55000');
  end loop;
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  r := ats_test.t_run(format('select ats.fn_decide_offer(%L,%s,%L)', '0000000a-0000-0000-0000-000000000051', v_rev, 'DECLINED'));
  if r->'entity'->>'status' <> 'DECLINED' or r->'entity'->>'accepted_at' is not null then raise exception 'declined %', r; end if;
  perform ats_test.t_admin();
  if exists (select 1 from ats.offer where (status = 'ACCEPTED') <> (accepted_at is not null)) then raise exception 'offer_check invariant broken'; end if;
end $$;
select 'PASS: offer_check_every_transition';

-- @test send_quota_at_limit_55000
do $$
declare e text;
begin
  insert into ats.submission (id, organization_id, application_id, vendor_id, status)
  values ('0000000a-0000-0000-0000-000000000071', 1, '0000000a-0000-0000-0000-000000000033', '0000000a-0000-0000-0000-000000000001', 'READY');
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  e := ats_test.t_err($q$select ats.fn_send_submission('0000000a-0000-0000-0000-000000000071',1,'33333333-3333-3333-3333-333333333333')$q$);
  raise notice 'send at quota limit -> %', e;
  if e <> '55000|ATS_VENDOR_QUOTA_EXHAUSTED' then raise exception 'send at limit gave %', e; end if;
  perform ats_test.t_admin();
  if (select consumed_count from ats.vendor_requisition_quota where id = '0000000a-0000-0000-0000-000000000040') <> 2 then raise exception 'quota moved'; end if;
  if (select status from ats.submission where id = '0000000a-0000-0000-0000-000000000071') <> 'READY' then raise exception 'submission sent'; end if;
  if exists (select 1 from ats.submission_event where submission_id = '0000000a-0000-0000-0000-000000000071') then raise exception 'event written'; end if;
end $$;
select 'PASS: send_quota_at_limit_55000';

-- @test send_consumes_quota_once_replay_none
do $$
declare r jsonb; r2 jsonb; a ats.audit_event%rowtype;
begin
  update ats.vendor_requisition_quota set quota_limit = 3 where id = '0000000a-0000-0000-0000-000000000040';
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  r := ats_test.t_run($q$select ats.fn_send_submission('0000000a-0000-0000-0000-000000000071',1,'33333333-3333-3333-3333-333333333333')$q$);
  r2 := ats_test.t_run($q$select ats.fn_send_submission('0000000a-0000-0000-0000-000000000071',1,'33333333-3333-3333-3333-333333333333')$q$);
  if (r->>'replayed')::boolean or not (r2->>'replayed')::boolean then raise exception 'replay flags % %', r, r2; end if;
  perform ats_test.t_admin();
  if (select consumed_count from ats.vendor_requisition_quota where id = '0000000a-0000-0000-0000-000000000040') <> 3 then raise exception 'quota not consumed exactly once'; end if;
  if (select count(*) from ats.submission_event where submission_id = '0000000a-0000-0000-0000-000000000071') <> 1 then raise exception 'event count'; end if;
  if (select count(*) from ats.audit_event where action = 'QUOTA_CONSUMED' and detail->>'submission_id' = '0000000a-0000-0000-0000-000000000071') <> 1 then raise exception 'quota audit count'; end if;
  select * into a from ats.audit_event where action = 'QUOTA_CONSUMED' and detail->>'submission_id' = '0000000a-0000-0000-0000-000000000071';
  if (select array_agg(k order by k) from jsonb_object_keys(a.detail) k) <> array['opening_id','quota_id','submission_id','vendor_id']
     or a.correlation_id::text <> r->>'correlation_id' or a.entity_id <> '0000000a-0000-0000-0000-000000000040' then
    raise exception 'quota audit %', to_jsonb(a);
  end if;
end $$;
select 'PASS: send_consumes_quota_once_replay_none';

-- @test send_without_vendor_or_quota_row_unlimited
do $$
declare v_app uuid; r jsonb;
begin
  select id into v_app from ats.candidate_application where candidate_id = '0000000a-0000-0000-0000-000000000021';
  insert into ats.submission (id, organization_id, application_id, vendor_id, status)
  values ('0000000a-0000-0000-0000-000000000072', 1, v_app, null, 'READY');
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  r := ats_test.t_run($q$select ats.fn_send_submission('0000000a-0000-0000-0000-000000000072',1,'44444444-4444-4444-4444-444444444444')$q$);
  perform ats_test.t_admin();
  update ats.submission set status = 'WITHDRAWN' where id = '0000000a-0000-0000-0000-000000000072';
  insert into mfin.vendor values ('0000000a-0000-0000-0000-000000000009', 1, 'Vendor A2 (no quota row)');
  insert into ats.submission (id, organization_id, application_id, vendor_id, status)
  values ('0000000a-0000-0000-0000-000000000073', 1, v_app, '0000000a-0000-0000-0000-000000000009', 'READY');
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  r := ats_test.t_run($q$select ats.fn_send_submission('0000000a-0000-0000-0000-000000000073',1,'55555555-5555-5555-5555-555555555555')$q$);
  if r->'entity'->>'status' <> 'SENT' then raise exception 'no-quota send %', r; end if;
  perform ats_test.t_admin();
  if (select consumed_count from ats.vendor_requisition_quota where id = '0000000a-0000-0000-0000-000000000040') <> 3 then raise exception 'quota touched'; end if;
  if exists (select 1 from ats.audit_event where action = 'QUOTA_CONSUMED' and detail->>'submission_id' in ('0000000a-0000-0000-0000-000000000072','0000000a-0000-0000-0000-000000000073')) then raise exception 'quota audit written without quota row'; end if;
end $$;
select 'PASS: send_without_vendor_or_quota_row_unlimited';

-- @test audit_event_rls_and_no_writes
do $$
declare n int;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  select count(*) into n from ats.audit_event; if n = 0 then raise exception 'org A reader sees no audit rows'; end if;
  perform ats_test.t_expect($q$insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id) values (1,'OFFER',gen_random_uuid(),'OFFER_CREATED',gen_random_uuid(),gen_random_uuid())$q$, '42501');
  perform ats_test.t_expect($q$update ats.audit_event set action = 'OFFER_CREATED'$q$, '42501');
  perform ats_test.t_expect($q$delete from ats.audit_event$q$, '42501');
  perform ats_test.t_as('bbbbbbbb-0000-0000-0000-000000000001');
  select count(*) into n from ats.audit_event; if n <> 0 then raise exception 'org B sees % audit rows', n; end if;
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000002');
  select count(*) into n from ats.audit_event; if n <> 0 then raise exception 'unprivileged sees % audit rows', n; end if;
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000003');
  select count(*) into n from ats.audit_event; if n <> 0 then raise exception 'must-change sees % audit rows', n; end if;
end $$;
select 'PASS: audit_event_rls_and_no_writes';

-- @test audit_six_writers_detail_keys_only
do $$
declare bad text;
begin
  if (select array_agg(distinct action order by action) from ats.audit_event)
     <> array['INTERVIEW_COMPLETED','OFFER_CREATED','OFFER_DECIDED','OFFER_SUBMITTED_FOR_APPROVAL','QUOTA_CONSUMED','SCORECARD_SUBMITTED'] then
    raise exception 'writers seen: %', (select array_agg(distinct action) from ats.audit_event);
  end if;
  select string_agg(distinct k, ',') into bad from ats.audit_event, jsonb_object_keys(detail) k
   where k not in ('offer_id','application_id','version_no','from_status','to_status','interview_id','scorecard_id',
                   'quota_id','submission_id','opening_id','vendor_id');
  if bad is not null then raise exception 'disallowed detail keys %', bad; end if;
  if exists (select 1 from ats.audit_event where detail::text ~* '(rate|score\"|evidence|name)') then raise exception 'sensitive text in detail'; end if;
end $$;
select 'PASS: audit_six_writers_detail_keys_only';
