-- TEST ONLY — Gate 1 scratch database, after ats_rtr_revoke_quota_release_test.sql (reuses the g1_test helpers) and
-- 93_ats_candidate_identity_freeze_PROPOSED.sql. One DO block per test, then `select 'PASS: <name>'`. STUB helpers.
-- THE RULE under test: full_name, email_normalized, phone, linkedin_url are frozen once any submission of the
-- candidate's applications has sent_at set OR status = 'READY' (the READY snapshot already copied full_name).
-- All candidate edits below are DIRECT UPDATEs as role authenticated (the way the app writes candidates), so the
-- core grant + RLS policies and the new trigger are exercised together.
-- READY / SENT / REJECTED / WITHDRAWN-after-send are reached through the REAL commands (fn_sign_rtr,
-- fn_prepare_submission, fn_send_submission, fn_log_submission_event). ONE state is set as postgres and says so:
-- "READY then WITHDRAWN without ever being sent" -- no command can do that today (fn_log_submission_event refuses
-- a READY submission), so the test sets status = 'WITHDRAWN' by hand.
-- Fixture rows added here (additive, as postgres):
--   e_cand_edit  aaaaaaaa-0000-0000-0000-0000000000e9  org 1, ATS_CANDIDATE UPDATE + ATS_OPENING READ: can see and
--                edit candidates but CANNOT read ats.submission (proves the trigger must be security definer)
--   opening ...0310 (vendor A, no quota row);  candidates ...0321..0324 with applications ...0331..0334 at RTR_DONE
--   candidate ...0325 (no application);  org 2 candidate 0000000b-...-0021 (fixture) with application ...0031
insert into admin.test_membership values ('aaaaaaaa-0000-0000-0000-0000000000e9', 1, false);
insert into admin.test_interface_grant values
  ('aaaaaaaa-0000-0000-0000-0000000000e9', 1, 'ATS_CANDIDATE', 'UPDATE'), ('aaaaaaaa-0000-0000-0000-0000000000e9', 1, 'ATS_OPENING', 'READ');
insert into ats.job_opening (id, organization_id, title, client_name, vendor_id, status)
values ('0000000a-0000-0000-0000-000000000310', 1, 'Freeze Opening', 'Client F', '0000000a-0000-0000-0000-000000000001', 'OPEN');
insert into ats.candidate (id, organization_id, full_name, email_normalized, phone, linkedin_url)
select ('0000000a-0000-0000-0000-00000000032' || n)::uuid, 1, 'Freeze ' || n, 'f' || n || '@a.test', '555-000' || n, 'https://linkedin.test/f' || n
  from generate_series(1, 5) n;
insert into ats.candidate_application (id, organization_id, candidate_id, opening_id, current_stage)
select ('0000000a-0000-0000-0000-00000000033' || n)::uuid, 1, ('0000000a-0000-0000-0000-00000000032' || n)::uuid,
       '0000000a-0000-0000-0000-000000000310', 'RTR_DONE'
  from generate_series(1, 4) n;

-- The four identity edits (each changes the value) and the allowed ones, for candidate ...032<n>.
create function g1_test.id_edits(n int) returns text[] language sql as $$
  select array[
    format($q$update ats.candidate set full_name = 'Renamed %1$s' where id = '0000000a-0000-0000-0000-00000000032%1$s'$q$, n),
    format($q$update ats.candidate set email_normalized = 'new%1$s@a.test' where id = '0000000a-0000-0000-0000-00000000032%1$s'$q$, n),
    format($q$update ats.candidate set email_normalized = null where id = '0000000a-0000-0000-0000-00000000032%1$s'$q$, n),
    format($q$update ats.candidate set phone = '555-9999' where id = '0000000a-0000-0000-0000-00000000032%1$s'$q$, n),
    format($q$update ats.candidate set linkedin_url = null where id = '0000000a-0000-0000-0000-00000000032%1$s'$q$, n),
    format($q$update ats.candidate set linkedin_url = 'https://linkedin.test/other' where id = '0000000a-0000-0000-0000-00000000032%1$s'$q$, n),
    format($q$update ats.candidate set current_title = 'x', phone = '555-9999' where id = '0000000a-0000-0000-0000-00000000032%1$s'$q$, n)]
$$;
-- Every identity edit is refused 55000 + hint for each given user, and the row is unchanged.
create function g1_test.assert_frozen(n int, p_users uuid[]) returns void language plpgsql as $$
declare s text; u uuid; r text;
  v_id uuid := ('0000000a-0000-0000-0000-00000000032' || n)::uuid;
  v_row text := (select to_jsonb(c)::text from ats.candidate c where id = v_id);
begin
  foreach u in array p_users loop
    foreach s in array g1_test.id_edits(n) loop
      r := g1_test.x(u, s, '55000');
      if split_part(r, '|', 2) <> 'ATS_CANDIDATE_IDENTITY_FROZEN' or r not like '%can no longer be changed%' then
        raise exception 'wrong refusal for %: %', s, r;
      end if;
    end loop;
  end loop;
  -- no override: the table owner / service path is refused too
  begin
    update ats.candidate set full_name = 'By Postgres' where id = v_id;
    raise exception 'postgres changed a frozen name';
  exception when sqlstate '55000' then null;
  end;
  if (select to_jsonb(c)::text from ats.candidate c where id = v_id) <> v_row then raise exception 'frozen row changed'; end if;
end $$;
-- Other columns stay editable (one row each, revision still bumped by candidate_touch); same-value identity writes pass.
create function g1_test.assert_other_fields_editable(n int, u uuid) returns void language plpgsql as $$
declare
  v_id uuid := ('0000000a-0000-0000-0000-00000000032' || n)::uuid;
  v_rev int := (select revision from ats.candidate where id = v_id);
  v_ident text := (select concat_ws('|', full_name, email_normalized, phone, linkedin_url) from ats.candidate where id = v_id);
begin
  if g1_test.n(u, format($q$update ats.candidate set current_title = 'Senior', city = 'Phoenix', skills = '{sql}', expected_rate = 90 where id = '%s'$q$, v_id)) <> 1
     or g1_test.n(u, format($q$update ats.candidate set full_name = full_name, email_normalized = email_normalized, phone = phone, linkedin_url = linkedin_url, source = 'ref' where id = '%s'$q$, v_id)) <> 1
     or g1_test.n(u, format($q$update ats.candidate set status = 'ARCHIVED' where id = '%s'$q$, v_id)) <> 1
     or g1_test.n(u, format($q$update ats.candidate set status = 'ACTIVE' where id = '%s'$q$, v_id)) <> 1 then
    raise exception 'a non-identity edit did not update one row for candidate %', n;
  end if;
  if (select (current_title, city, source, revision) from ats.candidate where id = v_id) is distinct from ('Senior'::text, 'Phoenix'::text, 'ref'::text, v_rev + 4) then
    raise exception 'non-identity edits not stored / revision not bumped for candidate %', n;
  end if;
  if (select concat_ws('|', full_name, email_normalized, phone, linkedin_url) from ats.candidate where id = v_id) <> v_ident then
    raise exception 'identity changed for candidate %', n;
  end if;
end $$;
-- sign + prepare through the real commands; returns the READY submission id.
create function g1_test.make_ready(n int) returns uuid language plpgsql as $$
declare u uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; r jsonb;
begin
  perform g1_test.run(u, format($q$select ats.fn_sign_rtr('0000000a-0000-0000-0000-00000000033%s','v1',repeat('a',64),'Freeze','TYPED_NAME',repeat('b',64))$q$, n));
  r := g1_test.run(u, format($q$select ats.fn_prepare_submission('0000000a-0000-0000-0000-00000000033%s',1,'0000000a-0000-0000-0000-000000000001','0000000a-0000-0000-0000-000000000003',100,60)$q$, n));
  if r->'entity'->>'status' <> 'READY' or r->'entity'->>'sent_at' is not null then raise exception 'not READY: %', r; end if;
  return (r->'entity'->>'id')::uuid;
end $$;
grant execute on all functions in schema g1_test to authenticated, anon;

-- @test f93_editable_with_no_submission_or_draft_only
-- No submission: all four fields editable (by the recruiter and by the candidate-only editor). A candidate with an
-- application but no submission, one with no application at all, and one whose only submission is DRAFT: editable.
do $$
declare u uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; e uuid := 'aaaaaaaa-0000-0000-0000-0000000000e9'; s text;
begin
  if g1_test.n(u, $q$update ats.candidate set full_name = 'Freeze One', email_normalized = 'one@a.test', phone = '555-1111', linkedin_url = 'https://linkedin.test/one'
                     where id = '0000000a-0000-0000-0000-000000000321'$q$) <> 1 then raise exception 'recruiter edit failed'; end if;
  if g1_test.n(e, $q$update ats.candidate set full_name = 'Freeze Uno', phone = null where id = '0000000a-0000-0000-0000-000000000321'$q$) <> 1 then
    raise exception 'candidate-editor edit failed';
  end if;
  if (select (full_name, email_normalized, phone, linkedin_url) from ats.candidate where id = '0000000a-0000-0000-0000-000000000321')
     is distinct from ('Freeze Uno'::text, 'one@a.test'::text, null::text, 'https://linkedin.test/one'::text) then raise exception 'edit not stored'; end if;
  if g1_test.n(u, $q$update ats.candidate set full_name = 'No App', email_normalized = 'noapp@a.test' where id = '0000000a-0000-0000-0000-000000000325'$q$) <> 1 then
    raise exception 'no-application candidate not editable';
  end if;
  insert into ats.submission (id, organization_id, application_id, vendor_id, status)
  values ('0000000a-0000-0000-0000-000000000373', 1, '0000000a-0000-0000-0000-000000000333', '0000000a-0000-0000-0000-000000000001', 'DRAFT');
  foreach s in array g1_test.id_edits(3) loop
    if g1_test.n(e, s) <> 1 then raise exception 'DRAFT-only candidate not editable: %', s; end if;
  end loop;
end $$;
select 'PASS: f93_editable_with_no_submission_or_draft_only';

-- @test f93_frozen_once_ready
-- Real fn_prepare_submission -> READY (sent_at null): each of the four fields is refused 55000 +
-- ATS_CANDIDATE_IDENTITY_FROZEN, also for the editor who cannot read submissions, also for postgres. Other columns
-- stay editable. The name in the READY snapshot equals the (now frozen) candidate name.
do $$
declare v_sub uuid := g1_test.make_ready(1);
begin
  insert into g1_test.ids values ('sub1', v_sub);
  if g1_test.n('aaaaaaaa-0000-0000-0000-0000000000e9', format('select 1 from ats.submission where id = %L', v_sub)) <> 0 then
    raise exception 'e_cand_edit can read submissions: the definer proof is void';
  end if;
  perform g1_test.assert_frozen(1, array['aaaaaaaa-0000-0000-0000-000000000001','aaaaaaaa-0000-0000-0000-0000000000e9']::uuid[]);
  perform g1_test.assert_other_fields_editable(1, 'aaaaaaaa-0000-0000-0000-0000000000e9');
  if (select payload_snapshot->'candidate'->>'full_name' from ats.submission where id = v_sub)
     is distinct from (select full_name from ats.candidate where id = '0000000a-0000-0000-0000-000000000321') then
    raise exception 'snapshot name differs from the candidate name';
  end if;
end $$;
select 'PASS: f93_frozen_once_ready';

-- @test f93_frozen_after_send_and_after_later_reject_or_withdraw
-- Real fn_send_submission (SENT): still refused. Real fn_log_submission_event to REJECTED (candidate 1) and to
-- WITHDRAWN (candidate 4, sent first): still refused -- the vendor already holds that identity.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  v_s1 uuid := (select id from g1_test.ids where k = 'sub1'); v_s4 uuid := g1_test.make_ready(4); r jsonb;
begin
  r := g1_test.run(u, format($q$select ats.fn_send_submission('%s',1,'0000000a-0000-0000-0000-0000000003f1')$q$, v_s1));
  if r->'entity'->>'status' <> 'SENT' or r->'entity'->>'sent_at' is null then raise exception 'not sent: %', r; end if;
  perform g1_test.assert_frozen(1, array['aaaaaaaa-0000-0000-0000-000000000001','aaaaaaaa-0000-0000-0000-0000000000e9']::uuid[]);
  r := g1_test.run(u, format($q$select ats.fn_log_submission_event('%s',2,'REJECTED','VENDOR','not a fit')$q$, v_s1));
  if r->'entity'->>'status' <> 'REJECTED' then raise exception 'not rejected: %', r; end if;
  perform g1_test.assert_frozen(1, array['aaaaaaaa-0000-0000-0000-0000000000e9']::uuid[]);
  perform g1_test.assert_other_fields_editable(1, 'aaaaaaaa-0000-0000-0000-000000000001');

  perform g1_test.run(u, format($q$select ats.fn_send_submission('%s',1,'0000000a-0000-0000-0000-0000000003f4')$q$, v_s4));
  r := g1_test.run(u, format($q$select ats.fn_log_submission_event('%s',2,'WITHDRAWN','CANDIDATE','candidate withdrew')$q$, v_s4));
  if r->'entity'->>'status' <> 'WITHDRAWN' or r->'entity'->>'sent_at' is null then raise exception 'not withdrawn-after-send: %', r; end if;
  perform g1_test.assert_frozen(4, array['aaaaaaaa-0000-0000-0000-000000000001']::uuid[]);
end $$;
select 'PASS: f93_frozen_after_send_and_after_later_reject_or_withdraw';

-- @test f93_editable_again_after_never_sent_ready_is_withdrawn
-- READY (real path) freezes candidate 2. No command can withdraw a READY submission (fn_log_submission_event: 55000),
-- so the WITHDRAWN-without-send state is SET AS POSTGRES here. With sent_at still null and status no longer READY
-- the snapshot is dead and all four fields are editable again.
do $$
declare u uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; v_sub uuid := g1_test.make_ready(2); s text;
begin
  perform g1_test.assert_frozen(2, array['aaaaaaaa-0000-0000-0000-000000000001']::uuid[]);
  perform g1_test.x(u, format($q$select ats.fn_log_submission_event('%s',1,'WITHDRAWN','RECRUITER','changed our mind')$q$, v_sub), '55000');
  update ats.submission set status = 'WITHDRAWN' where id = v_sub;   -- as postgres: no command path exists
  if (select (status, sent_at) from ats.submission where id = v_sub) is distinct from ('WITHDRAWN'::text, null::timestamptz) then
    raise exception 'setup: not WITHDRAWN with sent_at null';
  end if;
  foreach s in array g1_test.id_edits(2) loop
    if g1_test.n('aaaaaaaa-0000-0000-0000-0000000000e9', s) <> 1 then raise exception 'not editable again: %', s; end if;
  end loop;
end $$;
select 'PASS: f93_editable_again_after_never_sent_ready_is_withdrawn';

-- @test f93_other_candidates_and_other_org_unaffected
-- While candidates 1 and 4 are frozen: candidate 3 (DRAFT only) and 5 (no application) stay editable; org 2's
-- candidate is editable by org 2; org 2 cannot touch an org 1 candidate (0 rows, RLS) and org 1 cannot touch org 2's.
-- An org 2 submission never freezes anyone in org 1 and vice versa (the rule is organization-filtered); a READY
-- submission in org 2 freezes only org 2's candidate. INSERT of a new candidate is unaffected.
do $$
declare a uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; b uuid := 'bbbbbbbb-0000-0000-0000-000000000001'; r text;
begin
  if g1_test.n(a, $q$update ats.candidate set full_name = 'Three Again', phone = '555-3333' where id = '0000000a-0000-0000-0000-000000000323'$q$) <> 1
     or g1_test.n(a, $q$update ats.candidate set linkedin_url = 'https://linkedin.test/five' where id = '0000000a-0000-0000-0000-000000000325'$q$) <> 1 then
    raise exception 'an unsubmitted org 1 candidate is frozen';
  end if;
  if g1_test.n(b, $q$update ats.candidate set full_name = 'B Renamed', email_normalized = 'b2@b.test' where id = '0000000b-0000-0000-0000-000000000021'$q$) <> 1 then
    raise exception 'org 2 candidate not editable by org 2';
  end if;
  if g1_test.n(b, $q$update ats.candidate set current_title = 'hacked' where id = '0000000a-0000-0000-0000-000000000325'$q$) <> 0
     or g1_test.n(a, $q$update ats.candidate set current_title = 'hacked' where id = '0000000b-0000-0000-0000-000000000021'$q$) <> 0 then
    raise exception 'cross-organization candidate update went through';
  end if;
  if g1_test.n(a, $q$insert into ats.candidate (organization_id, full_name, email_normalized) values (1, 'Brand New', 'new@a.test')$q$) <> 1 then
    raise exception 'insert affected';
  end if;
  -- org 2: a READY submission (as postgres) freezes org 2's candidate only
  insert into ats.submission (id, organization_id, application_id, vendor_id, status)
  values ('0000000b-0000-0000-0000-000000000370', 2, '0000000b-0000-0000-0000-000000000031', '0000000b-0000-0000-0000-000000000001', 'READY');
  r := g1_test.x(b, $q$update ats.candidate set full_name = 'B Again' where id = '0000000b-0000-0000-0000-000000000021'$q$, '55000');
  if split_part(r, '|', 2) <> 'ATS_CANDIDATE_IDENTITY_FROZEN' then raise exception 'org 2 refusal: %', r; end if;
  if g1_test.n(a, $q$update ats.candidate set full_name = 'Five Final' where id = '0000000a-0000-0000-0000-000000000325'$q$) <> 1 then
    raise exception 'org 2 submission froze an org 1 candidate';
  end if;
end $$;
select 'PASS: f93_other_candidates_and_other_org_unaffected';

-- Last Gate 1 test file: record every audit row so ats_g1_rollback_test.sql can prove the rollbacks deleted none.
create table g1_test.audit_snap as
select count(*) n, md5(string_agg(to_jsonb(e)::text, ',' order by id)) h from ats.audit_event e;
