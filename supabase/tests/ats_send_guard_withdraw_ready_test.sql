-- TEST ONLY — 99 scratch database ${DB}_g99, after ats_candidate_identity_freeze_test.sql (reuses the g1_test helpers
-- and the 92 rows: submission 'sub231' is READY and carries RTR 'rtr2', which 92's test revoked) and after
-- 99_ats_send_guard_withdraw_ready_PROPOSED.sql. One DO block per test, then `select 'PASS: <name>'`. STUB helpers.
-- Every state is reached through the REAL commands (fn_sign_rtr, fn_prepare_submission, fn_send_submission,
-- fn_revoke_rtr, fn_log_submission_event, fn_withdraw_ready_submission); nothing is set by hand.
-- Fixture rows added here (additive, as postgres):
--   candidates ...0421..0423 with applications ...0431 (opening ...0210, vendor A, quota row ...0240) and
--   ...0432, ...0433 (opening ...0310, no quota row), all at RTR_DONE.
insert into ats.candidate (id, organization_id, full_name, email_normalized)
select ('0000000a-0000-0000-0000-00000000042' || n)::uuid, 1, 'Withdraw ' || n, 'w' || n || '@a.test' from generate_series(1, 3) n;
insert into ats.candidate_application (id, organization_id, candidate_id, opening_id, current_stage) values
  ('0000000a-0000-0000-0000-000000000431', 1, '0000000a-0000-0000-0000-000000000421', '0000000a-0000-0000-0000-000000000210', 'RTR_DONE'),
  ('0000000a-0000-0000-0000-000000000432', 1, '0000000a-0000-0000-0000-000000000422', '0000000a-0000-0000-0000-000000000310', 'RTR_DONE'),
  ('0000000a-0000-0000-0000-000000000433', 1, '0000000a-0000-0000-0000-000000000423', '0000000a-0000-0000-0000-000000000310', 'RTR_DONE');

-- sign + prepare application ...043<n> through the real commands; returns the READY submission; records its RTR.
create function g1_test.ready99(n int) returns uuid language plpgsql as $$
declare u uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; r jsonb;
begin
  r := g1_test.run(u, format($q$select ats.fn_sign_rtr('0000000a-0000-0000-0000-00000000043%s','v1',repeat('a',64),'Withdraw','TYPED_NAME',repeat('b',64))$q$, n));
  insert into g1_test.ids values ('rtr43' || n, (r->'entity'->>'id')::uuid);
  r := g1_test.run(u, format($q$select ats.fn_prepare_submission('0000000a-0000-0000-0000-00000000043%s',1,'0000000a-0000-0000-0000-000000000001','0000000a-0000-0000-0000-000000000003',100,60)$q$, n));
  if r->'entity'->>'status' <> 'READY' then raise exception 'not READY: %', r; end if;
  insert into g1_test.ids values ('sub43' || n, (r->'entity'->>'id')::uuid);
  return (r->'entity'->>'id')::uuid;
end $$;
-- everything a refused call must leave untouched
create function g1_test.state99() returns text language sql as $$
  select g1_test.h('submission') || g1_test.h('vendor_requisition_quota') || g1_test.h('rtr_authorization')
         || (select count(*) from ats.submission_event)::text || '/' || (select count(*) from ats.audit_event)::text
$$;
grant execute on all functions in schema g1_test to authenticated, anon;

-- @test s99_send_after_revoke_refused_nothing_written
-- sub231 is READY with a revoked RTR: send is 55000 + hint ATS_RTR_REVOKED. No submission_event, no audit row,
-- consumed_count unchanged, status still READY. A STALE revision is still 40001 (the RTR check comes after it).
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  v_sub uuid := (select id from g1_test.ids where k = 'sub231');
  v_rev int := (select revision from ats.submission where id = v_sub);
  v_s text := g1_test.state99();
  v_q int := (select consumed_count from ats.vendor_requisition_quota where id = '0000000a-0000-0000-0000-000000000240');
  e text;
begin
  if (select (s.status, r.revoked_at is not null) from ats.submission s join ats.rtr_authorization r on r.id = s.rtr_authorization_id where s.id = v_sub)
     is distinct from ('READY'::text, true) then raise exception 'setup: sub231 is not READY with a revoked RTR'; end if;
  e := g1_test.x(u, format($q$select ats.fn_send_submission('%s',%s,'0000000a-0000-0000-0000-0000000004f0')$q$, v_sub, v_rev), '55000');
  if split_part(e, '|', 2) <> 'ATS_RTR_REVOKED' or e not like '%right-to-represent was revoked%' then raise exception 'refusal: %', e; end if;
  perform g1_test.x(u, format($q$select ats.fn_send_submission('%s',%s,'0000000a-0000-0000-0000-0000000004f0')$q$, v_sub, v_rev + 7), '40001');
  if g1_test.state99() <> v_s
     or (select status from ats.submission where id = v_sub) <> 'READY'
     or (select count(*) from ats.submission_event where submission_id = v_sub) <> 0
     or (select consumed_count from ats.vendor_requisition_quota where id = '0000000a-0000-0000-0000-000000000240') <> v_q then
    raise exception 'a refused send wrote something';
  end if;
end $$;
select 'PASS: s99_send_after_revoke_refused_nothing_written';

-- @test s99_send_unrevoked_consumes_once_replay_survives_later_revoke
-- Unrevoked RTR: SENT, quota consumed exactly once, one QUOTA_CONSUMED audit row, one SENT event. Then the RTR is
-- revoked: the same-key replay still returns replayed=true (the check comes after the replay) and writes nothing.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  v_sub uuid := g1_test.ready99(1);
  v_q int := (select consumed_count from ats.vendor_requisition_quota where id = '0000000a-0000-0000-0000-000000000240');
  r jsonb; r2 jsonb; v_s text;
begin
  r := g1_test.run(u, format($q$select ats.fn_send_submission('%s',1,'0000000a-0000-0000-0000-0000000004f1')$q$, v_sub));
  if (r->'entity'->>'status', r->>'replayed') is distinct from ('SENT', 'false') then raise exception 'send %', r; end if;
  if (select consumed_count from ats.vendor_requisition_quota where id = '0000000a-0000-0000-0000-000000000240') <> v_q + 1 then
    raise exception 'quota not consumed exactly once';
  end if;
  perform g1_test.audit1(r, 'VENDOR_QUOTA', 'QUOTA_CONSUMED', array['quota_id','submission_id','opening_id','vendor_id'], null);
  if (select count(*) from ats.submission_event where submission_id = v_sub) <> 1 then raise exception 'events'; end if;

  perform g1_test.run(u, format($q$select ats.fn_revoke_rtr('%s','revoked after send')$q$, (select id from g1_test.ids where k = 'rtr431')));
  v_s := g1_test.state99();
  r2 := g1_test.run(u, format($q$select ats.fn_send_submission('%s',1,'0000000a-0000-0000-0000-0000000004f1')$q$, v_sub));
  if r2->>'replayed' <> 'true' or r2->>'correlation_id' <> r->>'correlation_id' then raise exception 'replay %', r2; end if;
  if g1_test.state99() <> v_s then raise exception 'replay wrote something'; end if;
end $$;
select 'PASS: s99_send_unrevoked_consumes_once_replay_survives_later_revoke';

-- @test s99_withdraw_ready_ends_freeze_one_event_one_audit
-- READY freezes the candidate (93). Withdraw: WITHDRAWN, sent_at NULL, revision + 1, ONE submission_event (note =
-- trimmed reason), ONE audit row SUBMISSION/SUBMISSION_WITHDRAWN with ids + status only (reason nowhere in
-- audit_event), quota untouched. The name is then editable again. Withdrawing again: 55000; old revision: 40001.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  v_sub uuid := g1_test.ready99(2);
  ed text := $q$update ats.candidate set full_name = 'Withdraw Two Renamed' where id = '0000000a-0000-0000-0000-000000000422'$q$;
  r jsonb; a ats.audit_event; v_qh text := g1_test.h('vendor_requisition_quota');
begin
  if split_part(g1_test.x(u, ed, '55000'), '|', 2) <> 'ATS_CANDIDATE_IDENTITY_FROZEN' then raise exception 'not frozen while READY'; end if;
  r := g1_test.run(u, format($q$select ats.fn_withdraw_ready_submission('%s',1,'  Client paused the role SECRETWHY ')$q$, v_sub));
  if (r->'entity'->>'status', r->'entity'->>'sent_at', r->>'revision', r->>'replayed') is distinct from ('WITHDRAWN', null, '2', 'false')
     or not (r ? 'correlation_id') or not (r ? 'entity') then raise exception 'withdraw result %', r; end if;
  if (select (status, sent_at, revision) from ats.submission where id = v_sub) is distinct from ('WITHDRAWN'::text, null::timestamptz, 2) then
    raise exception 'row not WITHDRAWN with sent_at null';
  end if;
  if (select array_agg((from_status, to_status, actor_kind, actor_auth_user_id, note, correlation_id)::text) from ats.submission_event where submission_id = v_sub)
     is distinct from array[('READY','WITHDRAWN','RECRUITER',u,'Client paused the role SECRETWHY',(r->>'correlation_id')::uuid)::text] then
    raise exception 'submission_event rows wrong';
  end if;
  a := g1_test.audit1(r, 'SUBMISSION', 'SUBMISSION_WITHDRAWN', array['submission_id','application_id','from_status','to_status'], 'SECRETWHY');
  if a.detail is distinct from jsonb_build_object('submission_id', v_sub, 'application_id', '0000000a-0000-0000-0000-000000000432',
       'from_status', 'READY', 'to_status', 'WITHDRAWN') or a.entity_id <> v_sub or a.actor_auth_user_id <> u
     or a.detail ? 'reason' or a.detail ? 'note' then raise exception 'audit row %', a; end if;
  if exists (select 1 from ats.audit_event e where position('SECRETWHY' in to_jsonb(e)::text) > 0) then raise exception 'reason in audit_event'; end if;
  if g1_test.h('vendor_requisition_quota') <> v_qh then raise exception 'withdraw touched the quota'; end if;

  if g1_test.n(u, ed) <> 1 then raise exception 'freeze did not end after withdraw'; end if;
  perform g1_test.x(u, format($q$select ats.fn_withdraw_ready_submission('%s',2,'again')$q$, v_sub), '55000');
  perform g1_test.x(u, format($q$select ats.fn_withdraw_ready_submission('%s',1,'again')$q$, v_sub), '40001');
end $$;
select 'PASS: s99_withdraw_ready_ends_freeze_one_event_one_audit';

-- @test s99_sent_stays_frozen_and_cannot_be_withdrawn_here
-- The SENT submission of candidate ...0421: withdraw_ready 55000; after the real fn_log_submission_event to WITHDRAWN
-- the name is STILL frozen (sent_at set) and withdraw_ready is still 55000.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  v_sub uuid := (select id from g1_test.ids where k = 'sub431');
  ed text := $q$update ats.candidate set full_name = 'Withdraw One Renamed' where id = '0000000a-0000-0000-0000-000000000421'$q$;
  v_s text;
begin
  v_s := g1_test.state99();
  perform g1_test.x(u, format($q$select ats.fn_withdraw_ready_submission('%s',2,'try')$q$, v_sub), '55000');
  if g1_test.state99() <> v_s then raise exception 'refused withdraw wrote'; end if;
  perform g1_test.run(u, format($q$select ats.fn_log_submission_event('%s',2,'WITHDRAWN','CANDIDATE','candidate withdrew')$q$, v_sub));
  if (select (status, sent_at is not null) from ats.submission where id = v_sub) is distinct from ('WITHDRAWN'::text, true) then raise exception 'setup'; end if;
  if split_part(g1_test.x(u, ed, '55000'), '|', 2) <> 'ATS_CANDIDATE_IDENTITY_FROZEN' then raise exception 'sent candidate not frozen'; end if;
  perform g1_test.x(u, format($q$select ats.fn_withdraw_ready_submission('%s',3,'try')$q$, v_sub), '55000');
end $$;
select 'PASS: s99_sent_stays_frozen_and_cannot_be_withdrawn_here';

-- @test s99_withdraw_guards_validation_no_write
-- No grant 42501; candidate-only editor 42501; must-change 42501 + hint; no jwt 42501; org 2 on an org 1 id P0002;
-- unknown id P0002; stale / NULL revision 40001; blank / NULL / 501-character reason 23514. Nothing written.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  v_sub uuid := g1_test.ready99(3);
  ok text := format($q$select ats.fn_withdraw_ready_submission('%s',1,'reason')$q$, v_sub);
  v_s text := g1_test.state99(); r text;
begin
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000002', ok, '42501');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-0000000000e9', ok, '42501');
  perform g1_test.x(null, ok, '42501');
  r := g1_test.x('aaaaaaaa-0000-0000-0000-000000000003', ok, '42501');
  if split_part(r, '|', 2) <> 'must_change_password' then raise exception 'must-change hint missing: %', r; end if;
  perform g1_test.x('bbbbbbbb-0000-0000-0000-000000000001', ok, 'P0002');
  perform g1_test.x(u, $q$select ats.fn_withdraw_ready_submission('0000000a-0000-0000-0000-0000000009fe',1,'reason')$q$, 'P0002');
  perform g1_test.x(u, format($q$select ats.fn_withdraw_ready_submission('%s',2,'reason')$q$, v_sub), '40001');
  perform g1_test.x(u, format($q$select ats.fn_withdraw_ready_submission('%s',null,'reason')$q$, v_sub), '40001');
  perform g1_test.x(u, format($q$select ats.fn_withdraw_ready_submission('%s',1,'   ')$q$, v_sub), '23514');
  perform g1_test.x(u, format($q$select ats.fn_withdraw_ready_submission('%s',1,null)$q$, v_sub), '23514');
  perform g1_test.x(u, format($q$select ats.fn_withdraw_ready_submission('%s',1,repeat('x',501))$q$, v_sub), '23514');
  if g1_test.state99() <> v_s then raise exception 'a refused withdraw wrote something'; end if;
  -- exactly 500 characters is accepted
  perform g1_test.run(u, format($q$select ats.fn_withdraw_ready_submission('%s',1,repeat('x',500))$q$, v_sub));
end $$;
select 'PASS: s99_withdraw_guards_validation_no_write';

-- @test s99_no_grant_widened
-- Every ats table / column / function privilege equals the pre-99 dump except the one new function, whose ACL is
-- postgres + authenticated EXECUTE only.
do $$
declare v_diff text;
begin
  select string_agg(coalesce(a.k, b.k), ', ') into v_diff
    from g1_pre.priv() a full join g1_pre.priv99 b on a.k = b.k
   where a.acl is distinct from b.acl
     and coalesce(a.k, b.k) <> 'function ats.fn_withdraw_ready_submission(uuid,integer,text)';
  if v_diff is not null then raise exception 'privileges changed: %', v_diff; end if;
  if (select acl from g1_pre.priv() where k = 'function ats.fn_withdraw_ready_submission(uuid,integer,text)')
     <> '{postgres=X/postgres,authenticated=X/postgres} owner postgres' then
    raise exception 'new function ACL %', (select acl from g1_pre.priv() where k = 'function ats.fn_withdraw_ready_submission(uuid,integer,text)');
  end if;
end $$;
select 'PASS: s99_no_grant_widened';

-- Record every audit row so the 99 rollback test can prove the rollback deleted none.
create table g1_test.audit_snap99 as
select count(*) n, md5(string_agg(to_jsonb(e)::text, ',' order by id)) h from ats.audit_event e;
