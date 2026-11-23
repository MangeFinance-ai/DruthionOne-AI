-- TEST ONLY — scratch database loaded with 00_stub_platform.sql, the two ats migrations and 10_fixtures.sql.
-- Every test is one DO block (its own transaction under autocommit) followed by `select 'PASS: <name>'`.
-- A failed expectation raises, so the PASS line never prints. Lines starting `-- @test` delimit tests
-- for the PGlite runner; psql ignores them. Tests share state and must run in file order.
-- Impersonation mirrors PostgREST: set_config('request.jwt.claim.sub', uid, true) + SET LOCAL ROLE authenticated.

create schema ats_test;
grant usage on schema ats_test to authenticated;

create function ats_test.t_as(p_uid uuid) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', coalesce(p_uid::text, ''), true);
  execute 'set local role authenticated';
end $$;

-- Back to postgres (session user) for privileged checks inside the same test.
create function ats_test.t_admin() returns void language plpgsql as $$
begin
  execute 'reset role';
  perform set_config('request.jwt.claim.sub', '', true);
end $$;

-- 'OK' or '<sqlstate>|<hint>' of running p_sql as the current role.
create function ats_test.t_err(p_sql text) returns text language plpgsql as $$
declare st text; h text;
begin
  execute p_sql;
  return 'OK';
exception when others then
  get stacked diagnostics st = returned_sqlstate, h = pg_exception_hint;
  return st || '|' || coalesce(h, '');
end $$;

create function ats_test.t_expect(p_sql text, p_state text) returns void language plpgsql as $$
declare r text := ats_test.t_err(p_sql);
begin
  if split_part(r, '|', 1) <> p_state then
    raise exception 'expected % got % for: %', p_state, r, p_sql;
  end if;
end $$;

create function ats_test.t_run(p_sql text) returns jsonb language plpgsql as $$
declare r jsonb;
begin
  execute p_sql into r;
  return r;
end $$;

grant execute on all functions in schema ats_test to authenticated;

-- @test cross_tenant_commands_P0002
do $$
declare
  c text[] := array[
    $q$select ats.fn_create_application('0000000a-0000-0000-0000-000000000021','0000000a-0000-0000-0000-000000000010')$q$,
    $q$select ats.fn_transition_stage('0000000a-0000-0000-0000-000000000032',1,'RTR_DONE','cross tenant')$q$,
    $q$select ats.fn_sign_rtr('0000000a-0000-0000-0000-000000000032','v1',repeat('a',64),'X Y','TYPED_NAME',repeat('b',64))$q$,
    $q$select ats.fn_prepare_submission('0000000a-0000-0000-0000-000000000032',1,'0000000a-0000-0000-0000-000000000001','0000000a-0000-0000-0000-000000000003',100,60)$q$,
    $q$select ats.fn_send_submission('0000000a-0000-0000-0000-000000000070',1,'0000000a-0000-0000-0000-0000000000f0')$q$,
    $q$select ats.fn_log_submission_event('0000000a-0000-0000-0000-000000000070',1,'ACKNOWLEDGED','VENDOR','x')$q$,
    $q$select ats.fn_schedule_interview('0000000a-0000-0000-0000-000000000034','Round 9','VIDEO',now()+interval '1 day',now()+interval '25 hours','UTC','https://x',jsonb '[]')$q$,
    $q$select ats.fn_submit_scorecard('0000000a-0000-0000-0000-000000000060','ADVANCE','evidence',4,4,4,4)$q$,
    $q$select ats.fn_decide_offer('0000000a-0000-0000-0000-000000000050',1,'ACCEPTED')$q$];
  s text;
begin
  perform ats_test.t_as('bbbbbbbb-0000-0000-0000-000000000001');
  foreach s in array c loop perform ats_test.t_expect(s, 'P0002'); end loop;
  perform ats_test.t_admin();
  -- nothing changed in org A
  if (select count(*) from ats.candidate_application where organization_id = 1) <> 3 then raise exception 'org A applications changed'; end if;
  if (select count(*) from ats.interview where organization_id = 1) <> 1 then raise exception 'org A interviews changed'; end if;
  if (select count(*) from ats.interview_scorecard) <> 0 then raise exception 'scorecard leaked in'; end if;
  if (select consumed_count from ats.vendor_requisition_quota where id = '0000000a-0000-0000-0000-000000000040') <> 0 then raise exception 'quota changed'; end if;
  if (select status from ats.offer where id = '0000000a-0000-0000-0000-000000000050') <> 'SENT' then raise exception 'offer changed'; end if;
end $$;
select 'PASS: cross_tenant_commands_P0002';

-- @test cross_tenant_direct_read_write
do $$
declare n int;
begin
  perform ats_test.t_as('bbbbbbbb-0000-0000-0000-000000000001');
  select count(*) into n from ats.candidate where organization_id = 1;
  if n <> 0 then raise exception 'b_recruiter read % org A candidates', n; end if;
  select count(*) into n from ats.candidate;
  if n <> 1 then raise exception 'b_recruiter should see exactly its 1 candidate, saw %', n; end if;
  select count(*) into n from ats.submission; if n <> 0 then raise exception 'submission leak %', n; end if;
  select count(*) into n from ats.offer; if n <> 0 then raise exception 'offer leak %', n; end if;
  -- governed table: no insert grant at all
  perform ats_test.t_expect($q$insert into ats.stage_history (organization_id, application_id, to_stage, actor_auth_user_id) values (1,'0000000a-0000-0000-0000-000000000032','OFFER','bbbbbbbb-0000-0000-0000-000000000001')$q$, '42501');
  perform ats_test.t_expect($q$update ats.candidate_application set current_stage = 'OFFER' where id = '0000000a-0000-0000-0000-000000000032'$q$, '42501');
  -- master table with insert grant: RLS refuses org A
  perform ats_test.t_expect($q$insert into ats.candidate (organization_id, full_name) values (1, 'Intruder')$q$, '42501');
  execute $q$update ats.candidate set full_name = 'pwned' where organization_id = 1$q$;
  get diagnostics n = row_count;
  if n <> 0 then raise exception 'b_recruiter updated % org A candidates', n; end if;
end $$;
select 'PASS: cross_tenant_direct_read_write';

-- @test unprivileged_42501_every_command
do $$
declare
  c text[] := array[
    $q$select ats.fn_create_application('0000000a-0000-0000-0000-000000000021','0000000a-0000-0000-0000-000000000010')$q$,
    $q$select ats.fn_transition_stage('0000000a-0000-0000-0000-000000000032',1,'RTR_DONE','unpriv')$q$,
    $q$select ats.fn_sign_rtr('0000000a-0000-0000-0000-000000000032','v1',repeat('a',64),'X Y','TYPED_NAME',repeat('b',64))$q$,
    $q$select ats.fn_prepare_submission('0000000a-0000-0000-0000-000000000032',1,'0000000a-0000-0000-0000-000000000001','0000000a-0000-0000-0000-000000000003',100,60)$q$,
    $q$select ats.fn_send_submission('0000000a-0000-0000-0000-000000000070',1,'0000000a-0000-0000-0000-0000000000f0')$q$,
    $q$select ats.fn_reserve_vendor_quota('0000000a-0000-0000-0000-000000000010','0000000a-0000-0000-0000-000000000001',1)$q$,
    $q$select ats.fn_log_submission_event('0000000a-0000-0000-0000-000000000070',1,'ACKNOWLEDGED','VENDOR','x')$q$,
    $q$select ats.fn_schedule_interview('0000000a-0000-0000-0000-000000000034','Round 9','VIDEO',now()+interval '1 day',now()+interval '25 hours','UTC','https://x',jsonb '[]')$q$,
    $q$select ats.fn_submit_scorecard('0000000a-0000-0000-0000-000000000060','ADVANCE','evidence',4,4,4,4)$q$,
    $q$select ats.fn_decide_offer('0000000a-0000-0000-0000-000000000050',1,'ACCEPTED')$q$,
    $q$select ats.fn_decide_offer('0000000a-0000-0000-0000-000000000051',1,'APPROVED')$q$];
  s text; n int;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000002');
  foreach s in array c loop perform ats_test.t_expect(s, '42501'); end loop;
  select count(*) into n from ats.candidate; if n <> 0 then raise exception 'unprivileged read % candidates', n; end if;
end $$;
select 'PASS: unprivileged_42501_every_command';

-- @test must_change_password_42501_hint
do $$
declare
  c text[] := array[
    $q$select ats.fn_create_application('0000000a-0000-0000-0000-000000000021','0000000a-0000-0000-0000-000000000010')$q$,
    $q$select ats.fn_transition_stage('0000000a-0000-0000-0000-000000000032',1,'RTR_DONE','mcp')$q$,
    $q$select ats.fn_sign_rtr('0000000a-0000-0000-0000-000000000032','v1',repeat('a',64),'X Y','TYPED_NAME',repeat('b',64))$q$,
    $q$select ats.fn_prepare_submission('0000000a-0000-0000-0000-000000000032',1,'0000000a-0000-0000-0000-000000000001','0000000a-0000-0000-0000-000000000003',100,60)$q$,
    $q$select ats.fn_send_submission('0000000a-0000-0000-0000-000000000070',1,'0000000a-0000-0000-0000-0000000000f0')$q$,
    $q$select ats.fn_log_submission_event('0000000a-0000-0000-0000-000000000070',1,'ACKNOWLEDGED','VENDOR','x')$q$,
    $q$select ats.fn_schedule_interview('0000000a-0000-0000-0000-000000000034','Round 9','VIDEO',now()+interval '1 day',now()+interval '25 hours','UTC','https://x',jsonb '[]')$q$,
    $q$select ats.fn_submit_scorecard('0000000a-0000-0000-0000-000000000060','ADVANCE','evidence',4,4,4,4)$q$,
    $q$select ats.fn_decide_offer('0000000a-0000-0000-0000-000000000050',1,'ACCEPTED')$q$];
  s text; r text;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000003');
  foreach s in array c loop
    r := ats_test.t_err(s);
    if r <> '42501|must_change_password' then raise exception 'expected 42501|must_change_password got % for %', r, s; end if;
  end loop;
end $$;
select 'PASS: must_change_password_42501_hint';

-- @test create_application_and_replay
do $$
declare r jsonb; r2 jsonb; n int;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  r := ats_test.t_run($q$select ats.fn_create_application('0000000a-0000-0000-0000-000000000021','0000000a-0000-0000-0000-000000000010')$q$);
  if (r->>'replayed')::boolean then raise exception 'first create reported replayed'; end if;
  r2 := ats_test.t_run($q$select ats.fn_create_application('0000000a-0000-0000-0000-000000000021','0000000a-0000-0000-0000-000000000010')$q$);
  if not (r2->>'replayed')::boolean then raise exception 'second create not replayed'; end if;
  if r2->'entity'->>'id' <> r->'entity'->>'id' then raise exception 'replay returned a different row'; end if;
  if r2->>'correlation_id' <> r->>'correlation_id' then raise exception 'replay correlation id differs'; end if;
  perform ats_test.t_admin();
  select count(*) into n from ats.stage_history where application_id = (r->'entity'->>'id')::uuid;
  if n <> 1 then raise exception 'expected 1 stage_history row, got %', n; end if;
end $$;
select 'PASS: create_application_and_replay';

-- @test transition_refusals
do $$
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  perform ats_test.t_expect($q$select ats.fn_transition_stage('0000000a-0000-0000-0000-000000000032',1,'SUBMITTED','skip a stage')$q$, '55000');
  perform ats_test.t_expect($q$select ats.fn_transition_stage('0000000a-0000-0000-0000-000000000032',1,'MOVED_TO_ONBOARDING','handoff')$q$, '55000');
  perform ats_test.t_expect($q$select ats.fn_transition_stage('0000000a-0000-0000-0000-000000000032',1,'RTR_DONE','no rtr yet')$q$, '55000');
  perform ats_test.t_expect($q$select ats.fn_transition_stage('0000000a-0000-0000-0000-000000000032',99,'RTR_DONE','stale rev')$q$, '40001');
  perform ats_test.t_admin();
  if (select count(*) from ats.stage_history where application_id = '0000000a-0000-0000-0000-000000000032') <> 1 then raise exception 'history written on refusal'; end if;
end $$;
select 'PASS: transition_refusals';

-- @test sign_rtr_idempotent_and_no_overwrite
do $$
declare r jsonb; r2 jsonb;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  r := ats_test.t_run($q$select ats.fn_sign_rtr('0000000a-0000-0000-0000-000000000032','v1',repeat('a',64),'Cand Two','TYPED_NAME',repeat('b',64))$q$);
  if (r->>'replayed')::boolean then raise exception 'first sign reported replayed'; end if;
  r2 := ats_test.t_run($q$select ats.fn_sign_rtr('0000000a-0000-0000-0000-000000000032','v1',repeat('a',64),'Cand Two','TYPED_NAME',repeat('b',64))$q$);
  if not (r2->>'replayed')::boolean or r2->'entity'->>'id' <> r->'entity'->>'id' then raise exception 'same-hash replay not idempotent: %', r2; end if;
  perform ats_test.t_expect($q$select ats.fn_sign_rtr('0000000a-0000-0000-0000-000000000032','v1',repeat('a',64),'Cand Two','TYPED_NAME',repeat('c',64))$q$, '23505');
  perform ats_test.t_admin();
  if (select count(*) from ats.rtr_authorization where application_id = '0000000a-0000-0000-0000-000000000032') <> 1 then raise exception 'rtr row count wrong'; end if;
  if (select evidence_sha256 from ats.rtr_authorization where application_id = '0000000a-0000-0000-0000-000000000032') <> repeat('b',64) then raise exception 'evidence overwritten'; end if;
end $$;
select 'PASS: sign_rtr_idempotent_and_no_overwrite';

-- @test transition_forward_once_and_replay
do $$
declare r jsonb; r2 jsonb;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  r := ats_test.t_run($q$select ats.fn_transition_stage('0000000a-0000-0000-0000-000000000032',1,'RTR_DONE','RTR signed')$q$);
  if r->'entity'->>'current_stage' <> 'RTR_DONE' or (r->>'revision')::int <> 2 then raise exception 'bad transition result %', r; end if;
  r2 := ats_test.t_run($q$select ats.fn_transition_stage('0000000a-0000-0000-0000-000000000032',1,'RTR_DONE','RTR signed')$q$);
  if not (r2->>'replayed')::boolean or r2->>'correlation_id' <> r->>'correlation_id' then raise exception 'replay wrong %', r2; end if;
  perform ats_test.t_admin();
  if (select count(*) from ats.stage_history where application_id = '0000000a-0000-0000-0000-000000000032' and to_stage = 'RTR_DONE') <> 1 then
    raise exception 'expected exactly one RTR_DONE history row';
  end if;
  if (select count(*) from ats.stage_history where application_id = '0000000a-0000-0000-0000-000000000032') <> 2 then raise exception 'history total wrong'; end if;
end $$;
select 'PASS: transition_forward_once_and_replay';

-- @test prepare_submission_stale_then_ok_then_duplicate
do $$
declare r jsonb; e text;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  perform ats_test.t_expect($q$select ats.fn_prepare_submission('0000000a-0000-0000-0000-000000000032',99,'0000000a-0000-0000-0000-000000000001','0000000a-0000-0000-0000-000000000003',100,60)$q$, '40001');
  r := ats_test.t_run($q$select ats.fn_prepare_submission('0000000a-0000-0000-0000-000000000032',2,'0000000a-0000-0000-0000-000000000001','0000000a-0000-0000-0000-000000000003',100,60)$q$);
  if r->'entity'->>'status' <> 'READY' then raise exception 'submission not READY: %', r; end if;
  e := ats_test.t_err($q$select ats.fn_prepare_submission('0000000a-0000-0000-0000-000000000032',2,'0000000a-0000-0000-0000-000000000001','0000000a-0000-0000-0000-000000000003',100,60)$q$);
  if e <> '23505|ATS_SUBMISSION_ALREADY_LIVE' then raise exception 'duplicate prepare gave % (want 23505|ATS_SUBMISSION_ALREADY_LIVE)', e; end if;
end $$;
select 'PASS: prepare_submission_stale_then_ok_then_duplicate';

-- @test send_submission_stale_replay_and_other_key
do $$
declare v_sub uuid; r jsonb; r2 jsonb; n int;
begin
  select id into v_sub from ats.submission where application_id = '0000000a-0000-0000-0000-000000000032';
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  perform ats_test.t_expect(format('select ats.fn_send_submission(%L,99,%L)', v_sub, '11111111-1111-1111-1111-111111111111'), '40001');
  r := ats_test.t_run(format('select ats.fn_send_submission(%L,1,%L)', v_sub, '11111111-1111-1111-1111-111111111111'));
  if r->'entity'->>'status' <> 'SENT' or (r->>'replayed')::boolean then raise exception 'send result wrong %', r; end if;
  r2 := ats_test.t_run(format('select ats.fn_send_submission(%L,1,%L)', v_sub, '11111111-1111-1111-1111-111111111111'));
  if not (r2->>'replayed')::boolean or r2->'entity'->>'id' <> r->'entity'->>'id' or r2->>'correlation_id' <> r->>'correlation_id' then
    raise exception 'send replay wrong %', r2;
  end if;
  perform ats_test.t_expect(format('select ats.fn_send_submission(%L,2,%L)', v_sub, '22222222-2222-2222-2222-222222222222'), '55000');
  perform ats_test.t_admin();
  select count(*) into n from ats.submission_event where submission_id = v_sub;
  if n <> 1 then raise exception 'expected exactly 1 submission_event, got %', n; end if;
end $$;
select 'PASS: send_submission_stale_replay_and_other_key';

-- @test log_submission_event_and_transition_to_submitted
do $$
declare v_sub uuid; r jsonb;
begin
  select id into v_sub from ats.submission where application_id = '0000000a-0000-0000-0000-000000000032';
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  perform ats_test.t_expect(format('select ats.fn_log_submission_event(%L,2,%L,%L,%L)', v_sub, 'INTERVIEW', 'VENDOR', 'skip'), '55000');
  r := ats_test.t_run(format('select ats.fn_log_submission_event(%L,2,%L,%L,%L)', v_sub, 'ACKNOWLEDGED', 'VENDOR', 'vendor acked'));
  if r->'entity'->>'status' <> 'ACKNOWLEDGED' then raise exception 'log result %', r; end if;
  r := ats_test.t_run($q$select ats.fn_transition_stage('0000000a-0000-0000-0000-000000000032',2,'SUBMITTED','sent to vendor')$q$);
  if r->'entity'->>'current_stage' <> 'SUBMITTED' then raise exception 'transition to SUBMITTED %', r; end if;
end $$;
select 'PASS: log_submission_event_and_transition_to_submitted';

-- @test reserve_vendor_quota_limit
-- Changed for 74_ats_commands_gaps_PROPOSED.sql: authenticated no longer has EXECUTE, so the function is called as
-- postgres with the caller's claim set; and fn_send_submission now consumed 1 (revision 2) earlier in this file.
do $$
declare r jsonb;
begin
  perform ats_test.t_admin();
  perform set_config('request.jwt.claim.sub', 'aaaaaaaa-0000-0000-0000-000000000001', true);
  perform ats_test.t_expect($q$select ats.fn_reserve_vendor_quota('0000000a-0000-0000-0000-000000000010','0000000a-0000-0000-0000-000000000001',99)$q$, '40001');
  r := ats_test.t_run($q$select ats.fn_reserve_vendor_quota('0000000a-0000-0000-0000-000000000010','0000000a-0000-0000-0000-000000000001',2)$q$);
  if (r->>'consumed')::int <> 2 or (r->>'limit')::int <> 2 then raise exception 'reserve %', r; end if;
  perform ats_test.t_expect($q$select ats.fn_reserve_vendor_quota('0000000a-0000-0000-0000-000000000010','0000000a-0000-0000-0000-000000000001',3)$q$, '55000');
  perform ats_test.t_admin();
  if (select consumed_count from ats.vendor_requisition_quota where id = '0000000a-0000-0000-0000-000000000040') <> 2 then raise exception 'consumed_count not 2'; end if;
end $$;
select 'PASS: reserve_vendor_quota_limit';

-- @test schedule_interview_and_replay
do $$
declare r jsonb; r2 jsonb;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  r := ats_test.t_run($q$select ats.fn_schedule_interview('0000000a-0000-0000-0000-000000000034','Round 2','VIDEO','2030-01-01 10:00+00','2030-01-01 11:00+00','UTC','https://meet.test/x',jsonb '["a"]')$q$);
  r2 := ats_test.t_run($q$select ats.fn_schedule_interview('0000000a-0000-0000-0000-000000000034',' Round 2 ','VIDEO','2030-01-01 10:00+00','2030-01-01 11:00+00','UTC','https://meet.test/x',jsonb '["a"]')$q$);
  if (r->>'replayed')::boolean or not (r2->>'replayed')::boolean or r->'entity'->>'id' <> r2->'entity'->>'id' then raise exception 'schedule replay wrong % / %', r, r2; end if;
  perform ats_test.t_expect($q$select ats.fn_schedule_interview('0000000a-0000-0000-0000-000000000034','Round 3','VIDEO','2030-01-01 10:00+00','2030-01-01 11:00+00','Mars/Olympus','https://x',jsonb '[]')$q$, '23514');
end $$;
select 'PASS: schedule_interview_and_replay';

-- @test submit_scorecard_no_stage_change_replay_immutable
do $$
declare r jsonb; r2 jsonb; before record; after record;
begin
  select current_stage, status, revision into before from ats.candidate_application where id = '0000000a-0000-0000-0000-000000000034';
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  r := ats_test.t_run($q$select ats.fn_submit_scorecard('0000000a-0000-0000-0000-000000000060','REJECT','weak depth probe answers',4,2.5,3,2)$q$);
  r2 := ats_test.t_run($q$select ats.fn_submit_scorecard('0000000a-0000-0000-0000-000000000060','REJECT','weak depth probe answers',4.0,2.50,3,2)$q$);
  if (r->>'replayed')::boolean or not (r2->>'replayed')::boolean or r->'entity'->>'id' <> r2->'entity'->>'id' then raise exception 'scorecard replay wrong % / %', r, r2; end if;
  perform ats_test.t_expect($q$select ats.fn_submit_scorecard('0000000a-0000-0000-0000-000000000060','ADVANCE','weak depth probe answers',4,2.5,3,2)$q$, '55000');
  perform ats_test.t_admin();
  select current_stage, status, revision into after from ats.candidate_application where id = '0000000a-0000-0000-0000-000000000034';
  if before is distinct from after then raise exception 'scorecard changed application: % -> %', before, after; end if;
  if (select count(*) from ats.interview_scorecard) <> 1 then raise exception 'scorecard count'; end if;
  if (select recommendation from ats.interview_scorecard) <> 'REJECT' then raise exception 'scorecard overwritten'; end if;
end $$;
select 'PASS: submit_scorecard_no_stage_change_replay_immutable';

-- @test decide_offer_accept_and_no_handoff
-- Real behaviour asserted: leaving ACCEPTED is REFUSED (55000) for every target; accepted_at stays set.
do $$
declare r jsonb; d text; a record;
begin
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  perform ats_test.t_expect($q$select ats.fn_decide_offer('0000000a-0000-0000-0000-000000000050',99,'ACCEPTED')$q$, '40001');
  r := ats_test.t_run($q$select ats.fn_decide_offer('0000000a-0000-0000-0000-000000000050',1,'ACCEPTED')$q$);
  if r->'entity'->>'status' <> 'ACCEPTED' or r->'entity'->>'accepted_at' is null then raise exception 'accept result %', r; end if;
  foreach d in array array['WITHDRAWN','DECLINED','SENT','EXPIRED','DRAFT'] loop
    perform ats_test.t_expect(format('select ats.fn_decide_offer(%L,2,%L)', '0000000a-0000-0000-0000-000000000050', d), '55000');
  end loop;
  -- approval path on the DRAFT offer (needs ATS_OFFER:APPROVE)
  -- 75_ats_commands_fixes_PROPOSED.sql: DRAFT -> APPROVED is no longer legal and a NULL creator is not approvable, so the fixture offer
  -- gets a creator (a_approver) and goes through fn_submit_offer_for_approval first.
  perform ats_test.t_admin();
  update ats.offer set created_by = 'aaaaaaaa-0000-0000-0000-000000000004' where id = '0000000a-0000-0000-0000-000000000051';
  perform ats_test.t_as('aaaaaaaa-0000-0000-0000-000000000001');
  perform ats_test.t_run($q$select ats.fn_submit_offer_for_approval('0000000a-0000-0000-0000-000000000051',1)$q$);
  r := ats_test.t_run($q$select ats.fn_decide_offer('0000000a-0000-0000-0000-000000000051',2,'APPROVED')$q$);
  if r->'entity'->>'status' <> 'APPROVED' or r->'entity'->>'approved_by' <> 'aaaaaaaa-0000-0000-0000-000000000001' then raise exception 'approve result %', r; end if;
  perform ats_test.t_admin();
  select o.status, o.accepted_at, ap.offer_accepted_at, ap.handoff_authorized_at, ap.handoff_authorized_by, ap.wfo_employee_id, ap.current_stage
    into a from ats.offer o join ats.candidate_application ap on ap.id = o.application_id where o.id = '0000000a-0000-0000-0000-000000000050';
  if a.status <> 'ACCEPTED' or a.accepted_at is null or a.offer_accepted_at is null then raise exception 'accept not persisted %', a; end if;
  if a.handoff_authorized_at is not null or a.handoff_authorized_by is not null or a.wfo_employee_id is not null then raise exception 'handoff column set %', a; end if;
  if a.current_stage <> 'OFFER' then raise exception 'stage moved on accept %', a; end if;
  if (select count(*) from wfo.wfo_employee) <> 0 then raise exception 'wfo employee created'; end if;
  if exists (select 1 from ats.candidate_application where wfo_employee_id is not null or handoff_authorized_at is not null) then raise exception 'handoff anywhere'; end if;
end $$;
select 'PASS: decide_offer_accept_and_no_handoff';
