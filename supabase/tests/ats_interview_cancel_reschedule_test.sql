-- TEST ONLY — Gate 1 scratch database, after ats_vendor_list_test.sql (reuses its g1_test helpers and users) and
-- 91_ats_interview_cancel_reschedule_PROPOSED.sql. One DO block per test, then `select 'PASS: <name>'`. STUB helpers.
-- Fixture rows added here (additive, as postgres):
--   e_iv_noupd    aaaaaaaa-0000-0000-0000-0000000000e6  org 1, ATS_INTERVIEW READ + CREATE (no UPDATE)
--   application   ...0131 org 1 (cand 021, opening 010) status REJECTED;  0000000b-...-0031 org 2
--   interviews on app 032 (ACTIVE): ...0261 SCHEDULED (cancel), ...0262 SCHEDULED (reschedule), ...0263 COMPLETED,
--                 ...0264 REQUESTED, ...0265 RESCHEDULED, ...0267 SCHEDULED (500-character reason)
--   interview on app 0131 (REJECTED): ...0266 SCHEDULED;   org 2: 0000000b-...-0261 SCHEDULED
insert into admin.test_membership values ('aaaaaaaa-0000-0000-0000-0000000000e6', 1, false);
insert into admin.test_interface_grant values
  ('aaaaaaaa-0000-0000-0000-0000000000e6', 1, 'ATS_INTERVIEW', 'READ'), ('aaaaaaaa-0000-0000-0000-0000000000e6', 1, 'ATS_INTERVIEW', 'CREATE');
insert into ats.candidate_application (id, organization_id, candidate_id, opening_id, current_stage, status) values
  ('0000000a-0000-0000-0000-000000000131', 1, '0000000a-0000-0000-0000-000000000021', '0000000a-0000-0000-0000-000000000010', 'INTERVIEW', 'REJECTED'),
  ('0000000b-0000-0000-0000-000000000031', 2, '0000000b-0000-0000-0000-000000000021', '0000000b-0000-0000-0000-000000000010', 'INTERVIEW', 'ACTIVE');
insert into ats.interview (id, organization_id, application_id, round_label, mode, starts_at, ends_at, timezone, location_or_link, status) values
  ('0000000a-0000-0000-0000-000000000261', 1, '0000000a-0000-0000-0000-000000000032', 'G1', 'VIDEO', '2027-01-10 15:00+00', '2027-01-10 16:00+00', 'America/Phoenix', 'https://meet.test/1', 'SCHEDULED'),
  ('0000000a-0000-0000-0000-000000000262', 1, '0000000a-0000-0000-0000-000000000032', 'G2', 'VIDEO', '2027-01-10 15:00+00', '2027-01-10 16:00+00', 'America/Phoenix', 'https://meet.test/2', 'SCHEDULED'),
  ('0000000a-0000-0000-0000-000000000263', 1, '0000000a-0000-0000-0000-000000000032', 'G3', 'VIDEO', '2027-01-10 15:00+00', '2027-01-10 16:00+00', 'America/Phoenix', 'x', 'COMPLETED'),
  ('0000000a-0000-0000-0000-000000000264', 1, '0000000a-0000-0000-0000-000000000032', 'G4', 'VIDEO', '2027-01-10 15:00+00', '2027-01-10 16:00+00', 'America/Phoenix', 'x', 'REQUESTED'),
  ('0000000a-0000-0000-0000-000000000265', 1, '0000000a-0000-0000-0000-000000000032', 'G5', 'VIDEO', '2027-01-10 15:00+00', '2027-01-10 16:00+00', 'America/Phoenix', 'x', 'RESCHEDULED'),
  ('0000000a-0000-0000-0000-000000000267', 1, '0000000a-0000-0000-0000-000000000032', 'G7', 'VIDEO', '2027-01-10 15:00+00', '2027-01-10 16:00+00', 'America/Phoenix', 'x', 'SCHEDULED'),
  ('0000000a-0000-0000-0000-000000000266', 1, '0000000a-0000-0000-0000-000000000131', 'G6', 'VIDEO', '2027-01-10 15:00+00', '2027-01-10 16:00+00', 'America/Phoenix', 'x', 'SCHEDULED'),
  ('0000000b-0000-0000-0000-000000000261', 2, '0000000b-0000-0000-0000-000000000031', 'GB', 'VIDEO', '2027-01-10 15:00+00', '2027-01-10 16:00+00', 'America/Phoenix', 'x', 'SCHEDULED');

create function g1_test.iv_hash() returns text language sql as $$
  select md5(string_agg(to_jsonb(i)::text, ',' order by id)) from ats.interview i
$$;
create function g1_test.app_hash() returns text language sql as $$
  select md5(string_agg(to_jsonb(a)::text, ',' order by id)) from ats.candidate_application a
$$;

-- @test i91_guards_no_write
-- No grant / READ+CREATE only -> 42501; must-change -> 42501 + hint; org 2 on an org 1 id and an unknown id -> P0002;
-- org 1 on the org 2 id -> P0002. Nothing written, no audit row.
do $$
declare
  c text[] := array[
    $q$select ats.fn_cancel_interview('0000000a-0000-0000-0000-000000000261',1,'no longer needed')$q$,
    $q$select ats.fn_reschedule_interview('0000000a-0000-0000-0000-000000000262',1,'2027-02-01 15:00+00','2027-02-01 16:00+00','UTC','room 1')$q$];
  s text; r text;
  v_iv text := g1_test.iv_hash(); v_a bigint := (select count(*) from ats.audit_event);
begin
  foreach s in array c loop
    perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000002', s, '42501');
    perform g1_test.x('aaaaaaaa-0000-0000-0000-0000000000e6', s, '42501');
    perform g1_test.x(null, s, '42501');
    r := g1_test.x('aaaaaaaa-0000-0000-0000-000000000003', s, '42501');
    if split_part(r, '|', 2) <> 'must_change_password' then raise exception 'must-change hint missing: %', r; end if;
    perform g1_test.x('bbbbbbbb-0000-0000-0000-000000000001', s, 'P0002');
    perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000001', replace(s, '0000000a-0000-0000-0000-00000000026', '0000000a-0000-0000-0000-0000000009f'), 'P0002');
  end loop;
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000001', $q$select ats.fn_cancel_interview('0000000b-0000-0000-0000-000000000261',1,'x')$q$, 'P0002');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000001',
    $q$select ats.fn_reschedule_interview('0000000b-0000-0000-0000-000000000261',1,'2027-02-01 15:00+00','2027-02-01 16:00+00','UTC','room 1')$q$, 'P0002');
  if g1_test.iv_hash() <> v_iv or (select count(*) from ats.audit_event) <> v_a then raise exception 'a refused call wrote something'; end if;
end $$;
select 'PASS: i91_guards_no_write';

-- @test i91_cancel_revision_validation_state
-- Stale or NULL revision 40001 (before validation); blank / NULL / 501-character reason 23514; COMPLETED, REQUESTED,
-- RESCHEDULED 55000. Nothing written.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  v_iv text := g1_test.iv_hash(); v_a bigint := (select count(*) from ats.audit_event);
begin
  perform g1_test.x(u, $q$select ats.fn_cancel_interview('0000000a-0000-0000-0000-000000000261',2,'r')$q$, '40001');
  perform g1_test.x(u, $q$select ats.fn_cancel_interview('0000000a-0000-0000-0000-000000000261',null,'r')$q$, '40001');
  perform g1_test.x(u, $q$select ats.fn_cancel_interview('0000000a-0000-0000-0000-000000000261',2,'')$q$, '40001');
  perform g1_test.x(u, $q$select ats.fn_cancel_interview('0000000a-0000-0000-0000-000000000261',1,'   ')$q$, '23514');
  perform g1_test.x(u, $q$select ats.fn_cancel_interview('0000000a-0000-0000-0000-000000000261',1,null)$q$, '23514');
  -- the function's own message, not the column CHECK's: the length is refused before the update
  if g1_test.x(u, $q$select ats.fn_cancel_interview('0000000a-0000-0000-0000-000000000261',1,repeat('x',501))$q$, '23514')
     not like '%500 characters or fewer%' then raise exception 'length not refused by the function'; end if;
  perform g1_test.x(u, $q$select ats.fn_cancel_interview('0000000a-0000-0000-0000-000000000263',1,'r')$q$, '55000');
  perform g1_test.x(u, $q$select ats.fn_cancel_interview('0000000a-0000-0000-0000-000000000264',1,'r')$q$, '55000');
  perform g1_test.x(u, $q$select ats.fn_cancel_interview('0000000a-0000-0000-0000-000000000265',1,'r')$q$, '55000');
  if g1_test.iv_hash() <> v_iv or (select count(*) from ats.audit_event) <> v_a then raise exception 'a refused cancel wrote something'; end if;
end $$;
select 'PASS: i91_cancel_revision_validation_state';

-- @test i91_cancel_happy_one_audit_reason_in_column_only
-- SCHEDULED -> CANCELLED, revision + 1, trimmed reason in cancel_reason, ONE audit row with ids + status only (the
-- reason text is nowhere in it). The application is untouched. A second cancel: old revision 40001, new revision
-- 55000, no second audit row. A 500-character reason is accepted (padded input is trimmed first). An interview of a
-- REJECTED application can be cancelled.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  r jsonb; a ats.audit_event; v_apps text := g1_test.app_hash(); v_n bigint;
begin
  r := g1_test.run(u, $q$select ats.fn_cancel_interview('0000000a-0000-0000-0000-000000000261',1,'  Candidate asked to move it SECRETREASON  ')$q$);
  if (r->'entity'->>'status', r->>'revision', r->'entity'->>'cancel_reason', r->>'replayed')
     is distinct from ('CANCELLED', '2', 'Candidate asked to move it SECRETREASON', 'false') then raise exception 'cancel result %', r; end if;
  if (select (status, revision, cancel_reason) from ats.interview where id = '0000000a-0000-0000-0000-000000000261')
     is distinct from ('CANCELLED'::text, 2, 'Candidate asked to move it SECRETREASON'::text) then raise exception 'row not cancelled'; end if;
  a := g1_test.audit1(r, 'INTERVIEW', 'INTERVIEW_CANCELLED', array['interview_id','application_id','from_status','to_status'], 'SECRETREASON');
  if a.detail is distinct from jsonb_build_object('interview_id', '0000000a-0000-0000-0000-000000000261', 'application_id',
       '0000000a-0000-0000-0000-000000000032', 'from_status', 'SCHEDULED', 'to_status', 'CANCELLED')
     or a.entity_id <> '0000000a-0000-0000-0000-000000000261' or a.actor_auth_user_id <> u then raise exception 'audit row %', a; end if;
  if g1_test.app_hash() <> v_apps then raise exception 'cancel changed an application'; end if;

  v_n := (select count(*) from ats.audit_event);
  perform g1_test.x(u, $q$select ats.fn_cancel_interview('0000000a-0000-0000-0000-000000000261',1,'again')$q$, '40001');
  perform g1_test.x(u, $q$select ats.fn_cancel_interview('0000000a-0000-0000-0000-000000000261',2,'again')$q$, '55000');
  perform g1_test.x(u, $q$select ats.fn_reschedule_interview('0000000a-0000-0000-0000-000000000261',2,'2027-02-01 15:00+00','2027-02-01 16:00+00','UTC','room 1')$q$, '55000');
  if (select count(*) from ats.audit_event) <> v_n then raise exception 'refused second cancel wrote an audit row'; end if;
  if (select cancel_reason from ats.interview where id = '0000000a-0000-0000-0000-000000000261') <> 'Candidate asked to move it SECRETREASON' then
    raise exception 'reason overwritten';
  end if;

  r := g1_test.run(u, $q$select ats.fn_cancel_interview('0000000a-0000-0000-0000-000000000267',1,' ' || repeat('y',500) || ' ')$q$);
  if char_length(r->'entity'->>'cancel_reason') <> 500 then raise exception '500-character reason not stored whole'; end if;
  r := g1_test.run(u, $q$select ats.fn_cancel_interview('0000000a-0000-0000-0000-000000000266',1,'application was rejected')$q$);
  if r->'entity'->>'status' <> 'CANCELLED' then raise exception 'rejected-application interview not cancelled'; end if;
  -- the column CHECK itself (not only the function) refuses more than 500 characters
  begin
    update ats.interview set cancel_reason = repeat('z', 501) where id = '0000000a-0000-0000-0000-000000000267';
    raise exception 'length CHECK missing';
  exception when check_violation then null;
  end;
end $$;
select 'PASS: i91_cancel_happy_one_audit_reason_in_column_only';

-- @test i91_reschedule_revision_validation_state
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  v_iv text := g1_test.iv_hash(); v_a bigint := (select count(*) from ats.audit_event);
  f text := $q$select ats.fn_reschedule_interview('%s',%s,%s,%s,%s,%s)$q$;
  i2 text := '0000000a-0000-0000-0000-000000000262';
begin
  perform g1_test.x(u, format(f, i2, 2, $v$'2027-02-01 15:00+00'$v$, $v$'2027-02-01 16:00+00'$v$, $v$'UTC'$v$, $v$'room'$v$), '40001');
  perform g1_test.x(u, format(f, i2, 'null', $v$'2027-02-01 15:00+00'$v$, $v$'2027-02-01 16:00+00'$v$, $v$'UTC'$v$, $v$'room'$v$), '40001');
  perform g1_test.x(u, format(f, i2, 1, $v$'2027-02-01 16:00+00'$v$, $v$'2027-02-01 16:00+00'$v$, $v$'UTC'$v$, $v$'room'$v$), '23514');  -- ends = starts
  if g1_test.x(u, format(f, i2, 1, $v$'2027-02-01 17:00+00'$v$, $v$'2027-02-01 16:00+00'$v$, $v$'UTC'$v$, $v$'room'$v$), '23514')  -- ends < starts
     not like '%must end after it starts%' then raise exception 'ends < starts not refused by the function'; end if;
  perform g1_test.x(u, format(f, i2, 1, 'null', $v$'2027-02-01 16:00+00'$v$, $v$'UTC'$v$, $v$'room'$v$), '23514');
  perform g1_test.x(u, format(f, i2, 1, $v$'2027-02-01 15:00+00'$v$, 'null', $v$'UTC'$v$, $v$'room'$v$), '23514');
  perform g1_test.x(u, format(f, i2, 1, $v$'2027-02-01 15:00+00'$v$, $v$'2027-02-01 16:00+00'$v$, 'null', $v$'room'$v$), '23514');
  perform g1_test.x(u, format(f, i2, 1, $v$'2027-02-01 15:00+00'$v$, $v$'2027-02-01 16:00+00'$v$, $v$'Mars/Olympus'$v$, $v$'room'$v$), '23514');
  perform g1_test.x(u, format(f, i2, 1, $v$'2027-02-01 15:00+00'$v$, $v$'2027-02-01 16:00+00'$v$, $v$'UTC'$v$, $v$'  '$v$), '23514');
  perform g1_test.x(u, format(f, i2, 1, $v$'2027-02-01 15:00+00'$v$, $v$'2027-02-01 16:00+00'$v$, $v$'UTC'$v$, 'null'), '23514');
  -- not SCHEDULED: COMPLETED, REQUESTED, RESCHEDULED
  perform g1_test.x(u, format(f, '0000000a-0000-0000-0000-000000000263', 1, $v$'2027-02-01 15:00+00'$v$, $v$'2027-02-01 16:00+00'$v$, $v$'UTC'$v$, $v$'room'$v$), '55000');
  perform g1_test.x(u, format(f, '0000000a-0000-0000-0000-000000000264', 1, $v$'2027-02-01 15:00+00'$v$, $v$'2027-02-01 16:00+00'$v$, $v$'UTC'$v$, $v$'room'$v$), '55000');
  perform g1_test.x(u, format(f, '0000000a-0000-0000-0000-000000000265', 1, $v$'2027-02-01 15:00+00'$v$, $v$'2027-02-01 16:00+00'$v$, $v$'UTC'$v$, $v$'room'$v$), '55000');
  if g1_test.iv_hash() <> v_iv or (select count(*) from ats.audit_event) <> v_a then raise exception 'a refused reschedule wrote something'; end if;
end $$;
select 'PASS: i91_reschedule_revision_validation_state';

-- @test i91_reschedule_happy_replay_and_inactive_application
-- New times/zone/location, status stays SCHEDULED, revision + 1, ONE audit row (ids + status only: no time, zone or
-- link). The same values again with the new revision = replay (no write, no audit row). round_label, mode and
-- panel_json are untouched. An application put ON_HOLD refuses a reschedule (55000).
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  r jsonb; a ats.audit_event; v_n bigint; v_apps text := g1_test.app_hash(); v_h text;
  c text := $q$select ats.fn_reschedule_interview('0000000a-0000-0000-0000-000000000262',%s,'2027-03-05 18:00+00','2027-03-05 19:30+00','America/New_York','  https://meet.test/SECRETLINK ')$q$;
begin
  r := g1_test.run(u, format(c, 1));
  if (r->'entity'->>'status', r->>'revision', r->>'replayed', r->'entity'->>'timezone', r->'entity'->>'location_or_link',
      r->'entity'->>'round_label', r->'entity'->>'mode', r->'entity'->>'panel_json', r->'entity'->>'cancel_reason')
     is distinct from ('SCHEDULED', '2', 'false', 'America/New_York', 'https://meet.test/SECRETLINK', 'G2', 'VIDEO', '[]', null) then
    raise exception 'reschedule result %', r;
  end if;
  if (select (starts_at, ends_at, revision) from ats.interview where id = '0000000a-0000-0000-0000-000000000262')
     is distinct from ('2027-03-05 18:00+00'::timestamptz, '2027-03-05 19:30+00'::timestamptz, 2) then raise exception 'row not rescheduled'; end if;
  a := g1_test.audit1(r, 'INTERVIEW', 'INTERVIEW_RESCHEDULED', array['interview_id','application_id','from_status','to_status'], 'SECRETLINK');
  if a.detail is distinct from jsonb_build_object('interview_id', '0000000a-0000-0000-0000-000000000262', 'application_id',
       '0000000a-0000-0000-0000-000000000032', 'from_status', 'SCHEDULED', 'to_status', 'SCHEDULED')
     or a.detail::text ~ '2027|New_York' then raise exception 'audit row %', a; end if;
  if g1_test.app_hash() <> v_apps then raise exception 'reschedule changed an application'; end if;

  v_n := (select count(*) from ats.audit_event); v_h := g1_test.iv_hash();
  r := g1_test.run(u, format(c, 2));
  if (r->>'replayed', r->>'revision') is distinct from ('true', '2') then raise exception 'replay result %', r; end if;
  if (select count(*) from ats.audit_event where correlation_id = (r->>'correlation_id')::uuid) <> 0
     or (select count(*) from ats.audit_event) <> v_n or g1_test.iv_hash() <> v_h then raise exception 'replay wrote something'; end if;
  perform g1_test.x(u, format(c, 1), '40001');

  update ats.candidate_application set status = 'ON_HOLD' where id = '0000000a-0000-0000-0000-000000000032';
  perform g1_test.x(u, $q$select ats.fn_reschedule_interview('0000000a-0000-0000-0000-000000000262',2,'2027-04-01 15:00+00','2027-04-01 16:00+00','UTC','room 9')$q$, '55000');
  update ats.candidate_application set status = 'ACTIVE' where id = '0000000a-0000-0000-0000-000000000032';
  if (select count(*) from ats.audit_event) <> v_n or g1_test.iv_hash() <> v_h then raise exception 'refused reschedule wrote something'; end if;
end $$;
select 'PASS: i91_reschedule_happy_replay_and_inactive_application';

-- @test i91_cancel_reason_readable_under_existing_grants
-- No grant was added: the core table-level SELECT + policies already cover the new column. An ATS_INTERVIEW reader
-- selects cancel_reason; users without an interview-read interface (no grants; ATS_VENDOR READ only) get no rows;
-- org 2 gets no org 1 row; must-change-password gets no rows; nobody can write the column directly (42501).
do $$
declare
  q text := $q$select to_jsonb(array_agg(cancel_reason)) from ats.interview where id = '0000000a-0000-0000-0000-000000000261'$q$;
begin
  if g1_test.run('aaaaaaaa-0000-0000-0000-0000000000e6', q) is distinct from '["Candidate asked to move it SECRETREASON"]'::jsonb then
    raise exception 'ATS_INTERVIEW reader cannot read cancel_reason: %', g1_test.run('aaaaaaaa-0000-0000-0000-0000000000e6', q);
  end if;
  if g1_test.run('aaaaaaaa-0000-0000-0000-000000000002', q) is not null then raise exception 'unprivileged user read it'; end if;
  if g1_test.run('aaaaaaaa-0000-0000-0000-0000000000e1', q) is not null then raise exception 'ATS_VENDOR-only user read it'; end if;
  if g1_test.run('bbbbbbbb-0000-0000-0000-000000000001', q) is not null then raise exception 'org 2 read it'; end if;
  if g1_test.run('aaaaaaaa-0000-0000-0000-000000000003', q) is not null then raise exception 'must-change user read it'; end if;
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000001',
    $q$update ats.interview set cancel_reason = 'direct' where id = '0000000a-0000-0000-0000-000000000261'$q$, '42501');
end $$;
select 'PASS: i91_cancel_reason_readable_under_existing_grants';
