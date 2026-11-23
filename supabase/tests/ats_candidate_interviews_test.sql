-- TEST ONLY — ${DB}_g7 after 102 (+ its test) and the pre-103 snapshot, 103_ats_candidate_interviews_PROPOSED.sql + its VERIFY. Same helpers and users as ats_company_master_test.sql.
-- Fixture rows: candidate 24 (...0024) has application ...0034 (INTERVIEW) with the SENT submission ...0070 on opening ...0010; interview ...0060 is the fixture's COMPLETED round.
grant execute on all functions in schema g1_test to authenticated, anon;

-- @test i103_existing_interviews_are_backfilled_and_the_old_command_still_works
-- Existing interviews got candidate_id / opening_id from their application (type stays NULL: it was never captured). fn_schedule_interview (73) is unchanged and the trigger fills the new columns.
do $$
declare u uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; j jsonb;
begin
  if not exists (select 1 from ats.interview where id = '0000000a-0000-0000-0000-000000000060' and candidate_id = '0000000a-0000-0000-0000-000000000024'
                   and opening_id = '0000000a-0000-0000-0000-000000000010' and interview_type is null and application_id = '0000000a-0000-0000-0000-000000000034') then raise exception 'the fixture interview was not backfilled'; end if;
  j := g1_test.run(u, $q$select ats.fn_schedule_interview('0000000a-0000-0000-0000-000000000034', 'Round 9', 'VIDEO', '2027-03-02 15:00+00', '2027-03-02 16:00+00', 'UTC', 'https://meet.test/r9', '[]'::jsonb)$q$);
  if not exists (select 1 from ats.interview where id = (j->'entity'->>'id')::uuid and candidate_id = '0000000a-0000-0000-0000-000000000024' and opening_id = '0000000a-0000-0000-0000-000000000010') then
    raise exception 'the old command did not get its candidate and opening from the application'; end if;
  insert into g1_test.ids values ('iv_old_cmd', (j->'entity'->>'id')::uuid);
end $$;
select 'PASS: i103_existing_interviews_are_backfilled_and_the_old_command_still_works';

-- @test i103_schedule_for_any_candidate_with_no_application
-- Only the candidate is required. Every type works; the row has no application, no opening, no submission; no application is created or moved; the audit log and stage history gain nothing.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; j jsonb; t text; i int := 0;
  n_apps bigint := (select count(*) from ats.candidate_application); n_hist bigint := (select count(*) from ats.stage_history); n_aud bigint := (select count(*) from ats.audit_event);
begin
  insert into ats.candidate (id, organization_id, full_name, email_normalized) values ('0000000a-0000-0000-0000-00000000f301', 1, 'Iv Cand One', 'iv1@a.test');
  foreach t in array array['SCREENING','TECHNICAL','MANAGERIAL','CLIENT','FINAL'] loop
    i := i + 1;
    j := g1_test.run(u, format($q$select ats.fn_schedule_candidate_interview('0000000a-0000-0000-0000-00000000f301', %L, %L, 'PHONE', %L, %L, 'America/Phoenix', null, '[]'::jsonb)$q$,
         t, t || ' round', ('2027-03-0' || i || ' 15:00+00'), ('2027-03-0' || i || ' 15:30+00')));
    if (j->>'replayed')::boolean then raise exception '% reported replay', t; end if;
    if not exists (select 1 from ats.interview where id = (j->'entity'->>'id')::uuid and application_id is null and opening_id is null and submission_id is null
                     and candidate_id = '0000000a-0000-0000-0000-00000000f301' and interview_type = t and status = 'SCHEDULED' and location_or_link is null and timezone = 'America/Phoenix') then
      raise exception '% interview row is wrong', t; end if;
  end loop;
  if (select count(*) from ats.candidate_application) <> n_apps or (select count(*) from ats.stage_history) <> n_hist or (select count(*) from ats.audit_event) <> n_aud then raise exception 'scheduling touched the pipeline'; end if;
  if g1_test.n(u, $q$select 1 from ats.interview where candidate_id = '0000000a-0000-0000-0000-00000000f301'$q$) <> 5 then raise exception 'the recruiter should see the five interviews'; end if;
end $$;
select 'PASS: i103_schedule_for_any_candidate_with_no_application';

-- @test i103_optional_links_to_requirement_and_submission
-- A requirement alone is a plain link. A submission supplies its application and requirement, and must belong to the candidate (23514 otherwise); a requirement that disagrees with the submission is
-- 23514; an unknown requirement or submission is P0002; the constraint "submission needs an application" holds even for a direct insert.
do $$
declare u uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; j jsonb;
begin
  j := g1_test.run(u, $q$select ats.fn_schedule_candidate_interview('0000000a-0000-0000-0000-00000000f301', 'TECHNICAL', 'Tech with req', 'VIDEO', '2027-04-01 15:00+00', '2027-04-01 16:00+00', 'UTC', 'https://meet.test/t', '[]'::jsonb, '0000000a-0000-0000-0000-000000000010')$q$);
  if not exists (select 1 from ats.interview where id = (j->'entity'->>'id')::uuid and opening_id = '0000000a-0000-0000-0000-000000000010' and application_id is null) then raise exception 'requirement-only link is wrong'; end if;
  j := g1_test.run(u, $q$select ats.fn_schedule_candidate_interview('0000000a-0000-0000-0000-000000000024', 'CLIENT', 'Client round', 'VIDEO', '2027-04-02 15:00+00', '2027-04-02 16:00+00', 'UTC', 'https://meet.test/c', '[]'::jsonb, null, '0000000a-0000-0000-0000-000000000070')$q$);
  if not exists (select 1 from ats.interview where id = (j->'entity'->>'id')::uuid and submission_id = '0000000a-0000-0000-0000-000000000070' and application_id = '0000000a-0000-0000-0000-000000000034' and opening_id = '0000000a-0000-0000-0000-000000000010') then
    raise exception 'submission link did not supply the application and requirement'; end if;
  perform g1_test.x(u, $q$select ats.fn_schedule_candidate_interview('0000000a-0000-0000-0000-00000000f301', 'CLIENT', 'Wrong cand', 'VIDEO', '2027-04-03 15:00+00', '2027-04-03 16:00+00', 'UTC', null, '[]'::jsonb, null, '0000000a-0000-0000-0000-000000000070')$q$, '23514');
  insert into ats.job_opening (id, organization_id, title, client_name, status) values ('0000000a-0000-0000-0000-00000000f310', 1, 'Other Role', 'Client A', 'OPEN');
  perform g1_test.x(u, $q$select ats.fn_schedule_candidate_interview('0000000a-0000-0000-0000-000000000024', 'CLIENT', 'Mismatch', 'VIDEO', '2027-04-03 15:00+00', '2027-04-03 16:00+00', 'UTC', null, '[]'::jsonb, '0000000a-0000-0000-0000-00000000f310', '0000000a-0000-0000-0000-000000000070')$q$, '23514');
  perform g1_test.x(u, $q$select ats.fn_schedule_candidate_interview('0000000a-0000-0000-0000-00000000f301', 'TECHNICAL', 'No req', 'VIDEO', '2027-04-03 15:00+00', '2027-04-03 16:00+00', 'UTC', null, '[]'::jsonb, '0000000a-0000-0000-0000-00000000f3ff')$q$, 'P0002');
  perform g1_test.x(u, $q$select ats.fn_schedule_candidate_interview('0000000a-0000-0000-0000-00000000f301', 'TECHNICAL', 'No sub', 'VIDEO', '2027-04-03 15:00+00', '2027-04-03 16:00+00', 'UTC', null, '[]'::jsonb, null, '0000000a-0000-0000-0000-00000000f3ff')$q$, 'P0002');
  begin
    insert into ats.interview (organization_id, candidate_id, submission_id, starts_at, ends_at) values (1, '0000000a-0000-0000-0000-00000000f301', '0000000a-0000-0000-0000-000000000070', now(), now() + interval '1 hour');
    raise exception 'a submission without an application was accepted';
  exception when check_violation then null; end;
end $$;
select 'PASS: i103_optional_links_to_requirement_and_submission';

-- @test i103_replay_conflict_and_cancelled_slots
-- The same call twice replays (same id); the same round with other details is refused (55000, ATS_INTERVIEW_ROUND_ALREADY_SCHEDULED); an overlap with another live interview of the candidate is refused
-- (55000, ATS_INTERVIEW_CONFLICT); a CANCELLED interview frees its time and its round.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; j1 jsonb; j2 jsonb; e text;
  q text := $q$select ats.fn_schedule_candidate_interview('0000000a-0000-0000-0000-00000000f301', 'SCREENING', 'Replay round', 'PHONE', '2027-05-01 15:00+00', '2027-05-01 15:30+00', 'UTC', 'dial 123', '[]'::jsonb)$q$;
begin
  j1 := g1_test.run(u, q); j2 := g1_test.run(u, q);
  if j1->'entity'->>'id' <> j2->'entity'->>'id' or not (j2->>'replayed')::boolean then raise exception 'identical call did not replay'; end if;
  e := g1_test.x(u, replace(q, '15:30+00', '16:00+00'), '55000');
  if e not like '%ATS_INTERVIEW_ROUND_ALREADY_SCHEDULED%' then raise exception 'wrong refusal: %', e; end if;
  e := g1_test.x(u, $q$select ats.fn_schedule_candidate_interview('0000000a-0000-0000-0000-00000000f301', 'TECHNICAL', 'Overlap round', 'PHONE', '2027-05-01 15:15+00', '2027-05-01 15:45+00', 'UTC', null, '[]'::jsonb)$q$, '55000');
  if e not like '%ATS_INTERVIEW_CONFLICT%' then raise exception 'wrong refusal: %', e; end if;
  perform g1_test.run(u, format($q$select ats.fn_cancel_interview(%L, 1, 'candidate asked to move')$q$, j1->'entity'->>'id'));
  perform g1_test.run(u, $q$select ats.fn_schedule_candidate_interview('0000000a-0000-0000-0000-00000000f301', 'TECHNICAL', 'Overlap round', 'PHONE', '2027-05-01 15:15+00', '2027-05-01 15:45+00', 'UTC', null, '[]'::jsonb)$q$);
  if (select count(*) from ats.interview where candidate_id = '0000000a-0000-0000-0000-00000000f301' and round_label = 'Replay round') <> 1 then raise exception 'cancel + replay duplicated the round'; end if;
end $$;
select 'PASS: i103_replay_conflict_and_cancelled_slots';

-- @test i103_validation_access_and_isolation
-- 42501 for a reader, a user with no grant and a must-change session; 23514 for a missing/unknown type, blank round, bad mode, end before start, bad time zone, non-array panel; P0002 for another organization's
-- candidate; 55000 for an ARCHIVED candidate. Nothing is written by any refusal. Direct DML on interviews stays denied.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; b uuid := 'bbbbbbbb-0000-0000-0000-000000000001'; x uuid; n0 bigint := (select count(*) from ats.interview);
  base text := $q$select ats.fn_schedule_candidate_interview('0000000a-0000-0000-0000-00000000f301', %L, %L, %L, %L, %L, %L, null, %L::jsonb)$q$;
begin
  foreach x in array array['aaaaaaaa-0000-0000-0000-0000000000e3', 'aaaaaaaa-0000-0000-0000-000000000002', 'aaaaaaaa-0000-0000-0000-000000000003']::uuid[] loop
    perform g1_test.x(x, format(base, 'SCREENING', 'R', 'PHONE', '2027-06-01 15:00+00', '2027-06-01 16:00+00', 'UTC', '[]'), '42501');
  end loop;
  perform g1_test.x(u, format(base, 'NOPE', 'R', 'PHONE', '2027-06-01 15:00+00', '2027-06-01 16:00+00', 'UTC', '[]'), '23514');
  perform g1_test.x(u, format(base, 'SCREENING', '  ', 'PHONE', '2027-06-01 15:00+00', '2027-06-01 16:00+00', 'UTC', '[]'), '23514');
  perform g1_test.x(u, format(base, 'SCREENING', 'R', 'CARRIER_PIGEON', '2027-06-01 15:00+00', '2027-06-01 16:00+00', 'UTC', '[]'), '23514');
  perform g1_test.x(u, format(base, 'SCREENING', 'R', 'PHONE', '2027-06-01 16:00+00', '2027-06-01 15:00+00', 'UTC', '[]'), '23514');
  perform g1_test.x(u, format(base, 'SCREENING', 'R', 'PHONE', '2027-06-01 15:00+00', '2027-06-01 16:00+00', 'Mars/Olympus', '[]'), '23514');
  perform g1_test.x(u, format(base, 'SCREENING', 'R', 'PHONE', '2027-06-01 15:00+00', '2027-06-01 16:00+00', 'UTC', '{"a":1}'), '23514');
  perform g1_test.x(u, $q$select ats.fn_schedule_candidate_interview(null, 'SCREENING', 'R', 'PHONE', '2027-06-01 15:00+00', '2027-06-01 16:00+00', 'UTC', null, '[]'::jsonb)$q$, '23514');
  perform g1_test.x(b, format(base, 'SCREENING', 'R', 'PHONE', '2027-06-01 15:00+00', '2027-06-01 16:00+00', 'UTC', '[]'), 'P0002');   -- org A candidate, org B session
  update ats.candidate set status = 'ARCHIVED' where id = '0000000a-0000-0000-0000-00000000f301';
  perform g1_test.x(u, format(base, 'SCREENING', 'R', 'PHONE', '2027-06-01 15:00+00', '2027-06-01 16:00+00', 'UTC', '[]'), '55000');
  update ats.candidate set status = 'ACTIVE' where id = '0000000a-0000-0000-0000-00000000f301';
  if (select count(*) from ats.interview) <> n0 then raise exception 'a refusal wrote an interview'; end if;
  perform g1_test.x(u, $q$insert into ats.interview (organization_id, candidate_id, starts_at, ends_at) values (1, '0000000a-0000-0000-0000-00000000f301', now(), now() + interval '1 hour')$q$, '42501');
  perform g1_test.x(u, $q$update ats.interview set status = 'COMPLETED'$q$, '42501');
  if g1_test.n(b, $q$select 1 from ats.interview where candidate_id = '0000000a-0000-0000-0000-00000000f301'$q$) <> 0 then raise exception 'org B saw org A interviews'; end if;
end $$;
select 'PASS: i103_validation_access_and_isolation';

-- @test i103_other_commands_work_on_an_interview_with_no_application
-- Panel, scorecard (feedback), reschedule, complete and cancel all work on a candidate-only interview; the stale-revision and wrong-organization rules still hold.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; b uuid := 'bbbbbbbb-0000-0000-0000-000000000001'; j jsonb; v_iv uuid; v_iv2 uuid;
begin
  insert into ats.candidate (id, organization_id, full_name, email_normalized) values ('0000000a-0000-0000-0000-00000000f302', 1, 'Iv Cand Two', 'iv2@a.test');
  j := g1_test.run(u, $q$select ats.fn_schedule_candidate_interview('0000000a-0000-0000-0000-00000000f302', 'SCREENING', 'Flow', 'VIDEO', '2027-07-01 15:00+00', '2027-07-01 16:00+00', 'UTC', 'https://meet.test/f', '[]'::jsonb)$q$);
  v_iv := (j->'entity'->>'id')::uuid;
  j := g1_test.run(u, format($q$select ats.fn_set_interview_panel(%L, 1, array['aaaaaaaa-0000-0000-0000-000000000001']::uuid[])$q$, v_iv));
  if jsonb_array_length(j->'panelists') <> 1 then raise exception 'the panel was not set'; end if;
  perform g1_test.x(u, format($q$select ats.fn_set_interview_panel(%L, 1, array[]::uuid[])$q$, v_iv), '40001');
  perform g1_test.x(b, format($q$select ats.fn_set_interview_panel(%L, 2, array[]::uuid[])$q$, v_iv), 'P0002');
  j := g1_test.run(u, format($q$select ats.fn_reschedule_interview(%L, 2, '2027-07-02 15:00+00', '2027-07-02 16:00+00', 'UTC', 'https://meet.test/f2')$q$, v_iv));
  if (select starts_at from ats.interview where id = v_iv) <> '2027-07-02 15:00+00' then raise exception 'reschedule did not apply'; end if;
  j := g1_test.run(u, format($q$select ats.fn_submit_scorecard(%L, 'ADVANCE', 'Strong on fundamentals', 4, 4, 4, 4)$q$, v_iv));
  if (j->'entity'->>'recommendation') <> 'ADVANCE' then raise exception 'feedback was not recorded'; end if;
  j := g1_test.run(u, format($q$select ats.fn_complete_interview(%L, %s, 'COMPLETED')$q$, v_iv, (select revision from ats.interview where id = v_iv)));
  if (select status from ats.interview where id = v_iv) <> 'COMPLETED' then raise exception 'complete did not apply'; end if;
  perform g1_test.x(u, format($q$select ats.fn_cancel_interview(%L, %s, 'too late')$q$, v_iv, (select revision from ats.interview where id = v_iv)), '55000');   -- only a SCHEDULED interview can be cancelled
  j := g1_test.run(u, $q$select ats.fn_schedule_candidate_interview('0000000a-0000-0000-0000-00000000f302', 'FINAL', 'Final', 'ONSITE', '2027-08-01 15:00+00', '2027-08-01 16:00+00', 'UTC', 'HQ room 2', '[]'::jsonb)$q$);
  v_iv2 := (j->'entity'->>'id')::uuid;
  perform g1_test.run(u, format($q$select ats.fn_cancel_interview(%L, 1, 'position closed')$q$, v_iv2));
  if (select status from ats.interview where id = v_iv2) <> 'CANCELLED' then raise exception 'cancel did not apply'; end if;
  if (select count(*) from ats.audit_event where entity_id in (v_iv, v_iv2)) < 4 then raise exception 'the interview commands lost their audit rows'; end if;
end $$;
select 'PASS: i103_other_commands_work_on_an_interview_with_no_application';
