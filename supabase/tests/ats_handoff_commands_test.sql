-- TEST ONLY — 97 scratch database ${DB}_g5, after 97_ats_handoff_commands_PROPOSED.sql + its VERIFY. Reuses the g1_test
-- helpers (ats_vendor_list_test.sql: t_as, x, run, audit1; ats_rtr_revoke_quota_release_test.sql: ids, h). One DO block
-- per test, then `select 'PASS: <name>'`. STUB platform helpers. Offers become ACCEPTED only through the real
-- fn_decide_offer; authorization and the employee link only through the 97 commands.
-- Fixture rows added here (additive, as postgres; offers inserted as SENT exactly as 10_fixtures.sql does):
--   candidates ...0971..0974 'Handoff 1..4'; applications on opening ...0010 ('Data Engineer'):
--     ...0981 (cand 1, OFFER, offer ...0991 SENT, start 2026-12-01)   main path
--     ...0982 (cand 2, OFFER, offer ...0992 SENT)                      second application (employee already claimed)
--     ...0983 (cand 3, OFFER, no offer)                                 no accepted offer
--     ...0984 (cand 4, SHORTLISTED)                                     wrong stage
--   employees (toy wfo.wfo_employee, 07 stub): ...09e1, ...09e2 in org 1; 0000000b-...-0000000009e1 in org 2
--   h_reader aaaaaaaa-0000-0000-0000-0000000009a1  org 1, ATS_HANDOFF READ only
insert into ats.candidate (id, organization_id, full_name, email_normalized)
select ('0000000a-0000-0000-0000-00000000097' || n)::uuid, 1, 'Handoff ' || n, 'h' || n || '@a.test' from generate_series(1, 4) n;
insert into ats.candidate_application (id, organization_id, candidate_id, opening_id, current_stage) values
  ('0000000a-0000-0000-0000-000000000981', 1, '0000000a-0000-0000-0000-000000000971', '0000000a-0000-0000-0000-000000000010', 'OFFER'),
  ('0000000a-0000-0000-0000-000000000982', 1, '0000000a-0000-0000-0000-000000000972', '0000000a-0000-0000-0000-000000000010', 'OFFER'),
  ('0000000a-0000-0000-0000-000000000983', 1, '0000000a-0000-0000-0000-000000000973', '0000000a-0000-0000-0000-000000000010', 'OFFER'),
  ('0000000a-0000-0000-0000-000000000984', 1, '0000000a-0000-0000-0000-000000000974', '0000000a-0000-0000-0000-000000000010', 'SHORTLISTED');
insert into ats.offer (id, organization_id, application_id, version_no, status, start_date) values
  ('0000000a-0000-0000-0000-000000000991', 1, '0000000a-0000-0000-0000-000000000981', 1, 'SENT', '2026-12-01'),
  ('0000000a-0000-0000-0000-000000000992', 1, '0000000a-0000-0000-0000-000000000982', 1, 'SENT', null);
-- ...0985 (cand 5, INTERVIEW, ACCEPTED offer ...0995): a state the commands never produce (acceptance needs OFFER), inserted
-- directly so the stage check is tested on its own — without it, the "accepted offer required" refusal would hide its loss.
insert into ats.candidate (id, organization_id, full_name, email_normalized) values ('0000000a-0000-0000-0000-000000000975', 1, 'Handoff 5', 'h5@a.test');
insert into ats.candidate_application (id, organization_id, candidate_id, opening_id, current_stage, offer_accepted_at) values
  ('0000000a-0000-0000-0000-000000000985', 1, '0000000a-0000-0000-0000-000000000975', '0000000a-0000-0000-0000-000000000010', 'INTERVIEW', now());
insert into ats.offer (id, organization_id, application_id, version_no, status, accepted_at) values
  ('0000000a-0000-0000-0000-000000000995', 1, '0000000a-0000-0000-0000-000000000985', 1, 'ACCEPTED', now());
insert into wfo.wfo_employee (employee_id, organization_id) values
  ('0000000a-0000-0000-0000-0000000009e1', 1), ('0000000a-0000-0000-0000-0000000009e2', 1), ('0000000b-0000-0000-0000-0000000009e1', 2);
insert into admin.test_membership values ('aaaaaaaa-0000-0000-0000-0000000009a1', 1, false);
insert into admin.test_interface_grant values ('aaaaaaaa-0000-0000-0000-0000000009a1', 1, 'ATS_HANDOFF', 'READ');

-- everything a refused or read-only call must leave untouched
create function g1_test.state97() returns text language sql as $$
  select g1_test.h('candidate_application') || g1_test.h('candidate') || g1_test.h('offer') || g1_test.h('stage_history')
         || (select count(*) from ats.audit_event)::text
$$;
create function g1_test.rev97(p_app text) returns int language sql as $$
  select revision from ats.candidate_application where id = ('0000000a-0000-0000-0000-000000000' || p_app)::uuid
$$;
create function g1_test.accept97(p_offer text) returns void language plpgsql as $$
declare r jsonb;
begin
  r := g1_test.run('aaaaaaaa-0000-0000-0000-000000000001', format($q$select ats.fn_decide_offer('0000000a-0000-0000-0000-000000000%s',1,'ACCEPTED')$q$, p_offer));
  if r->'entity'->>'status' <> 'ACCEPTED' then raise exception 'offer % not accepted: %', p_offer, r; end if;
end $$;
grant execute on all functions in schema g1_test to authenticated, anon;

-- @test h97_prefill_shape_guard_and_no_rates
-- Exactly the ten keys; no rate anywhere; start_date only from an ACCEPTED offer. READ is enough; no grant is
-- 42501; must-change-password is 42501; org B cannot see an org A application (P0002). Nothing is written.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  v_s text := g1_test.state97();
  r jsonb;
begin
  r := g1_test.run('aaaaaaaa-0000-0000-0000-0000000009a1', $q$select ats.fn_get_handoff_prefill('0000000a-0000-0000-0000-000000000981')$q$);
  if (select array_agg(k order by k) from jsonb_object_keys(r) k) is distinct from
     array['application_id','candidate_name','current_stage','handoff_authorized_at','job_title','offer_accepted_at','revision','start_date','status','wfo_employee_id'] then
    raise exception 'prefill keys %', r;
  end if;
  if r::text ~* 'rate' then raise exception 'prefill mentions a rate: %', r; end if;
  if (r->>'candidate_name', r->>'job_title', r->>'current_stage', r->>'status') is distinct from ('Handoff 1', 'Data Engineer', 'OFFER', 'ACTIVE')
     or jsonb_typeof(r->'start_date') <> 'null' or jsonb_typeof(r->'handoff_authorized_at') <> 'null' then
    raise exception 'prefill values %', r;
  end if;
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000002', $q$select ats.fn_get_handoff_prefill('0000000a-0000-0000-0000-000000000981')$q$, '42501');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000003', $q$select ats.fn_get_handoff_prefill('0000000a-0000-0000-0000-000000000981')$q$, '42501');
  perform g1_test.x('bbbbbbbb-0000-0000-0000-000000000001', $q$select ats.fn_get_handoff_prefill('0000000a-0000-0000-0000-000000000981')$q$, 'P0002');
  perform g1_test.x(u, $q$select ats.fn_get_handoff_prefill('0000000a-0000-0000-0000-0000000009ff')$q$, 'P0002');
  if g1_test.state97() <> v_s then raise exception 'prefill wrote something'; end if;
end $$;
select 'PASS: h97_prefill_shape_guard_and_no_rates';

-- @test h97_authorize_refusals_write_nothing
-- READ-only user and no-grant user 42501; org B P0002; wrong stage 55000; no offer 55000; offer only SENT 55000;
-- stale revision 40001. Nothing is written by any of them.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  v_s text := g1_test.state97();
begin
  perform g1_test.x('aaaaaaaa-0000-0000-0000-0000000009a1', $q$select ats.fn_authorize_handoff('0000000a-0000-0000-0000-000000000981',1)$q$, '42501');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000002', $q$select ats.fn_authorize_handoff('0000000a-0000-0000-0000-000000000981',1)$q$, '42501');
  perform g1_test.x('bbbbbbbb-0000-0000-0000-000000000001', $q$select ats.fn_authorize_handoff('0000000a-0000-0000-0000-000000000981',1)$q$, 'P0002');
  perform g1_test.x(u, $q$select ats.fn_authorize_handoff('0000000a-0000-0000-0000-000000000984',1)$q$, '55000');
  if g1_test.x(u, $q$select ats.fn_authorize_handoff('0000000a-0000-0000-0000-000000000985',1)$q$, '55000') not like '%offer stage%' then
    raise exception 'accepted offer outside the OFFER stage was not refused for the stage';
  end if;
  perform g1_test.x(u, $q$select ats.fn_authorize_handoff('0000000a-0000-0000-0000-000000000983',1)$q$, '55000');
  if g1_test.x(u, $q$select ats.fn_authorize_handoff('0000000a-0000-0000-0000-000000000981',1)$q$, '55000') not like '%accepted offer is required%' then
    raise exception 'SENT offer was not refused as "accepted offer required"';
  end if;
  perform g1_test.x(u, $q$select ats.fn_authorize_handoff('0000000a-0000-0000-0000-000000000981',9)$q$, '40001');
  if g1_test.state97() <> v_s then raise exception 'a refused authorize wrote something'; end if;
end $$;
select 'PASS: h97_authorize_refusals_write_nothing';

-- @test h97_authorize_after_acceptance_then_replay
-- After the real acceptance: offer_accepted_at = the offer's accepted_at, authorized at/by stamped, revision + 1, stage
-- unchanged, no stage_history row, exactly one APPLICATION/HANDOFF_AUTHORIZED audit row with ids only. A second call
-- (even with a stale revision) is replayed = true and writes nothing. The prefill now carries the start date.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  v_rev int; r jsonb; v_s text; v_sh bigint; a ats.audit_event;
begin
  perform g1_test.accept97('991');
  v_rev := g1_test.rev97('981');
  v_sh := (select count(*) from ats.stage_history where application_id = '0000000a-0000-0000-0000-000000000981');
  r := g1_test.run(u, format($q$select ats.fn_authorize_handoff('0000000a-0000-0000-0000-000000000981',%s)$q$, v_rev));
  if r->>'replayed' <> 'false' or (r->>'revision')::int <> v_rev + 1 then raise exception 'authorize %', r; end if;
  if (select (handoff_authorized_by, offer_accepted_at, current_stage) from ats.candidate_application where id = '0000000a-0000-0000-0000-000000000981')
     is distinct from (u, (select accepted_at from ats.offer where id = '0000000a-0000-0000-0000-000000000991'), 'OFFER'::text)
     or (select handoff_authorized_at from ats.candidate_application where id = '0000000a-0000-0000-0000-000000000981') is null then
    raise exception 'authorize stamped the wrong values';
  end if;
  if (select count(*) from ats.stage_history where application_id = '0000000a-0000-0000-0000-000000000981') <> v_sh then raise exception 'authorize moved the stage'; end if;
  a := g1_test.audit1(r, 'APPLICATION', 'HANDOFF_AUTHORIZED', array['application_id','candidate_id','opening_id'], 'Handoff 1');
  if a.entity_id <> '0000000a-0000-0000-0000-000000000981' or a.actor_auth_user_id <> u then raise exception 'audit row %', a; end if;

  v_s := g1_test.state97();
  r := g1_test.run(u, $q$select ats.fn_authorize_handoff('0000000a-0000-0000-0000-000000000981',1)$q$);
  if r->>'replayed' <> 'true' then raise exception 'replay %', r; end if;
  if g1_test.state97() <> v_s then raise exception 'replay wrote something'; end if;

  r := g1_test.run(u, $q$select ats.fn_get_handoff_prefill('0000000a-0000-0000-0000-000000000981')$q$);
  if r->>'start_date' <> '2026-12-01' or jsonb_typeof(r->'handoff_authorized_at') = 'null' then raise exception 'prefill after authorize %', r; end if;
end $$;
select 'PASS: h97_authorize_after_acceptance_then_replay';

-- @test h97_record_refusals_write_nothing
-- Not yet authorized 55000 (application ...0982 after its acceptance); no employee 23514; employee of org B and an
-- unknown employee P0002; stale revision 40001; READ-only user 42501; org B caller P0002. Nothing is written.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  v_rev int; v_rev2 int; v_s text;
begin
  perform g1_test.accept97('992');
  v_rev := g1_test.rev97('981'); v_rev2 := g1_test.rev97('982');
  v_s := g1_test.state97();
  if g1_test.x(u, format($q$select ats.fn_record_handoff('0000000a-0000-0000-0000-000000000982',%s,'0000000a-0000-0000-0000-0000000009e2')$q$, v_rev2), '55000')
     not like '%must be authorized first%' then raise exception 'unauthorized record not refused for the right reason'; end if;
  perform g1_test.x(u, format($q$select ats.fn_record_handoff('0000000a-0000-0000-0000-000000000981',%s,null)$q$, v_rev), '23514');
  perform g1_test.x(u, format($q$select ats.fn_record_handoff('0000000a-0000-0000-0000-000000000981',%s,'0000000b-0000-0000-0000-0000000009e1')$q$, v_rev), 'P0002');
  perform g1_test.x(u, format($q$select ats.fn_record_handoff('0000000a-0000-0000-0000-000000000981',%s,'0000000a-0000-0000-0000-0000000009ee')$q$, v_rev), 'P0002');
  perform g1_test.x(u, format($q$select ats.fn_record_handoff('0000000a-0000-0000-0000-000000000981',%s,'0000000a-0000-0000-0000-0000000009e1')$q$, v_rev + 5), '40001');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-0000000009a1', format($q$select ats.fn_record_handoff('0000000a-0000-0000-0000-000000000981',%s,'0000000a-0000-0000-0000-0000000009e1')$q$, v_rev), '42501');
  perform g1_test.x('bbbbbbbb-0000-0000-0000-000000000001', format($q$select ats.fn_record_handoff('0000000a-0000-0000-0000-000000000981',%s,'0000000a-0000-0000-0000-0000000009e1')$q$, v_rev), 'P0002');
  if g1_test.state97() <> v_s then raise exception 'a refused record wrote something'; end if;
end $$;
select 'PASS: h97_record_refusals_write_nothing';

-- @test h97_record_links_moves_stage_replay_and_relink_refused
-- Links application + candidate to the employee, stage OFFER -> MOVED_TO_ONBOARDING with one stage_history row,
-- revision + 1, one APPLICATION/HANDOFF_RECORDED audit row with ids and stages only. Same employee again = replayed,
-- nothing written. A different employee on the same application is 55000.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  v_rev int := g1_test.rev97('981'); r jsonb; v_s text; a ats.audit_event;
begin
  r := g1_test.run(u, format($q$select ats.fn_record_handoff('0000000a-0000-0000-0000-000000000981',%s,'0000000a-0000-0000-0000-0000000009e1')$q$, v_rev));
  if r->>'replayed' <> 'false' or (r->>'revision')::int <> v_rev + 1 then raise exception 'record %', r; end if;
  if (select (wfo_employee_id, current_stage) from ats.candidate_application where id = '0000000a-0000-0000-0000-000000000981')
     is distinct from ('0000000a-0000-0000-0000-0000000009e1'::uuid, 'MOVED_TO_ONBOARDING'::text)
     or (select wfo_employee_id from ats.candidate where id = '0000000a-0000-0000-0000-000000000971') is distinct from '0000000a-0000-0000-0000-0000000009e1'::uuid then
    raise exception 'record did not link and move';
  end if;
  if (select count(*) from ats.stage_history where application_id = '0000000a-0000-0000-0000-000000000981' and correlation_id = (r->>'correlation_id')::uuid
        and from_stage = 'OFFER' and to_stage = 'MOVED_TO_ONBOARDING' and reason = 'Handed off to Workforce' and actor_auth_user_id = u) <> 1 then
    raise exception 'stage_history row missing or wrong';
  end if;
  a := g1_test.audit1(r, 'APPLICATION', 'HANDOFF_RECORDED', array['application_id','candidate_id','employee_id','from_stage','to_stage'], 'Handoff 1');
  if a.detail->>'employee_id' <> '0000000a-0000-0000-0000-0000000009e1' then raise exception 'audit detail %', a.detail; end if;
  insert into g1_test.ids values ('h97app', '0000000a-0000-0000-0000-000000000981');

  v_s := g1_test.state97();
  r := g1_test.run(u, $q$select ats.fn_record_handoff('0000000a-0000-0000-0000-000000000981',1,'0000000a-0000-0000-0000-0000000009e1')$q$);
  if r->>'replayed' <> 'true' then raise exception 'replay %', r; end if;
  if g1_test.state97() <> v_s then raise exception 'replay wrote something'; end if;
  perform g1_test.x(u, format($q$select ats.fn_record_handoff('0000000a-0000-0000-0000-000000000981',%s,'0000000a-0000-0000-0000-0000000009e2')$q$, g1_test.rev97('981')), '55000');
  if g1_test.state97() <> v_s then raise exception 'relink wrote something'; end if;
end $$;
select 'PASS: h97_record_links_moves_stage_replay_and_relink_refused';

-- @test h97_one_employee_one_application
-- The command refuses an employee already linked elsewhere (55000); a direct write is stopped by the unique index (23505).
-- The second application then links to a different employee.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  r jsonb; v_s text;
begin
  perform g1_test.run(u, format($q$select ats.fn_authorize_handoff('0000000a-0000-0000-0000-000000000982',%s)$q$, g1_test.rev97('982')));
  v_s := g1_test.state97();
  if g1_test.x(u, format($q$select ats.fn_record_handoff('0000000a-0000-0000-0000-000000000982',%s,'0000000a-0000-0000-0000-0000000009e1')$q$, g1_test.rev97('982')), '55000')
     not like '%already linked to another%' then raise exception 'claimed employee not refused for the right reason'; end if;
  if g1_test.state97() <> v_s then raise exception 'refused link wrote something'; end if;
  begin
    update ats.candidate set wfo_employee_id = '0000000a-0000-0000-0000-0000000009e1' where id = '0000000a-0000-0000-0000-000000000973';
    raise exception 'direct duplicate link was accepted';
  exception when unique_violation then null;
  end;
  r := g1_test.run(u, format($q$select ats.fn_record_handoff('0000000a-0000-0000-0000-000000000982',%s,'0000000a-0000-0000-0000-0000000009e2')$q$, g1_test.rev97('982')));
  if r->>'replayed' <> 'false' or r->'entity'->>'wfo_employee_id' <> '0000000a-0000-0000-0000-0000000009e2' then raise exception 'second link %', r; end if;
end $$;
select 'PASS: h97_one_employee_one_application';
