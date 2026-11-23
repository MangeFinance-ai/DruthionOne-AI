-- TEST ONLY — Gate 1 scratch database, after ats_interview_cancel_reschedule_test.sql (reuses the g1_test helpers)
-- and 92_ats_rtr_revoke_quota_release_PROPOSED.sql. One DO block per test, then `select 'PASS: <name>'`. STUB helpers.
-- The two-session race on fn_release_quota is NOT here (one psql session cannot race itself): see
-- tests/concurrency/run_release_quota.sh, run by run_all.sh.
-- Fixture rows added here (additive, as postgres):
--   e_pipeline    aaaaaaaa-0000-0000-0000-0000000000e7  org 1, ATS_PIPELINE UPDATE only  (may revoke, may not release)
--   e_vendor_upd  aaaaaaaa-0000-0000-0000-0000000000e8  org 1, ATS_VENDOR UPDATE only    (may release, may not revoke)
--   opening ...0210 (vendor A), quota ...0240 limit 5 consumed 3; org 2 quota 0000000b-...-0240 limit 2 consumed 2
--   candidate ...0221, application ...0231 at RTR_DONE; RTR v1 signed through the real fn_sign_rtr (id in g1_test.ids)
--   org 2 RTR 0000000b-...-0280 on application 0000000b-...-0031
insert into admin.test_membership values ('aaaaaaaa-0000-0000-0000-0000000000e7', 1, false), ('aaaaaaaa-0000-0000-0000-0000000000e8', 1, false);
insert into admin.test_interface_grant values
  ('aaaaaaaa-0000-0000-0000-0000000000e7', 1, 'ATS_PIPELINE', 'UPDATE'), ('aaaaaaaa-0000-0000-0000-0000000000e8', 1, 'ATS_VENDOR', 'UPDATE');
insert into ats.job_opening (id, organization_id, title, client_name, vendor_id, status)
values ('0000000a-0000-0000-0000-000000000210', 1, 'G1 Opening', 'Client G', '0000000a-0000-0000-0000-000000000001', 'OPEN');
insert into ats.vendor_requisition_quota (id, organization_id, opening_id, vendor_id, quota_limit, consumed_count) values
  ('0000000a-0000-0000-0000-000000000240', 1, '0000000a-0000-0000-0000-000000000210', '0000000a-0000-0000-0000-000000000001', 5, 3),
  ('0000000b-0000-0000-0000-000000000240', 2, '0000000b-0000-0000-0000-000000000010', '0000000b-0000-0000-0000-000000000001', 2, 2);
insert into ats.candidate (id, organization_id, full_name, email_normalized)
values ('0000000a-0000-0000-0000-000000000221', 1, 'Rtr Cand', 'rtr@a.test');
insert into ats.candidate_application (id, organization_id, candidate_id, opening_id, current_stage)
values ('0000000a-0000-0000-0000-000000000231', 1, '0000000a-0000-0000-0000-000000000221', '0000000a-0000-0000-0000-000000000210', 'RTR_DONE');
insert into ats.rtr_authorization (id, organization_id, application_id, consent_version, consent_text_sha256, signer_legal_name,
                                   signature_method, signed_at, evidence_sha256, correlation_id, recorded_by)
values ('0000000b-0000-0000-0000-000000000280', 2, '0000000b-0000-0000-0000-000000000031', 'v1', repeat('a', 64), 'B Cand', 'TYPED_NAME', now(),
        repeat('b', 64), gen_random_uuid(), 'bbbbbbbb-0000-0000-0000-000000000001');
create table g1_test.ids (k text primary key, id uuid not null);
insert into g1_test.ids
select 'rtr1', (g1_test.run('aaaaaaaa-0000-0000-0000-000000000001',
  $q$select ats.fn_sign_rtr('0000000a-0000-0000-0000-000000000231','v1',repeat('a',64),'Rtr Cand','TYPED_NAME',repeat('b',64))$q$)->'entity'->>'id')::uuid;

create function g1_test.h(p_tbl text) returns text language plpgsql as $$
declare r text;
begin
  execute format('select md5(coalesce(string_agg(to_jsonb(t)::text, '','' order by id), '''')) from ats.%I t', p_tbl) into r;
  return r;
end $$;

-- @test r92_guards_no_write
-- Each command needs ITS interface: the pipeline-only user cannot release, the vendor-only user cannot revoke.
-- No grant 42501; must-change 42501 + hint; no jwt 42501; other org / unknown id P0002. Nothing written.
do $$
declare
  v_rtr uuid := (select id from g1_test.ids where k = 'rtr1');
  rv text := format($q$select ats.fn_revoke_rtr('%s','consent withdrawn')$q$, v_rtr);
  rl text := $q$select ats.fn_release_quota('0000000a-0000-0000-0000-000000000210','0000000a-0000-0000-0000-000000000001',1,'vendor gave a slot back')$q$;
  s text; r text;
  v_h text := g1_test.h('rtr_authorization') || g1_test.h('vendor_requisition_quota'); v_a bigint := (select count(*) from ats.audit_event);
begin
  foreach s in array array[rv, rl] loop
    perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000002', s, '42501');
    perform g1_test.x(null, s, '42501');
    r := g1_test.x('aaaaaaaa-0000-0000-0000-000000000003', s, '42501');
    if split_part(r, '|', 2) <> 'must_change_password' then raise exception 'must-change hint missing: %', r; end if;
    perform g1_test.x('bbbbbbbb-0000-0000-0000-000000000001', s, 'P0002');
  end loop;
  perform g1_test.x('aaaaaaaa-0000-0000-0000-0000000000e8', rv, '42501');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-0000000000e7', rl, '42501');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-0000000000e1', rl, '42501');   -- ATS_VENDOR READ is not UPDATE
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000001', $q$select ats.fn_revoke_rtr('0000000b-0000-0000-0000-000000000280','x')$q$, 'P0002');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000001', $q$select ats.fn_revoke_rtr('0000000a-0000-0000-0000-0000000009ff','x')$q$, 'P0002');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000001',
    $q$select ats.fn_release_quota('0000000b-0000-0000-0000-000000000010','0000000b-0000-0000-0000-000000000001',1,'x')$q$, 'P0002');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000001',
    $q$select ats.fn_release_quota('0000000a-0000-0000-0000-000000000210','0000000b-0000-0000-0000-000000000001',1,'x')$q$, 'P0002');
  if g1_test.h('rtr_authorization') || g1_test.h('vendor_requisition_quota') <> v_h or (select count(*) from ats.audit_event) <> v_a then
    raise exception 'a refused call wrote something';
  end if;
end $$;
select 'PASS: r92_guards_no_write';

-- @test r92_revoke_reason_required_then_one_audit_then_replay
-- Blank/NULL reason 23514. Revoke: revoked_at set, trimmed reason in revoked_reason, ONE audit row with ids + state
-- only (reason text nowhere in it). Second call (any reason) = replay: same row, first reason kept, no audit row.
-- No submission is touched.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-0000000000e7';
  v_rtr uuid := (select id from g1_test.ids where k = 'rtr1');
  r jsonb; a ats.audit_event; v_n bigint; v_row text; v_subs text := g1_test.h('submission');
begin
  perform g1_test.x(u, format($q$select ats.fn_revoke_rtr('%s','  ')$q$, v_rtr), '23514');
  perform g1_test.x(u, format($q$select ats.fn_revoke_rtr('%s',null)$q$, v_rtr), '23514');
  if (select revoked_at from ats.rtr_authorization where id = v_rtr) is not null then raise exception 'refused revoke wrote'; end if;

  r := g1_test.run(u, format($q$select ats.fn_revoke_rtr('%s','  Candidate withdrew consent SECRETREASON ')$q$, v_rtr));
  if (r->>'replayed', r->'entity'->>'revoked_reason') is distinct from ('false', 'Candidate withdrew consent SECRETREASON')
     or r->'entity'->>'revoked_at' is null then raise exception 'revoke result %', r; end if;
  a := g1_test.audit1(r, 'RTR_AUTHORIZATION', 'RTR_REVOKED', array['rtr_authorization_id','application_id','from_state','to_state'], 'SECRETREASON');
  if a.detail is distinct from jsonb_build_object('rtr_authorization_id', v_rtr, 'application_id', '0000000a-0000-0000-0000-000000000231',
       'from_state', 'ACTIVE', 'to_state', 'REVOKED') or a.entity_id <> v_rtr or a.actor_auth_user_id <> u then raise exception 'audit row %', a; end if;

  v_n := (select count(*) from ats.audit_event);
  v_row := (select to_jsonb(t)::text from ats.rtr_authorization t where id = v_rtr);
  r := g1_test.run(u, format($q$select ats.fn_revoke_rtr('%s','a different reason')$q$, v_rtr));
  if r->>'replayed' <> 'true' or r->'entity'->>'revoked_reason' <> 'Candidate withdrew consent SECRETREASON' then raise exception 'replay result %', r; end if;
  if (select count(*) from ats.audit_event) <> v_n or (select count(*) from ats.audit_event where correlation_id = (r->>'correlation_id')::uuid) <> 0
     or (select to_jsonb(t)::text from ats.rtr_authorization t where id = v_rtr) <> v_row then raise exception 'replay wrote something'; end if;
  perform g1_test.x(u, format($q$select ats.fn_revoke_rtr('%s','')$q$, v_rtr), '23514');
  if g1_test.h('submission') <> v_subs then raise exception 'revoke touched a submission'; end if;
end $$;
select 'PASS: r92_revoke_reason_required_then_one_audit_then_replay';

-- @test r92_revoked_rtr_never_used_by_new_submission
-- 73's fn_prepare_submission (NOT replaced by 92) refuses the application whose only RTR is revoked (55000). With a
-- second, unrevoked RTR the same call succeeds and carries THAT RTR -- so it was the revoke that blocked it.
-- Revoking the second RTR afterwards leaves the existing submission exactly as it was.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  v_rtr1 uuid := (select id from g1_test.ids where k = 'rtr1');
  v_rtr2 uuid; r jsonb; v_subs text;
  p text := $q$select ats.fn_prepare_submission('0000000a-0000-0000-0000-000000000231',1,'0000000a-0000-0000-0000-000000000001','0000000a-0000-0000-0000-000000000003',100,60)$q$;
  e text;
begin
  e := g1_test.x(u, p, '55000');
  if e not like '%right-to-represent%' then raise exception 'refused for another reason: %', e; end if;
  if exists (select 1 from ats.submission where application_id = '0000000a-0000-0000-0000-000000000231') then raise exception 'submission created'; end if;

  v_rtr2 := (g1_test.run(u, $q$select ats.fn_sign_rtr('0000000a-0000-0000-0000-000000000231','v2',repeat('a',64),'Rtr Cand','TYPED_NAME',repeat('c',64))$q$)->'entity'->>'id')::uuid;
  insert into g1_test.ids values ('rtr2', v_rtr2);
  r := g1_test.run(u, p);
  if (r->'entity'->>'status', (r->'entity'->>'rtr_authorization_id')::uuid) is distinct from ('READY', v_rtr2) then raise exception 'prepare result %', r; end if;
  if (r->'entity'->>'rtr_authorization_id')::uuid = v_rtr1 then raise exception 'revoked RTR used'; end if;
  insert into g1_test.ids values ('sub231', (r->'entity'->>'id')::uuid);

  v_subs := g1_test.h('submission');
  r := g1_test.run(u, format($q$select ats.fn_revoke_rtr('%s','revoked after prepare')$q$, v_rtr2));
  if r->>'replayed' <> 'false' then raise exception 'second revoke %', r; end if;
  if g1_test.h('submission') <> v_subs then raise exception 'revoke changed an existing submission'; end if;
end $$;
select 'PASS: r92_revoked_rtr_never_used_by_new_submission';

-- @test r92_release_validation_and_over_release
-- count 0 / negative / NULL 23514; blank / NULL reason 23514; count > consumed_count (4 > 3) 55000, not clamped.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-0000000000e8';
  f text := $q$select ats.fn_release_quota('0000000a-0000-0000-0000-000000000210','0000000a-0000-0000-0000-000000000001',%s,%s)$q$;
  v_h text := g1_test.h('vendor_requisition_quota'); v_a bigint := (select count(*) from ats.audit_event); e text;
begin
  perform g1_test.x(u, format(f, 0, $v$'r'$v$), '23514');
  perform g1_test.x(u, format(f, -1, $v$'r'$v$), '23514');
  perform g1_test.x(u, format(f, 'null', $v$'r'$v$), '23514');
  perform g1_test.x(u, format(f, 1, $v$'  '$v$), '23514');
  perform g1_test.x(u, format(f, 1, 'null'), '23514');
  e := g1_test.x(u, format(f, 4, $v$'r'$v$), '55000');
  if e not like '%Cannot release 4 when only 3%' then raise exception 'over-release message: %', e; end if;
  if g1_test.h('vendor_requisition_quota') <> v_h or (select count(*) from ats.audit_event) <> v_a then raise exception 'a refused release wrote something'; end if;
end $$;
select 'PASS: r92_release_validation_and_over_release';

-- @test r92_release_happy_one_audit_counts_only
-- 3 -> 1 (count 2): revision + 1, quota_limit unchanged, ONE audit row (ids + from/to/count, no reason text).
-- Then 1 -> 0, then one more is refused (55000) and the count stays 0. Org 2's quota is untouched.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-0000000000e8';
  f text := $q$select ats.fn_release_quota('0000000a-0000-0000-0000-000000000210','0000000a-0000-0000-0000-000000000001',%s,%s)$q$;
  r jsonb; a ats.audit_event; v_n bigint;
  v_b text := (select to_jsonb(t)::text from ats.vendor_requisition_quota t where id = '0000000b-0000-0000-0000-000000000240');
begin
  r := g1_test.run(u, format(f, 2, $v$'  Vendor returned two slots SECRETREASON '$v$));
  if (r->>'consumed', r->>'limit', r->>'revision', r->>'replayed') is distinct from ('1', '5', '2', 'false') then raise exception 'release result %', r; end if;
  if (select (consumed_count, quota_limit, revision) from ats.vendor_requisition_quota where id = '0000000a-0000-0000-0000-000000000240')
     is distinct from (1, 5, 2) then raise exception 'quota row wrong'; end if;
  a := g1_test.audit1(r, 'VENDOR_QUOTA', 'QUOTA_RELEASED',
         array['quota_id','opening_id','vendor_id','from_consumed_count','to_consumed_count','count'], 'SECRETREASON');
  if a.detail is distinct from jsonb_build_object('quota_id', '0000000a-0000-0000-0000-000000000240', 'opening_id', '0000000a-0000-0000-0000-000000000210',
       'vendor_id', '0000000a-0000-0000-0000-000000000001', 'from_consumed_count', 3, 'to_consumed_count', 1, 'count', 2)
     or a.entity_id <> '0000000a-0000-0000-0000-000000000240' or a.actor_auth_user_id <> u then raise exception 'audit row %', a; end if;

  r := g1_test.run(u, format(f, 1, $v$'last one'$v$));
  if r->>'consumed' <> '0' then raise exception 'second release %', r; end if;
  v_n := (select count(*) from ats.audit_event);
  perform g1_test.x(u, format(f, 1, $v$'nothing left'$v$), '55000');
  if (select consumed_count from ats.vendor_requisition_quota where id = '0000000a-0000-0000-0000-000000000240') <> 0
     or (select count(*) from ats.audit_event) <> v_n then raise exception 'refused release wrote something'; end if;
  if (select to_jsonb(t)::text from ats.vendor_requisition_quota t where id = '0000000b-0000-0000-0000-000000000240') <> v_b then
    raise exception 'org 2 quota changed';
  end if;
end $$;
select 'PASS: r92_release_happy_one_audit_counts_only';
