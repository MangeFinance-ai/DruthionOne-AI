-- TEST ONLY — 94 scratch database ${DB}_g2, after 99's test (reuses the g1_test helpers, users and fixtures) and after
-- 94_ats_interview_panel_PROPOSED.sql. One DO block per test, then `select 'PASS: <name>'`. STUB helpers.
-- Users: aaaaaaaa-...-0001 recruiter (all grants), -0004 approver (all grants), -0002 no grants, -0003 must-change,
--        -00e6 ATS_INTERVIEW READ+CREATE only (from the 91 test), bbbbbbbb-...-0001 org 2.
-- Fixture rows added here (additive, as postgres), all on application ...032 (ACTIVE, org 1) unless noted:
--   interviews ...0271 (set-panel happy path), ...0272 (scorecard, no panel), ...0273 (scorecard, panel {0001}),
--   ...0274 (panel set then cleared), ...0275 (COMPLETED), ...0276 (CANCELLED), ...0277 (replay-before-panel); org 2: 0000000b-...-0271.
insert into ats.interview (id, organization_id, application_id, round_label, mode, starts_at, ends_at, timezone, location_or_link, status) values
  ('0000000a-0000-0000-0000-000000000271', 1, '0000000a-0000-0000-0000-000000000032', 'P1', 'VIDEO', '2027-03-10 15:00+00', '2027-03-10 16:00+00', 'UTC', 'x', 'SCHEDULED'),
  ('0000000a-0000-0000-0000-000000000272', 1, '0000000a-0000-0000-0000-000000000032', 'P2', 'VIDEO', '2027-03-10 15:00+00', '2027-03-10 16:00+00', 'UTC', 'x', 'SCHEDULED'),
  ('0000000a-0000-0000-0000-000000000273', 1, '0000000a-0000-0000-0000-000000000032', 'P3', 'VIDEO', '2027-03-10 15:00+00', '2027-03-10 16:00+00', 'UTC', 'x', 'SCHEDULED'),
  ('0000000a-0000-0000-0000-000000000274', 1, '0000000a-0000-0000-0000-000000000032', 'P4', 'VIDEO', '2027-03-10 15:00+00', '2027-03-10 16:00+00', 'UTC', 'x', 'SCHEDULED'),
  ('0000000a-0000-0000-0000-000000000275', 1, '0000000a-0000-0000-0000-000000000032', 'P5', 'VIDEO', '2027-03-10 15:00+00', '2027-03-10 16:00+00', 'UTC', 'x', 'COMPLETED'),
  ('0000000a-0000-0000-0000-000000000276', 1, '0000000a-0000-0000-0000-000000000032', 'P6', 'VIDEO', '2027-03-10 15:00+00', '2027-03-10 16:00+00', 'UTC', 'x', 'CANCELLED'),
  ('0000000a-0000-0000-0000-000000000277', 1, '0000000a-0000-0000-0000-000000000032', 'P7', 'VIDEO', '2027-03-10 15:00+00', '2027-03-10 16:00+00', 'UTC', 'x', 'SCHEDULED'),
  ('0000000b-0000-0000-0000-000000000271', 2, '0000000b-0000-0000-0000-000000000031', 'PB', 'VIDEO', '2027-03-10 15:00+00', '2027-03-10 16:00+00', 'UTC', 'x', 'SCHEDULED');

create function g1_test.panel_state() returns text language sql as $$
  select md5(coalesce((select string_agg(to_jsonb(p)::text, ',' order by interview_id, auth_user_id) from ats.interview_panelist p), ''))
      || md5((select string_agg(to_jsonb(i)::text, ',' order by id) from ats.interview i))
      || (select count(*) from ats.audit_event)::text || '/' || (select count(*) from ats.interview_scorecard)::text
$$;
create function g1_test.sc(p_uid uuid, p_iv uuid, p_evidence text) returns jsonb language plpgsql as $$
begin
  return g1_test.run(p_uid, format($q$select ats.fn_submit_scorecard('%s','ADVANCE',%L,4,4,4,4)$q$, p_iv, p_evidence));
end $$;
grant execute on all functions in schema g1_test to authenticated, anon;

-- @test p94_guards_no_write
-- No grant / READ+CREATE only -> 42501; must-change -> 42501 + hint; no jwt -> 42501; org 2 on an org 1 id and an unknown id
-- -> P0002; org 1 on the org 2 id -> P0002. Nothing written, no audit row.
do $$
declare
  s text := $q$select ats.fn_set_interview_panel('0000000a-0000-0000-0000-000000000271',1,array['aaaaaaaa-0000-0000-0000-000000000001']::uuid[])$q$;
  r text; v text := g1_test.panel_state();
begin
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000002', s, '42501');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-0000000000e6', s, '42501');
  perform g1_test.x(null, s, '42501');
  r := g1_test.x('aaaaaaaa-0000-0000-0000-000000000003', s, '42501');
  if split_part(r, '|', 2) <> 'must_change_password' then raise exception 'must-change hint missing: %', r; end if;
  perform g1_test.x('bbbbbbbb-0000-0000-0000-000000000001', s, 'P0002');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000001', replace(s, '000000000271', '00000000099f'), 'P0002');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000001', replace(replace(s, '0000000a-0000-0000-0000-000000000271', '0000000b-0000-0000-0000-000000000271'), ',1,', ',1,'), 'P0002');
  if g1_test.panel_state() <> v then raise exception 'a refused call wrote something'; end if;
end $$;
select 'PASS: p94_guards_no_write';

-- @test p94_validation_and_state_no_write
-- Stale or NULL revision 40001 (before validation); NULL array, NULL element, 21 distinct people 23514; COMPLETED and
-- CANCELLED interviews 55000. Nothing written.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  v text := g1_test.panel_state();
  many text := (select string_agg(format('''bbbbbbbb-0000-0000-0000-0000000001%s''', lpad(n::text, 2, '0')), ',') from generate_series(1, 21) n);
begin
  perform g1_test.x(u, $q$select ats.fn_set_interview_panel('0000000a-0000-0000-0000-000000000271',9,array[]::uuid[])$q$, '40001');
  perform g1_test.x(u, $q$select ats.fn_set_interview_panel('0000000a-0000-0000-0000-000000000271',null,array[]::uuid[])$q$, '40001');
  perform g1_test.x(u, $q$select ats.fn_set_interview_panel('0000000a-0000-0000-0000-000000000271',9,null)$q$, '40001');
  perform g1_test.x(u, $q$select ats.fn_set_interview_panel('0000000a-0000-0000-0000-000000000271',1,null)$q$, '23514');
  perform g1_test.x(u, $q$select ats.fn_set_interview_panel('0000000a-0000-0000-0000-000000000271',1,array[null,'aaaaaaaa-0000-0000-0000-000000000001']::uuid[])$q$, '23514');
  perform g1_test.x(u, format('select ats.fn_set_interview_panel(%L,1,array[%s]::uuid[])', '0000000a-0000-0000-0000-000000000271', many), '23514');
  perform g1_test.x(u, $q$select ats.fn_set_interview_panel('0000000a-0000-0000-0000-000000000275',1,array[]::uuid[])$q$, '55000');
  perform g1_test.x(u, $q$select ats.fn_set_interview_panel('0000000a-0000-0000-0000-000000000276',1,array[]::uuid[])$q$, '55000');
  if g1_test.panel_state() <> v then raise exception 'a refused call wrote something'; end if;
end $$;
select 'PASS: p94_validation_and_state_no_write';

-- @test p94_set_replay_change_clear_one_audit_each
-- Set {0001, 0004} (dupes collapse): 2 rows, revision 1 -> 2, one audit row INTERVIEW/INTERVIEW_PANEL_SET with ONLY
-- interview_id, application_id, from_count, to_count (no people). The same set again (any order, with a dupe) = replay: no
-- write, no audit, revision stays 2. {0004}: 1 row, revision 3, from 2 to 1. {}: 0 rows, revision 4.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  iv uuid := '0000000a-0000-0000-0000-000000000271';
  r jsonb; a ats.audit_event; v_a bigint;
begin
  r := g1_test.run(u, format($q$select ats.fn_set_interview_panel('%s',1,array['aaaaaaaa-0000-0000-0000-000000000004','aaaaaaaa-0000-0000-0000-000000000001','aaaaaaaa-0000-0000-0000-000000000004']::uuid[])$q$, iv));
  if (r->>'replayed')::boolean or (r->>'revision')::int <> 2 or jsonb_array_length(r->'panelists') <> 2 then raise exception 'set: %', r; end if;
  if (select count(*) from ats.interview_panelist where interview_id = iv) <> 2 then raise exception 'panel rows'; end if;
  a := g1_test.audit1(r, 'INTERVIEW', 'INTERVIEW_PANEL_SET', array['application_id','from_count','interview_id','to_count'], 'aaaaaaaa-0000-0000-0000-000000000004');
  if (a.detail->>'from_count')::int <> 0 or (a.detail->>'to_count')::int <> 2 then raise exception 'audit counts %', a.detail; end if;
  v_a := (select count(*) from ats.audit_event);
  r := g1_test.run(u, format($q$select ats.fn_set_interview_panel('%s',2,array['aaaaaaaa-0000-0000-0000-000000000001','aaaaaaaa-0000-0000-0000-000000000004']::uuid[])$q$, iv));
  if not (r->>'replayed')::boolean or (r->>'revision')::int <> 2 or (select count(*) from ats.audit_event) <> v_a then raise exception 'replay: %', r; end if;
  r := g1_test.run(u, format($q$select ats.fn_set_interview_panel('%s',2,array['aaaaaaaa-0000-0000-0000-000000000004']::uuid[])$q$, iv));
  if (r->>'revision')::int <> 3 or (select count(*) from ats.interview_panelist where interview_id = iv) <> 1 then raise exception 'shrink: %', r; end if;
  a := g1_test.audit1(r, 'INTERVIEW', 'INTERVIEW_PANEL_SET', array['application_id','from_count','interview_id','to_count'], null);
  if (a.detail->>'from_count')::int <> 2 or (a.detail->>'to_count')::int <> 1 then raise exception 'audit counts %', a.detail; end if;
  r := g1_test.run(u, format($q$select ats.fn_set_interview_panel('%s',3,array[]::uuid[])$q$, iv));
  if (r->>'revision')::int <> 4 or (select count(*) from ats.interview_panelist where interview_id = iv) <> 0 then raise exception 'clear: %', r; end if;
  perform g1_test.audit1(r, 'INTERVIEW', 'INTERVIEW_PANEL_SET', array['application_id','from_count','interview_id','to_count'], null);
end $$;
select 'PASS: p94_set_replay_change_clear_one_audit_each';

-- @test p94_scorecard_gate_opt_in
-- No panel: any ATS_INTERVIEW UPDATE holder submits (74 behaviour). Panel {0001}: 0004 is refused 42501 + hint
-- ATS_NOT_ON_PANEL with nothing written (no scorecard, no audit row, interview untouched); 0001 submits; an identical
-- re-submit is a replay. Panel cleared again: 0004 may submit. A scorecard submitted BEFORE the panel was set can still be
-- replayed by its author even when the author is not on the new panel (the replay returns before the panel check).
do $$
declare
  u1 uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; u4 uuid := 'aaaaaaaa-0000-0000-0000-000000000004';
  i2 uuid := '0000000a-0000-0000-0000-000000000272'; i3 uuid := '0000000a-0000-0000-0000-000000000273';
  i4 uuid := '0000000a-0000-0000-0000-000000000274'; i7 uuid := '0000000a-0000-0000-0000-000000000277';
  r jsonb; e text; v text;
begin
  r := g1_test.sc(u4, i2, 'no panel, any grant holder');
  if (r->>'replayed')::boolean then raise exception 'no-panel submit'; end if;

  perform g1_test.run(u1, format($q$select ats.fn_set_interview_panel('%s',1,array['aaaaaaaa-0000-0000-0000-000000000001']::uuid[])$q$, i3));
  v := g1_test.panel_state();
  e := g1_test.x(u4, format($q$select ats.fn_submit_scorecard('%s','ADVANCE','not on panel',4,4,4,4)$q$, i3), '42501');
  if split_part(e, '|', 2) <> 'ATS_NOT_ON_PANEL' then raise exception 'hint: %', e; end if;
  if g1_test.panel_state() <> v then raise exception 'a refused scorecard wrote something'; end if;
  r := g1_test.sc(u1, i3, 'on panel');
  if (r->>'replayed')::boolean then raise exception 'panelist submit'; end if;
  r := g1_test.sc(u1, i3, 'on panel');
  if not (r->>'replayed')::boolean then raise exception 'replay'; end if;

  perform g1_test.run(u1, format($q$select ats.fn_set_interview_panel('%s',1,array['aaaaaaaa-0000-0000-0000-000000000001']::uuid[])$q$, i4));
  perform g1_test.run(u1, format($q$select ats.fn_set_interview_panel('%s',2,array[]::uuid[])$q$, i4));
  r := g1_test.sc(u4, i4, 'panel cleared');
  if (r->>'replayed')::boolean then raise exception 'cleared-panel submit'; end if;

  r := g1_test.sc(u4, i7, 'before the panel');
  perform g1_test.run(u1, format($q$select ats.fn_set_interview_panel('%s',1,array['aaaaaaaa-0000-0000-0000-000000000001']::uuid[])$q$, i7));
  r := g1_test.sc(u4, i7, 'before the panel');
  if not (r->>'replayed')::boolean then raise exception 'replay before panel check: %', r; end if;
end $$;
select 'PASS: p94_scorecard_gate_opt_in';

-- @test p94_table_rls_and_direct_dml
-- authenticated has no INSERT/UPDATE/DELETE on ats.interview_panelist (42501), SELECT is org-scoped and needs ATS_INTERVIEW
-- READ: the recruiter sees org 1 rows only, the no-grant user sees none, an org 2 user sees none of org 1's rows.
do $$
declare u1 uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; n bigint;
begin
  perform g1_test.x(u1, $q$insert into ats.interview_panelist (organization_id, interview_id, auth_user_id) values (1,'0000000a-0000-0000-0000-000000000271','aaaaaaaa-0000-0000-0000-000000000004')$q$, '42501');
  perform g1_test.x(u1, $q$update ats.interview_panelist set auth_user_id = auth_user_id$q$, '42501');
  perform g1_test.x(u1, $q$delete from ats.interview_panelist$q$, '42501');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000002', $q$select 1 from ats.interview_panelist$q$, 'OK');
  if g1_test.n('aaaaaaaa-0000-0000-0000-000000000002', $q$select 1 from ats.interview_panelist$q$) <> 0 then raise exception 'no-grant user sees panel rows'; end if;
  if g1_test.n(u1, $q$select 1 from ats.interview_panelist$q$) <> (select count(*) from ats.interview_panelist where organization_id = 1) then raise exception 'recruiter does not see its org rows'; end if;
  if (select count(*) from ats.interview_panelist where organization_id = 1) = 0 then raise exception 'setup: no panel rows to look at'; end if;
  if g1_test.n('bbbbbbbb-0000-0000-0000-000000000001', $q$select 1 from ats.interview_panelist$q$) <> 0 then raise exception 'org 2 sees org 1 panel rows'; end if;
end $$;
select 'PASS: p94_table_rls_and_direct_dml';

-- @test p94_no_grant_widened
-- Every ats table / column / function privilege equals the pre-94 dump except the new table and the new function (postgres
-- + authenticated EXECUTE only; the table: authenticated SELECT only).
do $$
declare v_diff text;
begin
  select string_agg(coalesce(a.k, b.k), ', ') into v_diff
    from g1_pre.priv() a full join g1_pre.priv94 b on a.k = b.k
   where a.acl is distinct from b.acl
     and coalesce(a.k, b.k) not in ('function ats.fn_set_interview_panel(uuid,integer,uuid[])', 'table interview_panelist', 'table ats.interview_panelist');
  if v_diff is not null then raise exception 'privileges changed: %', v_diff; end if;
  if (select acl from g1_pre.priv() where k = 'function ats.fn_set_interview_panel(uuid,integer,uuid[])')
     <> '{postgres=X/postgres,authenticated=X/postgres} owner postgres' then
    raise exception 'new function ACL %', (select acl from g1_pre.priv() where k = 'function ats.fn_set_interview_panel(uuid,integer,uuid[])');
  end if;
end $$;
select 'PASS: p94_no_grant_widened';

-- Record every audit row so the 94 rollback test can prove the rollback deleted none.
create table g1_test.audit_snap94 as
select count(*) n, md5(string_agg(to_jsonb(e)::text, ',' order by id)) h from ats.audit_event e;
