-- TEST ONLY — ${DB}_g7 after 101 (+ its test) and the pre-102 snapshot, 102_ats_rtr_policy_PROPOSED.sql + its VERIFY. Same helpers and users as ats_company_master_test.sql.
-- Applications are inserted directly (as postgres) at the stage each test needs; rows use ids 0000000a-0000-0000-0000-00000000f2NN.
grant execute on all functions in schema g1_test to authenticated, anon;

-- @test r102_default_is_not_required_and_stage_moves_without_an_rtr
-- With no setting row the policy is OFF: a SHORTLISTED application moves to RTR_DONE with no RTR on file, and the move is in the stage history.
do $$
declare u uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; j jsonb;
begin
  insert into ats.job_opening (id, organization_id, title, client_name, status) values ('0000000a-0000-0000-0000-00000000f210', 1, 'RTR Policy Role', 'Client A', 'OPEN');
  insert into ats.candidate (id, organization_id, full_name, email_normalized) select ('0000000a-0000-0000-0000-00000000f2' || lpad(n::text, 2, '0'))::uuid, 1, 'Rtr Cand ' || n, 'rtr' || n || '@a.test' from generate_series(1, 9) n;
  insert into ats.candidate_application (id, organization_id, candidate_id, opening_id, current_stage)
  select ('0000000a-0000-0000-0000-00000000f22' || n)::uuid, 1, ('0000000a-0000-0000-0000-00000000f20' || n)::uuid, '0000000a-0000-0000-0000-00000000f210',
         case when n in (1, 2) then 'SHORTLISTED' else 'RTR_DONE' end from generate_series(1, 6) n;
  if (select count(*) from ats.org_setting) <> 0 then raise exception 'a setting row exists before anyone set one'; end if;
  j := g1_test.run(u, $q$select ats.fn_transition_stage('0000000a-0000-0000-0000-00000000f221', 1, 'RTR_DONE', 'internal phase: no RTR')$q$);
  if (select current_stage from ats.candidate_application where id = '0000000a-0000-0000-0000-00000000f221') <> 'RTR_DONE' then raise exception 'the stage did not move'; end if;
  if not exists (select 1 from ats.stage_history where application_id = '0000000a-0000-0000-0000-00000000f221' and to_stage = 'RTR_DONE') then raise exception 'no stage history row'; end if;
  if exists (select 1 from ats.rtr_authorization where application_id = '0000000a-0000-0000-0000-00000000f221') then raise exception 'an RTR appeared from nowhere'; end if;
end $$;
select 'PASS: r102_default_is_not_required_and_stage_moves_without_an_rtr';

-- @test r102_prepare_without_an_rtr_links_nothing_and_says_so
-- With the policy OFF, fn_prepare_submission works with no RTR: rtr_authorization_id is NULL and the snapshot says "rtr": null (never an empty object that looks signed). It still needs a vendor
-- company of this organization, a contact with an e-mail and the rates, and the RTR_DONE stage.
do $$
declare u uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; j jsonb; s ats.submission%rowtype;
begin
  perform g1_test.x(u, $q$select ats.fn_prepare_submission('0000000a-0000-0000-0000-00000000f223', 1, '0000000a-0000-0000-0000-00000000f1ff', '0000000a-0000-0000-0000-000000000003', 100, 60)$q$, 'P0002');
  perform g1_test.x(u, $q$select ats.fn_prepare_submission('0000000a-0000-0000-0000-00000000f222', 1, '0000000a-0000-0000-0000-000000000001', '0000000a-0000-0000-0000-000000000003', 100, 60)$q$, '55000');   -- still SHORTLISTED
  j := g1_test.run(u, $q$select ats.fn_prepare_submission('0000000a-0000-0000-0000-00000000f223', 1, '0000000a-0000-0000-0000-000000000001', '0000000a-0000-0000-0000-000000000003', 100, 60)$q$);
  select * into s from ats.submission where application_id = '0000000a-0000-0000-0000-00000000f223';
  if s.status <> 'READY' then raise exception 'submission not READY: %', s.status; end if;
  if s.rtr_authorization_id is not null then raise exception 'an RTR was linked that does not exist'; end if;
  if jsonb_typeof(s.payload_snapshot->'rtr') <> 'null' then raise exception 'the snapshot carries an rtr object: %', s.payload_snapshot->'rtr'; end if;
  if s.payload_snapshot ? 'pay_rate' then raise exception 'the pay rate leaked into the vendor-facing snapshot'; end if;
end $$;
select 'PASS: r102_prepare_without_an_rtr_links_nothing_and_says_so';

-- @test r102_revoked_and_expired_rtrs_are_never_treated_as_approved
-- Policy OFF and an application whose only RTR is revoked (or expired): the submission is prepared with NO link, not with the dead authorization. A valid RTR is linked as before.
do $$
declare u uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; a uuid; v_rtr uuid; s ats.submission%rowtype;
begin
  insert into ats.rtr_authorization (organization_id, application_id, consent_version, consent_text_sha256, signer_legal_name, signature_method, signed_at, valid_until, evidence_sha256, revoked_at, correlation_id, recorded_by)
  values (1, '0000000a-0000-0000-0000-00000000f224', 'v1', repeat('a', 64), 'Revoked Person', 'TYPED_NAME', now() - interval '10 days', null, repeat('b', 64), now() - interval '1 day', gen_random_uuid(), 'aaaaaaaa-0000-0000-0000-000000000001'),
         (1, '0000000a-0000-0000-0000-00000000f225', 'v1', repeat('a', 64), 'Expired Person', 'TYPED_NAME', now() - interval '400 days', current_date - 1, repeat('b', 64), null, gen_random_uuid(), 'aaaaaaaa-0000-0000-0000-000000000001'),
         (1, '0000000a-0000-0000-0000-00000000f226', 'v1', repeat('a', 64), 'Valid Person', 'TYPED_NAME', now() - interval '1 day', current_date + 30, repeat('b', 64), null, gen_random_uuid(), 'aaaaaaaa-0000-0000-0000-000000000001');
  foreach a in array array['0000000a-0000-0000-0000-00000000f224', '0000000a-0000-0000-0000-00000000f225', '0000000a-0000-0000-0000-00000000f226']::uuid[] loop
    perform g1_test.run(u, format($q$select ats.fn_prepare_submission(%L, 1, '0000000a-0000-0000-0000-000000000001', '0000000a-0000-0000-0000-000000000003', 100, 60)$q$, a));
  end loop;
  if (select rtr_authorization_id from ats.submission where application_id = '0000000a-0000-0000-0000-00000000f224') is not null then raise exception 'a REVOKED rtr was linked'; end if;
  if (select rtr_authorization_id from ats.submission where application_id = '0000000a-0000-0000-0000-00000000f225') is not null then raise exception 'an EXPIRED rtr was linked'; end if;
  select id into v_rtr from ats.rtr_authorization where application_id = '0000000a-0000-0000-0000-00000000f226';
  select * into s from ats.submission where application_id = '0000000a-0000-0000-0000-00000000f226';
  if s.rtr_authorization_id is distinct from v_rtr then raise exception 'the valid rtr was not linked'; end if;
  if s.payload_snapshot->'rtr'->>'id' is distinct from v_rtr::text then raise exception 'the snapshot lost the valid rtr'; end if;
end $$;
select 'PASS: r102_revoked_and_expired_rtrs_are_never_treated_as_approved';

-- @test r102_policy_command_is_guarded_idempotent_and_logged
-- Only ATS_SETUP UPDATE changes it (reader, vendor reader, no-grant and must-change sessions are 42501); null is 23514; the same value twice replays; each real change writes one history row;
-- the setting is readable to ATS users of the organization only; no client can write the tables directly.
do $$
declare u uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; b uuid := 'bbbbbbbb-0000-0000-0000-000000000001'; r uuid := 'aaaaaaaa-0000-0000-0000-0000000000e3'; j jsonb; x uuid;
begin
  foreach x in array array[r, 'aaaaaaaa-0000-0000-0000-0000000000e1', 'aaaaaaaa-0000-0000-0000-000000000002', 'aaaaaaaa-0000-0000-0000-000000000003']::uuid[] loop
    perform g1_test.x(x, $q$select ats.fn_set_rtr_policy(true)$q$, '42501');
  end loop;
  perform g1_test.x(u, $q$select ats.fn_set_rtr_policy(null)$q$, '23514');
  j := g1_test.run(u, $q$select ats.fn_set_rtr_policy(false)$q$);
  if not (j->>'replayed')::boolean or (select count(*) from ats.org_setting_event) <> 0 then raise exception 'turning OFF what is already OFF must write nothing'; end if;
  j := g1_test.run(u, $q$select ats.fn_set_rtr_policy(true)$q$);
  if (j->>'replayed')::boolean or (j->'entity'->>'rtr_required')::boolean is not true then raise exception 'turning ON did not apply'; end if;
  j := g1_test.run(u, $q$select ats.fn_set_rtr_policy(true)$q$);
  if not (j->>'replayed')::boolean then raise exception 'the same value should replay'; end if;
  if (select count(*) from ats.org_setting_event where organization_id = 1) <> 1 then raise exception 'expected exactly one history row'; end if;
  if not exists (select 1 from ats.org_setting_event where organization_id = 1 and setting = 'RTR_REQUIRED' and old_value = 'false' and new_value = 'true' and changed_by = u) then raise exception 'history row is wrong'; end if;
  if g1_test.n(r, $q$select 1 from ats.org_setting$q$) <> 0 then raise exception 'a user with only ATS_OPENING READ saw the setting'; end if;
  if g1_test.n(u, $q$select 1 from ats.org_setting$q$) <> 1 then raise exception 'the recruiter should see the one setting'; end if;
  if g1_test.n(b, $q$select 1 from ats.org_setting$q$) <> 0 or g1_test.n(b, $q$select 1 from ats.org_setting_event$q$) <> 0 then raise exception 'org B saw org A settings'; end if;
  perform g1_test.x(u, $q$insert into ats.org_setting (organization_id, rtr_required) values (1, false)$q$, '42501');
  perform g1_test.x(u, $q$update ats.org_setting set rtr_required = false$q$, '42501');
  perform g1_test.x(u, $q$delete from ats.org_setting_event$q$, '42501');
  perform g1_test.x(u, $q$select ats.fn_rtr_required(1)$q$, '42501');
end $$;
select 'PASS: r102_policy_command_is_guarded_idempotent_and_logged';

-- @test r102_policy_on_restores_the_old_rules_and_is_per_organization
-- ON: SHORTLISTED -> RTR_DONE needs a valid RTR again (55000, nothing moves) and works once one is signed; an application at RTR_DONE with no RTR cannot be prepared; org B is unaffected
-- (its own default is still OFF); switching OFF again lets the same application through.
do $$
declare u uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; b uuid := 'bbbbbbbb-0000-0000-0000-000000000001'; j jsonb;
begin
  perform g1_test.x(u, $q$select ats.fn_transition_stage('0000000a-0000-0000-0000-00000000f222', 1, 'RTR_DONE', 'needs an rtr')$q$, '55000');
  if (select current_stage from ats.candidate_application where id = '0000000a-0000-0000-0000-00000000f222') <> 'SHORTLISTED' then raise exception 'a refused move changed the stage'; end if;
  perform g1_test.x(u, $q$select ats.fn_prepare_submission('0000000a-0000-0000-0000-00000000f227', 1, '0000000a-0000-0000-0000-000000000001', '0000000a-0000-0000-0000-000000000003', 100, 60)$q$, 'P0002');
  insert into ats.candidate_application (id, organization_id, candidate_id, opening_id, current_stage) values ('0000000a-0000-0000-0000-00000000f227', 1, '0000000a-0000-0000-0000-00000000f207', '0000000a-0000-0000-0000-00000000f210', 'RTR_DONE');
  perform g1_test.x(u, $q$select ats.fn_prepare_submission('0000000a-0000-0000-0000-00000000f227', 1, '0000000a-0000-0000-0000-000000000001', '0000000a-0000-0000-0000-000000000003', 100, 60)$q$, '55000');
  if exists (select 1 from ats.submission where application_id = '0000000a-0000-0000-0000-00000000f227') then raise exception 'a refused prepare wrote a submission'; end if;
  j := g1_test.run(u, $q$select ats.fn_sign_rtr('0000000a-0000-0000-0000-00000000f222', 'v1', repeat('a', 64), 'Signer Name', 'TYPED_NAME', repeat('b', 64))$q$);
  j := g1_test.run(u, $q$select ats.fn_transition_stage('0000000a-0000-0000-0000-00000000f222', (select revision from ats.candidate_application where id = '0000000a-0000-0000-0000-00000000f222'), 'RTR_DONE', 'signed')$q$);
  if (select current_stage from ats.candidate_application where id = '0000000a-0000-0000-0000-00000000f222') <> 'RTR_DONE' then raise exception 'a signed RTR did not allow the move'; end if;
  -- org B: nothing was enforced for it
  insert into ats.job_opening (id, organization_id, title, client_name, status) values ('0000000b-0000-0000-0000-00000000f210', 2, 'B RTR Role', 'Client B', 'OPEN');
  insert into ats.candidate (id, organization_id, full_name, email_normalized) values ('0000000b-0000-0000-0000-00000000f201', 2, 'B Cand', 'rtrb@b.test');
  insert into ats.candidate_application (id, organization_id, candidate_id, opening_id, current_stage) values ('0000000b-0000-0000-0000-00000000f221', 2, '0000000b-0000-0000-0000-00000000f201', '0000000b-0000-0000-0000-00000000f210', 'SHORTLISTED');
  perform g1_test.run(b, $q$select ats.fn_transition_stage('0000000b-0000-0000-0000-00000000f221', 1, 'RTR_DONE', 'org B default')$q$);
  perform g1_test.run(u, $q$select ats.fn_set_rtr_policy(false)$q$);
  perform g1_test.run(u, $q$select ats.fn_prepare_submission('0000000a-0000-0000-0000-00000000f227', 1, '0000000a-0000-0000-0000-000000000001', '0000000a-0000-0000-0000-000000000003', 100, 60)$q$);
  if (select count(*) from ats.org_setting_event where organization_id = 1) <> 2 then raise exception 'expected two history rows (on, off)'; end if;
end $$;
select 'PASS: r102_policy_on_restores_the_old_rules_and_is_per_organization';

-- @test r102_send_guard_still_blocks_a_revoked_rtr_and_history_is_kept
-- 99's send guard is untouched: a submission linked to an RTR that is revoked afterwards cannot be sent (55000, hint ATS_RTR_REVOKED). The audit and stage history written before are all still there.
do $$
declare u uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; s ats.submission%rowtype; n_hist bigint := (select count(*) from ats.stage_history);
begin
  select * into s from ats.submission where application_id = '0000000a-0000-0000-0000-00000000f226';
  update ats.rtr_authorization set revoked_at = now() where application_id = '0000000a-0000-0000-0000-00000000f226';
  perform g1_test.x(u, format($q$select ats.fn_send_submission(%L, %s, '0000000a-0000-0000-0000-000000000099')$q$, s.id, s.revision), '55000');
  if (select status from ats.submission where id = s.id) <> 'READY' then raise exception 'a refused send changed the status'; end if;
  if n_hist < 2 then raise exception 'stage history rows are missing'; end if;
end $$;
select 'PASS: r102_send_guard_still_blocks_a_revoked_rtr_and_history_is_kept';
