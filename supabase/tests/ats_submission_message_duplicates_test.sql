-- TEST ONLY — 98 scratch database ${DB}_g5, after ats_handoff_commands_test.sql, the pre-98 snapshot and
-- 98_ats_submission_message_duplicates_PROPOSED.sql + its VERIFY. Reuses the g1_test helpers (t_as, x, run, audit1,
-- ids, h). One DO block per test, then `select 'PASS: <name>'`. STUB platform helpers. Submissions reach READY and SENT
-- only through the real fn_sign_rtr / fn_prepare_submission / fn_send_submission, except ONE old SENT submission
-- inserted directly (as 10_fixtures.sql does) because the 180-day window needs a sent_at in the past.
-- Fixture rows added here (additive, as postgres), all org 1, vendor A ...0001:
--   openings ...0d01 'Dup Client' / REQ-77, ...0d02 ' dup client ' / ' REQ-77 ' (same after trim + case),
--            ...0d03 'Other Client' / no ref, ...0d04 'Dup Client' / REQ-77
--   candidate D ...0d11: applications ...0d21 (O1), ...0d22 (O2), ...0d23 (O3), ...0d24 (O4)
--   candidate E ...0d12: application ...0d25 (O1)       — another candidate: never a duplicate of D
--   submission ...0d34 on ...0d24: SENT 200 days ago     — outside the window, but same requisition
insert into ats.job_opening (id, organization_id, title, client_name, vendor_id, vendor_requisition_ref, status) values
  ('0000000a-0000-0000-0000-000000000d01', 1, 'Dup One',   'Dup Client',    '0000000a-0000-0000-0000-000000000001', 'REQ-77',   'OPEN'),
  ('0000000a-0000-0000-0000-000000000d02', 1, 'Dup Two',   ' dup client ',  '0000000a-0000-0000-0000-000000000001', ' REQ-77 ', 'OPEN'),
  ('0000000a-0000-0000-0000-000000000d03', 1, 'Dup Three', 'Other Client',  '0000000a-0000-0000-0000-000000000001', null,       'OPEN'),
  ('0000000a-0000-0000-0000-000000000d04', 1, 'Dup Four',  'Dup Client',    '0000000a-0000-0000-0000-000000000001', 'REQ-77',   'OPEN');
insert into ats.candidate (id, organization_id, full_name, email_normalized) values
  ('0000000a-0000-0000-0000-000000000d11', 1, 'Dup Dee', 'dee@a.test'),
  ('0000000a-0000-0000-0000-000000000d12', 1, 'Dup Eee', 'eee@a.test');
insert into ats.candidate_application (id, organization_id, candidate_id, opening_id, current_stage) values
  ('0000000a-0000-0000-0000-000000000d21', 1, '0000000a-0000-0000-0000-000000000d11', '0000000a-0000-0000-0000-000000000d01', 'RTR_DONE'),
  ('0000000a-0000-0000-0000-000000000d22', 1, '0000000a-0000-0000-0000-000000000d11', '0000000a-0000-0000-0000-000000000d02', 'RTR_DONE'),
  ('0000000a-0000-0000-0000-000000000d23', 1, '0000000a-0000-0000-0000-000000000d11', '0000000a-0000-0000-0000-000000000d03', 'RTR_DONE'),
  ('0000000a-0000-0000-0000-000000000d24', 1, '0000000a-0000-0000-0000-000000000d11', '0000000a-0000-0000-0000-000000000d04', 'RTR_DONE'),
  ('0000000a-0000-0000-0000-000000000d25', 1, '0000000a-0000-0000-0000-000000000d12', '0000000a-0000-0000-0000-000000000d01', 'RTR_DONE');
insert into ats.submission (id, organization_id, application_id, vendor_id, status, sent_at, idempotency_key)
values ('0000000a-0000-0000-0000-000000000d34', 1, '0000000a-0000-0000-0000-000000000d24', '0000000a-0000-0000-0000-000000000001',
        'SENT', now() - interval '200 days', '0000000a-0000-0000-0000-000000000df4');

-- sign + prepare through the real commands; returns the READY submission id
create function g1_test.ready98(p_app uuid) returns uuid language plpgsql as $$
declare u uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; r jsonb;
begin
  perform g1_test.run(u, format($q$select ats.fn_sign_rtr('%s','v1',repeat('a',64),'Dup','TYPED_NAME',repeat('b',64))$q$, p_app));
  r := g1_test.run(u, format($q$select ats.fn_prepare_submission('%s',1,'0000000a-0000-0000-0000-000000000001','0000000a-0000-0000-0000-000000000003',100,60)$q$, p_app));
  if r->'entity'->>'status' <> 'READY' then raise exception 'not READY: %', r; end if;
  return (r->'entity'->>'id')::uuid;
end $$;
create function g1_test.send98(p_sub uuid) returns void language plpgsql as $$
declare r jsonb;
begin
  r := g1_test.run('aaaaaaaa-0000-0000-0000-000000000001', format($q$select ats.fn_send_submission('%s',%s,gen_random_uuid())$q$,
                   p_sub, (select revision from ats.submission where id = p_sub)));
  if r->'entity'->>'status' <> 'SENT' then raise exception 'not SENT: %', r; end if;
end $$;
create function g1_test.state98() returns text language sql as $$
  select g1_test.h('submission') || (select count(*) from ats.audit_event)::text
$$;
create function g1_test.srev(p_sub uuid) returns int language sql as $$ select revision from ats.submission where id = p_sub $$;
grant execute on all functions in schema g1_test to authenticated, anon;

do $$
declare v uuid;
begin
  v := g1_test.ready98('0000000a-0000-0000-0000-000000000d21'); perform g1_test.send98(v); insert into g1_test.ids values ('d1sub', v);
  v := g1_test.ready98('0000000a-0000-0000-0000-000000000d25'); perform g1_test.send98(v); insert into g1_test.ids values ('e1sub', v);
  v := g1_test.ready98('0000000a-0000-0000-0000-000000000d22'); insert into g1_test.ids values ('d2sub', v);
end $$;

-- @test d98_duplicates_same_candidate_window_and_requisition
-- Target D2 (O2, vendor A): same_vendor and same_client = [D1] (the 200-day-old D4 is outside the window; E1 is another
-- candidate; D2's own READY submission is its own application). same_requisition = [D1, D4] (no window, trimmed ref).
-- Target D3 (O3, other client, no ref): same_vendor [D1], others empty. No vendor: same_vendor empty.
-- Each item has exactly five keys and no rate; nothing is written.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  d1 text := (select submission_number from ats.submission where id = (select id from g1_test.ids where k = 'd1sub'));
  d4 text := (select submission_number from ats.submission where id = '0000000a-0000-0000-0000-000000000d34');
  v_s text := g1_test.state98();
  r jsonb;
begin
  r := g1_test.run(u, $q$select ats.fn_check_submission_duplicates('0000000a-0000-0000-0000-000000000d22','0000000a-0000-0000-0000-000000000001')$q$);
  if (r->>'window_days')::int <> 180 then raise exception 'window %', r; end if;
  if (select array_agg(e->>'submission_number' order by o) from jsonb_array_elements(r->'same_vendor') with ordinality x(e, o)) is distinct from array[d1]
     or (select array_agg(e->>'submission_number' order by o) from jsonb_array_elements(r->'same_client') with ordinality x(e, o)) is distinct from array[d1]
     or (select array_agg(e->>'submission_number' order by o) from jsonb_array_elements(r->'same_requisition') with ordinality x(e, o)) is distinct from array[d1, d4] then
    raise exception 'D2 duplicates %', r;
  end if;
  if exists (select 1 from jsonb_array_elements(r->'same_vendor' || r->'same_client' || r->'same_requisition') e
              where (select array_agg(k order by k) from jsonb_object_keys(e) k) is distinct from array['opening_code','sent_at','status','submission_number','vendor_name']
                 or e->>'vendor_name' <> 'Vendor A') then
    raise exception 'item shape %', r;
  end if;
  if r::text ~* 'rate|payload|recipient' then raise exception 'duplicate check leaks %', r; end if;

  r := g1_test.run(u, $q$select ats.fn_check_submission_duplicates('0000000a-0000-0000-0000-000000000d23','0000000a-0000-0000-0000-000000000001')$q$);
  if jsonb_array_length(r->'same_vendor') <> 1 or r->'same_vendor'->0->>'submission_number' <> d1
     or r->'same_client' <> '[]'::jsonb or r->'same_requisition' <> '[]'::jsonb then raise exception 'D3 duplicates %', r; end if;

  r := g1_test.run(u, $q$select ats.fn_check_submission_duplicates('0000000a-0000-0000-0000-000000000d22',null)$q$);
  if r->'same_vendor' <> '[]'::jsonb or jsonb_array_length(r->'same_client') <> 1 then raise exception 'no-vendor duplicates %', r; end if;
  if g1_test.state98() <> v_s then raise exception 'duplicate check wrote something'; end if;
end $$;
select 'PASS: d98_duplicates_same_candidate_window_and_requisition';

-- @test d98_duplicates_guards
-- ATS_SUBMISSION READ is enough (e_submission); no grant 42501; must-change 42501; org B and an unknown application P0002.
do $$
begin
  perform g1_test.run('aaaaaaaa-0000-0000-0000-0000000000e2', $q$select ats.fn_check_submission_duplicates('0000000a-0000-0000-0000-000000000d22','0000000a-0000-0000-0000-000000000001')$q$);
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000002', $q$select ats.fn_check_submission_duplicates('0000000a-0000-0000-0000-000000000d22',null)$q$, '42501');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000003', $q$select ats.fn_check_submission_duplicates('0000000a-0000-0000-0000-000000000d22',null)$q$, '42501');
  perform g1_test.x('bbbbbbbb-0000-0000-0000-000000000001', $q$select ats.fn_check_submission_duplicates('0000000a-0000-0000-0000-000000000d22',null)$q$, 'P0002');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000001', $q$select ats.fn_check_submission_duplicates('0000000a-0000-0000-0000-0000000009ff',null)$q$, 'P0002');
end $$;
select 'PASS: d98_duplicates_guards';

-- @test m98_set_message_normalizes_audits_ids_only_and_replays
-- CC trimmed, lower-cased, de-duplicated and sorted; subject and cover trimmed; revision + 1; the returned entity has no
-- rate key; one SUBMISSION/SUBMISSION_MESSAGE_SET audit row with ids + flag only (no address, subject or letter).
-- The same values again (other order and case) are replayed = true and write nothing.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  v_sub uuid := (select id from g1_test.ids where k = 'd2sub');
  v_rev int := g1_test.srev(v_sub);
  r jsonb; a ats.audit_event; v_s text;
begin
  r := g1_test.run(u, format($q$select ats.fn_set_submission_message('%s',%s,array['B@X.test',' a@x.test ','b@x.test'],' Hello vendor ','COVER-SECRET-98')$q$, v_sub, v_rev));
  if r->>'replayed' <> 'false' or (r->>'revision')::int <> v_rev + 1 or (r->'entity') ? 'bill_rate' or (r->'entity') ? 'pay_rate' then raise exception 'set %', r; end if;
  if (select (cc_emails, subject, cover_letter) from ats.submission where id = v_sub)
     is distinct from (array['a@x.test','b@x.test'], 'Hello vendor'::text, 'COVER-SECRET-98'::text) then
    raise exception 'stored message %', (select to_jsonb(s) from (select cc_emails, subject, cover_letter from ats.submission where id = v_sub) s);
  end if;
  a := g1_test.audit1(r, 'SUBMISSION', 'SUBMISSION_MESSAGE_SET', array['application_id','message_changed','submission_id'], 'COVER-SECRET-98');
  if to_jsonb(a)::text ~ '(a@x\.test|Hello vendor)' then raise exception 'message content in audit row %', a; end if;

  v_s := g1_test.state98();
  r := g1_test.run(u, format($q$select ats.fn_set_submission_message('%s',%s,array['b@x.test','A@X.TEST'],'Hello vendor','COVER-SECRET-98 ')$q$, v_sub, v_rev + 1));
  if r->>'replayed' <> 'true' then raise exception 'replay %', r; end if;
  if g1_test.state98() <> v_s then raise exception 'replay wrote something'; end if;
end $$;
select 'PASS: m98_set_message_normalizes_audits_ids_only_and_replays';

-- @test m98_message_columns_readable_rates_not
-- What the UI needs: an ATS_SUBMISSION reader selects cc_emails / subject / cover_letter directly; bill_rate and pay_rate
-- stay unreadable (42501).
do $$
declare
  v_sub uuid := (select id from g1_test.ids where k = 'd2sub');
  r jsonb;
begin
  r := g1_test.run('aaaaaaaa-0000-0000-0000-0000000000e2', format($q$select to_jsonb(s) from (select cc_emails, subject, cover_letter from ats.submission where id = '%s') s$q$, v_sub));
  if r is distinct from jsonb_build_object('cc_emails', jsonb_build_array('a@x.test','b@x.test'), 'subject', 'Hello vendor', 'cover_letter', 'COVER-SECRET-98') then
    raise exception 'reader saw %', r;
  end if;
  perform g1_test.x('aaaaaaaa-0000-0000-0000-0000000000e2', $q$select bill_rate from ats.submission limit 1$q$, '42501');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000001', $q$select pay_rate from ats.submission limit 1$q$, '42501');
end $$;
select 'PASS: m98_message_columns_readable_rates_not';

-- @test m98_set_message_refusals_write_nothing
-- READ-only 42501; no grant 42501; org B P0002; stale revision 40001; 6 CC, a bad address, a null list, a null entry,
-- a 201-character subject and an 8001-character letter 23514; a SENT submission 55000. The table CHECK also stops a
-- direct sixth address (23514).
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  v_sub uuid := (select id from g1_test.ids where k = 'd2sub');
  v_sent uuid := (select id from g1_test.ids where k = 'd1sub');
  v_rev int := g1_test.srev(v_sub);
  v_s text := g1_test.state98();
  q text := $q$select ats.fn_set_submission_message('%s',%s,%s,%s,%s)$q$;
begin
  perform g1_test.x('aaaaaaaa-0000-0000-0000-0000000000e2', format(q, v_sub, v_rev, $a$'{}'::text[]$a$, 'null', 'null'), '42501');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000002', format(q, v_sub, v_rev, $a$'{}'::text[]$a$, 'null', 'null'), '42501');
  perform g1_test.x('bbbbbbbb-0000-0000-0000-000000000001', format(q, v_sub, v_rev, $a$'{}'::text[]$a$, 'null', 'null'), 'P0002');
  perform g1_test.x(u, format(q, v_sub, v_rev + 3, $a$'{}'::text[]$a$, 'null', 'null'), '40001');
  -- the function's own message: the table CHECK would also give 23514, which would hide a weakened function limit
  if g1_test.x(u, format(q, v_sub, v_rev, $a$array['1@x.test','2@x.test','3@x.test','4@x.test','5@x.test','6@x.test']$a$, 'null', 'null'), '23514')
     not like '%At most 5 CC addresses.%' then raise exception 'six addresses not refused by the function'; end if;
  perform g1_test.x(u, format(q, v_sub, v_rev, $a$array['nope']$a$, 'null', 'null'), '23514');
  perform g1_test.x(u, format(q, v_sub, v_rev, 'null::text[]', 'null', 'null'), '23514');
  perform g1_test.x(u, format(q, v_sub, v_rev, $a$array['a@x.test', null]$a$, 'null', 'null'), '23514');
  perform g1_test.x(u, format(q, v_sub, v_rev, $a$'{}'::text[]$a$, $a$repeat('s', 201)$a$, 'null'), '23514');
  perform g1_test.x(u, format(q, v_sub, v_rev, $a$'{}'::text[]$a$, 'null', $a$repeat('c', 8001)$a$), '23514');
  perform g1_test.x(u, format(q, v_sent, g1_test.srev(v_sent), $a$'{}'::text[]$a$, $a$'late'$a$, 'null'), '55000');
  if g1_test.state98() <> v_s then raise exception 'a refused set wrote something'; end if;
  begin
    update ats.submission set cc_emails = array['1@x','2@x','3@x','4@x','5@x','6@x'] where id = v_sub;
    raise exception 'table CHECK let six addresses in';
  exception when check_violation then null;
  end;
end $$;
select 'PASS: m98_set_message_refusals_write_nothing';

-- @test m98_set_message_blank_clears
-- An empty list, an empty subject and a blank letter clear the message (subject and letter become NULL).
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  v_sub uuid := (select id from g1_test.ids where k = 'd2sub');
  r jsonb;
begin
  r := g1_test.run(u, format($q$select ats.fn_set_submission_message('%s',%s,'{}'::text[],'','   ')$q$, v_sub, g1_test.srev(v_sub)));
  if r->>'replayed' <> 'false' then raise exception 'clear %', r; end if;
  if (select (cc_emails, subject, cover_letter) from ats.submission where id = v_sub) is distinct from ('{}'::text[], null::text, null::text) then
    raise exception 'not cleared';
  end if;
  -- leave a message stored so the rollback's "messages lost" NOTICE path runs
  perform g1_test.run(u, format($q$select ats.fn_set_submission_message('%s',%s,'{}'::text[],'Kept subject',null)$q$, v_sub, g1_test.srev(v_sub)));
end $$;
select 'PASS: m98_set_message_blank_clears';

-- the rollback tests compare every audit row against this
create table g1_test.audit_snap98 as
select count(*) n, md5(string_agg(to_jsonb(e)::text, ',' order by id)) h from ats.audit_event e;
