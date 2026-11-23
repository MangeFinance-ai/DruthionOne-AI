-- TEST ONLY — runs after ats_mutation_gaps_test.sql (reuses the ats_test helpers) on a scratch DB with
-- 75_ats_commands_fixes_PROPOSED.sql applied. Same convention: one DO block per test, then `select 'PASS: <name>'`.
-- Own rows: candidates/applications 0000000d-...-00NN. App X (…0031) holds one offer per status for the
-- illegal-transition sweep; app Y (…0032) walks every allowed transition through the commands.
-- Users: a_recruiter …01 creates/sends; a_approver …04 approves (separation of duty).

insert into ats.candidate (id, organization_id, full_name, email_normalized) values
  ('0000000d-0000-0000-0000-000000000021', 1, 'Fix X', 'fx@a.test'),
  ('0000000d-0000-0000-0000-000000000022', 1, 'Fix Y', 'fy@a.test');
insert into ats.candidate_application (id, organization_id, candidate_id, opening_id, current_stage) values
  ('0000000d-0000-0000-0000-000000000031', 1, '0000000d-0000-0000-0000-000000000021', '0000000a-0000-0000-0000-000000000010', 'OFFER'),
  ('0000000d-0000-0000-0000-000000000032', 1, '0000000d-0000-0000-0000-000000000022', '0000000a-0000-0000-0000-000000000010', 'OFFER');
-- one offer per non-ACCEPTED status on app X, created by a_recruiter (ACCEPTED source: fixture offer 50)
insert into ats.offer (organization_id, application_id, version_no, status, created_by)
select 1, '0000000d-0000-0000-0000-000000000031', n, s, 'aaaaaaaa-0000-0000-0000-000000000001'
  from unnest(array['DRAFT','PENDING_APPROVAL','APPROVED','SENT','REJECTED','DECLINED','WITHDRAWN','EXPIRED']) with ordinality u(s, n);

-- @test offer_every_illegal_transition_55000
-- Runs all 81 (from, to) pairs over the nine statuses (the ACCEPTED source is fixture offer 50). An allowed pair
-- is executed for real and then undone by a sentinel exception (subtransaction rollback), so the allowed set is
-- observed, not read from the map. Exactly the 10 allowed pairs must succeed; the other 71 give 55000.
-- Refused includes DRAFT->APPROVED, DRAFT->SENT, APPROVED->ACCEPTED, SENT->APPROVED, PENDING_APPROVAL->SENT, terminal->anything.
do $$
declare
  allowed text[] := array['APPROVED>SENT','APPROVED>WITHDRAWN','DRAFT>WITHDRAWN',
                          'PENDING_APPROVAL>APPROVED','PENDING_APPROVAL>REJECTED','PENDING_APPROVAL>WITHDRAWN',
                          'SENT>ACCEPTED','SENT>DECLINED','SENT>EXPIRED','SENT>WITHDRAWN'];
  st text[] := array['DRAFT','PENDING_APPROVAL','APPROVED','REJECTED','SENT','ACCEPTED','DECLINED','WITHDRAWN','EXPIRED'];
  t text; o record; n_ref int := 0; n_all int := 0; got text[] := '{}'; e text; h text; before jsonb;
begin
  select jsonb_agg(to_jsonb(x) order by x.id) into before from ats.offer x;
  for o in select id, status, revision from ats.offer
            where application_id = '0000000d-0000-0000-0000-000000000031' or id = '0000000a-0000-0000-0000-000000000050' loop
    foreach t in array st loop
      perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000004');
      begin
        perform ats_test.t_run(format('select ats.fn_decide_offer(%L,%s,%L)', o.id, o.revision, t));
        raise exception 'ats_test:undo_allowed_pair';
      exception when others then
        get stacked diagnostics e = returned_sqlstate, h = pg_exception_hint;
        if sqlerrm = 'ats_test:undo_allowed_pair' then e := 'ALLOWED'; else e := e || '|' || coalesce(h, ''); end if;
      end;
      if e = 'ALLOWED' then n_all := n_all + 1; got := got || (o.status || '>' || t);
      elsif e = '55000|' then n_ref := n_ref + 1;
      else raise exception '% -> % gave %', o.status, t, e; end if;
    end loop;
  end loop;
  perform ats_test.t_admin();
  raise notice 'pairs run: %, allowed: %, refused 55000: %', n_all + n_ref, n_all, n_ref;
  raise notice 'allowed observed: %', (select array_agg(x order by x) from unnest(got) x);
  if n_all + n_ref <> 81 or n_all <> 10 or n_ref <> 71 then raise exception 'expected 10 allowed / 71 refused, got % / %', n_all, n_ref; end if;
  if (select array_agg(x order by x) from unnest(got) x) <> allowed then raise exception 'allowed set % differs', got; end if;
  if (select jsonb_agg(to_jsonb(x) order by x.id) from ats.offer x) is distinct from before then raise exception 'offer rows changed'; end if;
end $$;
select 'PASS: offer_every_illegal_transition_55000';

-- @test offer_every_allowed_transition_once
do $$
declare
  app constant uuid := '0000000d-0000-0000-0000-000000000032';
  v_rev int; r jsonb; o uuid; path text[]; paths text[][] := array[
    array['WITHDRAWN','-','-','-'],            -- DRAFT -> WITHDRAWN
    array['SUBMIT','APPROVED','WITHDRAWN','-'], -- APPROVED -> WITHDRAWN
    array['SUBMIT','REJECTED','-','-'],
    array['SUBMIT','WITHDRAWN','-','-'],       -- PENDING_APPROVAL -> WITHDRAWN
    array['SUBMIT','APPROVED','SENT','DECLINED'],
    array['SUBMIT','APPROVED','SENT','EXPIRED'],
    array['SUBMIT','APPROVED','SENT','WITHDRAWN'],
    array['SUBMIT','APPROVED','SENT','ACCEPTED']];
  i int; d text;
begin
  for i in 1 .. array_length(paths, 1) loop
    perform ats_test.t_admin();
    select revision into v_rev from ats.candidate_application where id = app;
    perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
    r := ats_test.t_run(format('select ats.fn_create_offer(%L,%s,%L,50,80,%L,%L,null,null)', app, v_rev, 'W2', 'HOUR', 'USD'));
    o := (r->'entity'->>'id')::uuid;
    foreach d in array paths[i:i][1:4] loop
      continue when d = '-';
      if d = 'SUBMIT' then
        r := ats_test.t_run(format('select ats.fn_submit_offer_for_approval(%L,%s)', o, (r->>'revision')::int));
      else
        perform ats_test.t_as(case when d in ('APPROVED','REJECTED') then 'aaaaaaaa-0000-0000-0000-000000000004'::uuid
                                   else 'aaaaaaaa-0000-0000-0000-000000000001'::uuid end);
        r := ats_test.t_run(format('select ats.fn_decide_offer(%L,%s,%L)', o, (r->>'revision')::int, d));
        if r->'entity'->>'status' <> d then raise exception 'path % step % gave %', i, d, r; end if;
      end if;
    end loop;
    raise notice 'path % ends %', i, r->'entity'->>'status';
    -- Only fn_decide_offer writes candidate_application.offer_accepted_at (no CHECK ties it to the offer):
    -- still null after every non-ACCEPTED end state, equal to offer.accepted_at after ACCEPTED.
    -- (Replaces an offer_check assertion that the table CHECK already enforced and so could never fail.)
    perform ats_test.t_admin();
    if r->'entity'->>'status' = 'ACCEPTED' then
      if (select offer_accepted_at from ats.candidate_application where id = app)
         is distinct from (select accepted_at from ats.offer where id = o) or (select accepted_at from ats.offer where id = o) is null then
        raise exception 'path % ACCEPTED: application.offer_accepted_at does not equal offer.accepted_at', i;
      end if;
    elsif (select offer_accepted_at from ats.candidate_application where id = app) is not null then
      raise exception 'path % ends % but application.offer_accepted_at is set', i, r->'entity'->>'status';
    end if;
  end loop;
  perform ats_test.t_admin();
  if (select array_agg(status order by version_no) from ats.offer where application_id = app)
     <> array['WITHDRAWN','WITHDRAWN','REJECTED','WITHDRAWN','DECLINED','EXPIRED','WITHDRAWN','ACCEPTED'] then
    raise exception 'final statuses %', (select array_agg(status order by version_no) from ats.offer where application_id = app);
  end if;
end $$;
select 'PASS: offer_every_allowed_transition_once';

-- @test withdraw_pending_approval_offer
-- PENDING_APPROVAL -> WITHDRAWN by a_recruiter (ATS_OFFER:UPDATE, the privilege every WITHDRAWN uses).
do $$
declare o uuid; r jsonb; x ats.offer%rowtype; a ats.audit_event%rowtype;
begin
  insert into ats.offer (organization_id, application_id, version_no, status, created_by)
  values (1, '0000000d-0000-0000-0000-000000000031', 10, 'PENDING_APPROVAL', 'aaaaaaaa-0000-0000-0000-000000000001') returning id into o;
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  r := ats_test.t_run(format('select ats.fn_decide_offer(%L,1,%L)', o, 'WITHDRAWN'));
  perform ats_test.t_admin();
  select * into x from ats.offer where id = o;
  if x.status <> 'WITHDRAWN' or x.revision <> 2 or r->'entity'->>'status' <> 'WITHDRAWN' then raise exception 'withdraw gave % / %', r, to_jsonb(x); end if;
  -- offer_check invariant on this row, plus no approval stamped
  if (x.status = 'ACCEPTED') <> (x.accepted_at is not null) or x.approved_by is not null or x.approved_at is not null then
    raise exception 'withdrawn row %', to_jsonb(x);
  end if;
  if (select count(*) from ats.audit_event where entity_id = o) <> 1 then raise exception 'audit count for withdrawn offer'; end if;
  select * into a from ats.audit_event where entity_id = o;
  if a.entity_type <> 'OFFER' or a.action <> 'OFFER_DECIDED' or a.organization_id <> 1
     or a.actor_auth_user_id <> 'aaaaaaaa-0000-0000-0000-000000000001' or a.correlation_id::text <> r->>'correlation_id'
     or a.detail <> jsonb_build_object('offer_id', o, 'application_id', '0000000d-0000-0000-0000-000000000031'::uuid,
                                       'from_status', 'PENDING_APPROVAL', 'to_status', 'WITHDRAWN') then
    raise exception 'audit row %', to_jsonb(a);
  end if;
end $$;
select 'PASS: withdraw_pending_approval_offer';

-- @test approve_null_creator_named_error
do $$
declare o uuid; e text;
begin
  insert into ats.offer (organization_id, application_id, version_no, status, created_by)
  values (1, '0000000d-0000-0000-0000-000000000031', 9, 'PENDING_APPROVAL', null) returning id into o;
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000004');
  e := ats_test.t_err(format('select ats.fn_decide_offer(%L,1,%L)', o, 'APPROVED'));
  raise notice 'approve offer with NULL created_by -> %', e;
  if e <> '55000|ATS_OFFER_CREATOR_UNKNOWN' then raise exception 'null creator approve gave %', e; end if;
  perform ats_test.t_admin();
  if (select (status, approved_by) from ats.offer where id = o) is distinct from ('PENDING_APPROVAL'::text, null::uuid) then raise exception 'offer changed'; end if;
end $$;
select 'PASS: approve_null_creator_named_error';

-- @test create_offer_after_accepted_refused
do $$
declare v_rev int; n0 int; e text;
begin
  select revision into v_rev from ats.candidate_application where id = '0000000d-0000-0000-0000-000000000032';
  select count(*) into n0 from ats.offer;
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  e := ats_test.t_err(format('select ats.fn_create_offer(%L,%s,%L,50,80,%L,%L,null,null)', '0000000d-0000-0000-0000-000000000032', v_rev, 'W2', 'HOUR', 'USD'));
  raise notice 'create offer after ACCEPTED -> %', e;
  if e <> '55000|ATS_OFFER_ALREADY_ACCEPTED' then raise exception 'create after accepted gave %', e; end if;
  perform ats_test.t_admin();
  if (select count(*) from ats.offer) <> n0 then raise exception 'offer created'; end if;
end $$;
select 'PASS: create_offer_after_accepted_refused';

-- @test complete_interview_requires_active_application
do $$
declare e text; s text;
begin
  insert into ats.interview (id, organization_id, application_id, round_label, mode, starts_at, ends_at, status)
  values ('0000000d-0000-0000-0000-000000000060', 1, '0000000d-0000-0000-0000-000000000031', 'Fix R1', 'VIDEO',
          now() - interval '2 hours', now() - interval '1 hour', 'SCHEDULED');
  foreach s in array array['ON_HOLD','REJECTED','WITHDRAWN'] loop
    update ats.candidate_application set status = s where id = '0000000d-0000-0000-0000-000000000031';
    perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
    e := ats_test.t_err($q$select ats.fn_complete_interview('0000000d-0000-0000-0000-000000000060',1,'COMPLETED')$q$);
    raise notice 'complete interview, application % -> %', s, e;
    if e <> '55000|' then raise exception 'application % gave %', s, e; end if;
    perform ats_test.t_admin();
  end loop;
  if (select (status, revision) from ats.interview where id = '0000000d-0000-0000-0000-000000000060') is distinct from ('SCHEDULED'::text, 1) then raise exception 'interview changed'; end if;
  update ats.candidate_application set status = 'ACTIVE' where id = '0000000d-0000-0000-0000-000000000031';
end $$;
select 'PASS: complete_interview_requires_active_application';

-- @test no_show_reachable
do $$
declare r jsonb;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  r := ats_test.t_run($q$select ats.fn_complete_interview('0000000d-0000-0000-0000-000000000060',1,'NO_SHOW')$q$);
  if r->'entity'->>'status' <> 'NO_SHOW' then raise exception 'no-show %', r; end if;
end $$;
select 'PASS: no_show_reachable';

-- @test scorecard_delete_after_submit_rejected
do $$
declare e text;
begin
  -- as postgres (superuser): the trigger still refuses
  e := ats_test.t_err($q$delete from ats.interview_scorecard where interview_id = '0000000a-0000-0000-0000-000000000060'$q$);
  raise notice 'delete submitted scorecard -> %', e;
  if e <> '55000|ATS_SCORECARD_SUBMITTED' then raise exception 'delete gave %', e; end if;
  if (select count(*) from ats.interview_scorecard where interview_id = '0000000a-0000-0000-0000-000000000060') <> 1 then raise exception 'scorecard deleted'; end if;
  -- an unsubmitted row is still deletable (the DELETE branch returns OLD)
  insert into ats.interview_scorecard (organization_id, interview_id, interviewer_auth_user_id, recommendation, decision_evidence)
  values (1, '0000000d-0000-0000-0000-000000000060', 'aaaaaaaa-0000-0000-0000-000000000002', 'HOLD', 'draft');
  delete from ats.interview_scorecard where interview_id = '0000000d-0000-0000-0000-000000000060';
  if exists (select 1 from ats.interview_scorecard where interview_id = '0000000d-0000-0000-0000-000000000060') then raise exception 'unsubmitted not deleted'; end if;
end $$;
select 'PASS: scorecard_delete_after_submit_rejected';

-- Task H Part A additions. Own rows 0000000d-...-0023..0025 (candidates), -0033..0035 (applications):
-- app P (…0033) RTR_DONE for prepare_submission, app Z (…0034) OFFER for one-live-offer, app W (…0035) INTERVIEW.
insert into ats.candidate (id, organization_id, full_name, email_normalized) values
  ('0000000d-0000-0000-0000-000000000023', 1, 'Fix P', 'fp@a.test'),
  ('0000000d-0000-0000-0000-000000000024', 1, 'Fix Z', 'fz@a.test'),
  ('0000000d-0000-0000-0000-000000000025', 1, 'Fix W', 'fw@a.test');
insert into ats.candidate_application (id, organization_id, candidate_id, opening_id, current_stage) values
  ('0000000d-0000-0000-0000-000000000033', 1, '0000000d-0000-0000-0000-000000000023', '0000000a-0000-0000-0000-000000000010', 'RTR_DONE'),
  ('0000000d-0000-0000-0000-000000000034', 1, '0000000d-0000-0000-0000-000000000024', '0000000a-0000-0000-0000-000000000010', 'OFFER'),
  ('0000000d-0000-0000-0000-000000000035', 1, '0000000d-0000-0000-0000-000000000025', '0000000a-0000-0000-0000-000000000010', 'INTERVIEW');
insert into ats.rtr_authorization (organization_id, application_id, consent_version, consent_text_sha256, signer_legal_name,
                                   signature_method, signed_at, evidence_sha256, correlation_id, recorded_by)
values (1, '0000000d-0000-0000-0000-000000000033', 'v1', repeat('a', 64), 'Fix P', 'TYPED_NAME', now(), repeat('b', 64),
        gen_random_uuid(), 'aaaaaaaa-0000-0000-0000-000000000001');

-- @test prepare_submission_snapshot_has_no_pay_rate
-- The vendor-facing payload_snapshot must not carry the internal pay rate; the column keeps it.
do $$
declare r jsonb; s ats.submission%rowtype;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  r := ats_test.t_run($q$select ats.fn_prepare_submission('0000000d-0000-0000-0000-000000000033',1,'0000000a-0000-0000-0000-000000000001','0000000a-0000-0000-0000-000000000003',90,60)$q$);
  perform ats_test.t_admin();
  select * into s from ats.submission where id = (r->'entity'->>'id')::uuid;
  raise notice 'snapshot keys %, pay_rate column %', (select array_agg(k order by k) from jsonb_object_keys(s.payload_snapshot) k), s.pay_rate;
  if s.payload_snapshot ? 'pay_rate' then raise exception 'snapshot carries pay_rate: %', s.payload_snapshot; end if;
  if (s.payload_snapshot->>'bill_rate')::numeric <> 90 then raise exception 'snapshot bill_rate %', s.payload_snapshot->>'bill_rate'; end if;
  if s.pay_rate <> 60 or s.bill_rate <> 90 then raise exception 'columns pay % bill %', s.pay_rate, s.bill_rate; end if;
end $$;
select 'PASS: prepare_submission_snapshot_has_no_pay_rate';

-- @test schedule_interview_replay_only_when_identical
-- Identical call replays; each of the six detail fields differing gives 55000 ATS_INTERVIEW_ROUND_ALREADY_SCHEDULED
-- and writes nothing; a CANCELLED interview for the same round does not block a new one.
do $$
declare
  app constant text := '0000000d-0000-0000-0000-000000000035';
  base text[] := array['VIDEO','2030-02-01 10:00+00','2030-02-01 11:00+00','UTC','https://meet.test/w','["p1"]'];
  diffs text[][] := array[
    array['PHONE','2030-02-01 10:00+00','2030-02-01 11:00+00','UTC','https://meet.test/w','["p1"]'],
    array['VIDEO','2030-02-01 09:00+00','2030-02-01 11:00+00','UTC','https://meet.test/w','["p1"]'],
    array['VIDEO','2030-02-01 10:00+00','2030-02-01 12:00+00','UTC','https://meet.test/w','["p1"]'],
    array['VIDEO','2030-02-01 10:00+00','2030-02-01 11:00+00','America/Phoenix','https://meet.test/w','["p1"]'],
    array['VIDEO','2030-02-01 10:00+00','2030-02-01 11:00+00','UTC','https://meet.test/other','["p1"]'],
    array['VIDEO','2030-02-01 10:00+00','2030-02-01 11:00+00','UTC','https://meet.test/w','["p2"]']];
  r jsonb; r2 jsonb; e text; i int; n0 int; v_cancelled uuid;
  q constant text := 'select ats.fn_schedule_interview(%L,%L,%L,%L,%L,%L,%L,%L::jsonb)';
begin
  -- a CANCELLED interview for 'Fix W1' does not block
  insert into ats.interview (organization_id, application_id, round_label, mode, starts_at, ends_at, timezone, location_or_link, panel_json, status)
  values (1, app::uuid, 'Fix W1', 'PHONE', '2030-01-15 10:00+00', '2030-01-15 11:00+00', 'UTC', 'https://old', '[]', 'CANCELLED')
  returning id into v_cancelled;
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  r := ats_test.t_run(format(q, app, 'Fix W1', base[1], base[2], base[3], base[4], base[5], base[6]));
  if (r->>'replayed')::boolean or (r->'entity'->>'id')::uuid = v_cancelled then raise exception 'cancelled interview blocked or replayed: %', r; end if;
  r2 := ats_test.t_run(format(q, app, ' Fix W1 ', base[1], base[2], base[3], base[4], ' ' || base[5] || ' ', base[6]));
  if not (r2->>'replayed')::boolean or r2->'entity'->>'id' <> r->'entity'->>'id' then raise exception 'identical call did not replay: %', r2; end if;
  perform ats_test.t_admin();
  select count(*) into n0 from ats.interview;
  for i in 1 .. 6 loop
    perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
    e := ats_test.t_err(format(q, app, 'Fix W1', diffs[i][1], diffs[i][2], diffs[i][3], diffs[i][4], diffs[i][5], diffs[i][6]));
    raise notice 'differing field % -> %', i, e;
    if e <> '55000|ATS_INTERVIEW_ROUND_ALREADY_SCHEDULED' then raise exception 'field % gave %', i, e; end if;
  end loop;
  perform ats_test.t_admin();
  if (select count(*) from ats.interview) <> n0 then raise exception 'interview rows written'; end if;
end $$;
select 'PASS: schedule_interview_replay_only_when_identical';

-- @test create_offer_one_live_per_application
-- While a DRAFT exists a second create gives 55000 ATS_OFFER_LIVE_EXISTS; after WITHDRAWN a new create works.
do $$
declare app constant uuid := '0000000d-0000-0000-0000-000000000034'; v_rev int; r jsonb; e text; n0 int;
  q constant text := 'select ats.fn_create_offer(%L,%s,%L,50,80,%L,%L,null,null)';
begin
  select revision into v_rev from ats.candidate_application where id = app;
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  r := ats_test.t_run(format(q, app, v_rev, 'W2', 'HOUR', 'USD'));
  e := ats_test.t_err(format(q, app, v_rev, 'W2', 'HOUR', 'USD'));
  raise notice 'second create while DRAFT -> %', e;
  if e <> '55000|ATS_OFFER_LIVE_EXISTS' then raise exception 'second create gave %', e; end if;
  perform ats_test.t_run(format('select ats.fn_decide_offer(%L,%s,%L)', r->'entity'->>'id', (r->>'revision')::int, 'WITHDRAWN'));
  r := ats_test.t_run(format(q, app, v_rev, 'W2', 'HOUR', 'USD'));
  if r->'entity'->>'status' <> 'DRAFT' or (r->'entity'->>'version_no')::int <> 2 then raise exception 'create after withdraw %', r; end if;
  perform ats_test.t_admin();
  select count(*) into n0 from ats.offer where application_id = app;
  if n0 <> 2 then raise exception 'offers on app Z: %', n0; end if;
end $$;
select 'PASS: create_offer_one_live_per_application';

-- @test create_offer_accepted_beats_live
-- App Y has an ACCEPTED offer; a live DRAFT inserted beside it must not change the error: ACCEPTED keeps priority.
do $$
declare v_rev int; e text;
begin
  insert into ats.offer (organization_id, application_id, version_no, status, created_by)
  values (1, '0000000d-0000-0000-0000-000000000032', 20, 'DRAFT', 'aaaaaaaa-0000-0000-0000-000000000001');
  select revision into v_rev from ats.candidate_application where id = '0000000d-0000-0000-0000-000000000032';
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  e := ats_test.t_err(format('select ats.fn_create_offer(%L,%s,%L,50,80,%L,%L,null,null)', '0000000d-0000-0000-0000-000000000032', v_rev, 'W2', 'HOUR', 'USD'));
  raise notice 'create with ACCEPTED and DRAFT present -> %', e;
  if e <> '55000|ATS_OFFER_ALREADY_ACCEPTED' then raise exception 'gave %', e; end if;
  perform ats_test.t_admin();
end $$;
select 'PASS: create_offer_accepted_beats_live';
