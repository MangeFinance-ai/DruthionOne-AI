-- TEST ONLY — 100 scratch database ${DB}_g6, after 98 + the pre-100 snapshot and 100_ats_retrieved_jobs_PROPOSED.sql + its VERIFY. Reuses
-- the g1_test helpers (ats_vendor_list_test.sql: t_as, x, run, n; ats_rtr_revoke_quota_release_test.sql: ids, h). One DO block per test, then
-- `select 'PASS: <name>'`. STUB platform helpers. Users (10_fixtures.sql + ats_vendor_list_test.sql):
--   recruiter  aaaaaaaa-0000-0000-0000-000000000001  org 1, every ATS grant     reader  aaaaaaaa-0000-0000-0000-0000000000e3  org 1, ATS_OPENING READ only
--   vendor     aaaaaaaa-0000-0000-0000-0000000000e1  org 1, ATS_VENDOR READ only   nogrant aaaaaaaa-0000-0000-0000-000000000002  org 1, no grants
--   mustchange aaaaaaaa-0000-0000-0000-000000000003  org 1, full grants, must change password   orgb bbbbbbbb-0000-0000-0000-000000000001  org 2
create function g1_test.state100() returns text language sql as $$
  select g1_test.h('job_source') || g1_test.h('retrieved_job')
$$;
grant execute on all functions in schema g1_test to authenticated, anon;

-- @test r100_guards_write_nothing
-- Both commands need ATS_OPENING CREATE: a reader, a vendor-only reader, a user with no grant and a must-change-password session are all 42501.
-- A nonexistent source and another organization's source are P0002. Nothing is written.
do $$
declare
  v_s text := g1_test.state100();
  u uuid;
begin
  foreach u in array array['aaaaaaaa-0000-0000-0000-0000000000e3', 'aaaaaaaa-0000-0000-0000-0000000000e1', 'aaaaaaaa-0000-0000-0000-000000000002', 'aaaaaaaa-0000-0000-0000-000000000003']::uuid[] loop
    perform g1_test.x(u, $q$select ats.fn_retrieval_plan()$q$, '42501');
    perform g1_test.x(u, $q$select ats.fn_stage_retrieved_jobs('0000000a-0000-0000-0000-0000000009ff','[]'::jsonb,null)$q$, '42501');
  end loop;
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000001', $q$select ats.fn_stage_retrieved_jobs('0000000a-0000-0000-0000-0000000009ff','[]'::jsonb,null)$q$, 'P0002');
  if g1_test.state100() <> v_s then raise exception 'a refused call wrote something'; end if;
end $$;
select 'PASS: r100_guards_write_nothing';

-- @test r100_sources_rls_and_column_grants
-- The recruiter adds https sources; http, a bare host with no scheme and a 501-character URL are refused (23514); a source for another
-- organization is refused by RLS (42501); a duplicate URL is 23505. A reader sees sources but cannot add one. Only label / is_active can be
-- changed (not url, not last_run_at, not organization_id); org B sees nothing. No client DELETE.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  r uuid := 'aaaaaaaa-0000-0000-0000-0000000000e3';
begin
  perform g1_test.run(u, $q$with i as (insert into ats.job_source (organization_id, label, url) values (1, 'Alpha feed', 'https://jobs.alpha.test/feed.xml') returning id) select to_jsonb(i) from i$q$);
  perform g1_test.run(u, $q$with i as (insert into ats.job_source (organization_id, label, url) values (1, 'Beta page', 'https://careers.beta.test/openings') returning id) select to_jsonb(i) from i$q$);
  perform g1_test.run(u, $q$with i as (insert into ats.job_source (organization_id, label, url, is_active) values (1, 'Gamma (off)', 'https://careers.gamma.test/', false) returning id) select to_jsonb(i) from i$q$);
  perform g1_test.x(u, $q$insert into ats.job_source (organization_id, label, url) values (1, 'Plain', 'http://insecure.test/feed')$q$, '23514');
  perform g1_test.x(u, $q$insert into ats.job_source (organization_id, label, url) values (1, 'Bare', 'jobs.nowhere.test/feed')$q$, '23514');
  perform g1_test.x(u, $q$insert into ats.job_source (organization_id, label, url) values (1, 'Long', 'https://long.test/' || repeat('a', 490))$q$, '23514');
  perform g1_test.x(u, $q$insert into ats.job_source (organization_id, label, url) values (1, ' ', 'https://blank.test/')$q$, '23514');
  perform g1_test.x(u, $q$insert into ats.job_source (organization_id, label, url) values (2, 'Other org', 'https://other.test/')$q$, '42501');
  perform g1_test.x(u, $q$insert into ats.job_source (organization_id, label, url) values (1, 'Dup', 'https://jobs.alpha.test/feed.xml')$q$, '23505');
  perform g1_test.x(r, $q$insert into ats.job_source (organization_id, label, url) values (1, 'Reader add', 'https://reader.test/')$q$, '42501');
  if g1_test.n(r, $q$select 1 from ats.job_source$q$) <> 3 then raise exception 'reader should see the 3 sources'; end if;
  if g1_test.n('bbbbbbbb-0000-0000-0000-000000000001', $q$select 1 from ats.job_source$q$) <> 0 then raise exception 'org B saw org A sources'; end if;
  if g1_test.n('aaaaaaaa-0000-0000-0000-000000000002', $q$select 1 from ats.job_source$q$) <> 0 then raise exception 'a user without a grant saw sources'; end if;
  perform g1_test.x(u, $q$update ats.job_source set url = 'https://evil.test/' where label = 'Alpha feed'$q$, '42501');
  perform g1_test.x(u, $q$update ats.job_source set last_run_at = null, last_count = 99 where label = 'Alpha feed'$q$, '42501');
  perform g1_test.x(u, $q$update ats.job_source set organization_id = 2 where label = 'Alpha feed'$q$, '42501');
  if g1_test.n(u, $q$update ats.job_source set label = 'Alpha feed (renamed)' where label = 'Alpha feed'$q$) <> 1 then raise exception 'rename failed'; end if;
  if g1_test.n(r, $q$update ats.job_source set label = 'Reader rename' where label like 'Beta%'$q$) <> 0 then raise exception 'a reader changed a source'; end if;
  perform g1_test.x(u, $q$delete from ats.job_source$q$, '42501');
  insert into g1_test.ids select 'src_alpha', id from ats.job_source where url = 'https://jobs.alpha.test/feed.xml';
  insert into g1_test.ids select 'src_beta', id from ats.job_source where url = 'https://careers.beta.test/openings';
  insert into g1_test.ids select 'src_gamma', id from ats.job_source where url = 'https://careers.gamma.test/';
end $$;
select 'PASS: r100_sources_rls_and_column_grants';

-- @test r100_plan_claims_rate_limits_and_skips_inactive
-- The plan returns the two ACTIVE sources (not the switched-off one) and stamps last_run_at; an immediate second plan returns none (60 s
-- limit) but still reports 2 active sources; after the stamp is 61 s old they come back. At most 10 sources per plan.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  r jsonb; v_gamma uuid := (select id from g1_test.ids where k = 'src_gamma');
begin
  r := g1_test.run(u, $q$select ats.fn_retrieval_plan()$q$);
  if (r->>'active_sources')::int <> 2 or jsonb_array_length(r->'sources') <> 2 then raise exception 'first plan %', r; end if;
  if (select array_agg(s->>'label' order by s->>'label') from jsonb_array_elements(r->'sources') s) is distinct from array['Alpha feed (renamed)', 'Beta page'] then raise exception 'plan sources %', r; end if;
  if exists (select 1 from jsonb_array_elements(r->'sources') s where (select array_agg(k order by k) from jsonb_object_keys(s) k) is distinct from array['id','label','url']) then raise exception 'plan source shape %', r; end if;
  if (select last_run_at from ats.job_source where id = v_gamma) is not null then raise exception 'an inactive source was claimed'; end if;
  r := g1_test.run(u, $q$select ats.fn_retrieval_plan()$q$);
  if jsonb_array_length(r->'sources') <> 0 or (r->>'active_sources')::int <> 2 then raise exception 'second plan should be empty %', r; end if;
  update ats.job_source set last_run_at = now() - interval '61 seconds' where organization_id = 1;
  if jsonb_array_length(g1_test.run(u, $q$select ats.fn_retrieval_plan()$q$)->'sources') <> 2 then raise exception 'sources did not come back after 61 s'; end if;
  insert into ats.job_source (organization_id, label, url) select 1, 'Bulk ' || n, 'https://bulk.test/' || n from generate_series(1, 12) n;
  update ats.job_source set last_run_at = null where organization_id = 1;
  if jsonb_array_length(g1_test.run(u, $q$select ats.fn_retrieval_plan()$q$)->'sources') <> 10 then raise exception 'plan is not capped at 10'; end if;
  delete from ats.job_source where label like 'Bulk %';
  update ats.job_source set last_run_at = null where organization_id = 1;
end $$;
select 'PASS: r100_plan_claims_rate_limits_and_skips_inactive';

-- @test r100_stage_validates_trims_and_dedupes
-- Valid job kept in full. Bad email / phone with letters / http link / bad date are dropped to NULL, not fatal. No title, no key and a
-- non-object element are skipped. A 300-character title is cut to 200. The email is lower-cased. A second stage of the same key refreshes
-- a QUEUED row (new title) without a second row; a DISCARDED row is left alone (counted as skipped). The source gets its run result.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  v_src uuid := (select id from g1_test.ids where k = 'src_alpha');
  r jsonb; j ats.retrieved_job;
begin
  r := g1_test.run(u, format($q$select ats.fn_stage_retrieved_jobs('%s', %L::jsonb, null)$q$, v_src, jsonb_build_array(
    jsonb_build_object('external_key', 'https://jobs.alpha.test/1', 'title', ' Senior Java Developer ', 'location', 'Dallas, TX', 'description', 'Great role',
                       'posted_at', '2026-11-10T09:00:00Z', 'source_url', 'https://jobs.alpha.test/1', 'vendor_name', 'Alpha Staffing', 'vendor_phone', '+1 (214) 555-0100 x12', 'vendor_email', 'Recruiter@Alpha.TEST'),
    jsonb_build_object('external_key', 'https://jobs.alpha.test/2', 'title', 'QA Engineer', 'vendor_email', 'not-an-email', 'vendor_phone', 'call me maybe', 'source_url', 'http://insecure.test/2', 'posted_at', '2026-13-45'),
    jsonb_build_object('external_key', 'https://jobs.alpha.test/3', 'title', repeat('T', 300)),
    jsonb_build_object('external_key', 'https://jobs.alpha.test/4'),
    jsonb_build_object('title', 'No key'),
    to_jsonb('just a string'::text))));
  if (r->>'inserted')::int <> 3 or (r->>'refreshed')::int <> 0 or (r->>'skipped')::int <> 3 then raise exception 'first stage %', r; end if;
  select * into j from ats.retrieved_job where external_key = 'https://jobs.alpha.test/1';
  if (j.title, j.location, j.vendor_name, j.vendor_phone, j.vendor_email, j.source_url, j.status, j.retrieved_by)
     is distinct from ('Senior Java Developer', 'Dallas, TX', 'Alpha Staffing', '+1 (214) 555-0100 x12', 'recruiter@alpha.test', 'https://jobs.alpha.test/1', 'QUEUED', u)
     or j.posted_at is distinct from '2026-11-10T09:00:00Z'::timestamptz or j.expires_at < now() + interval '13 days' then
    raise exception 'job 1 stored as %', to_jsonb(j);
  end if;
  select * into j from ats.retrieved_job where external_key = 'https://jobs.alpha.test/2';
  if (j.vendor_email, j.vendor_phone, j.source_url, j.posted_at) is distinct from (null::text, null::text, null::text, null::timestamptz) then raise exception 'job 2 kept bad values %', to_jsonb(j); end if;
  if (select char_length(title) from ats.retrieved_job where external_key = 'https://jobs.alpha.test/3') <> 200 then raise exception 'long title not cut'; end if;
  if (select (last_status, last_count, last_error) from ats.job_source where id = v_src) is distinct from ('OK'::text, 3, null::text) then raise exception 'source result not stamped'; end if;

  update ats.retrieved_job set status = 'DISCARDED' where external_key = 'https://jobs.alpha.test/2';
  r := g1_test.run(u, format($q$select ats.fn_stage_retrieved_jobs('%s', %L::jsonb, null)$q$, v_src, jsonb_build_array(
    jsonb_build_object('external_key', 'https://jobs.alpha.test/1', 'title', 'Senior Java Developer (updated)'),
    jsonb_build_object('external_key', 'https://jobs.alpha.test/2', 'title', 'QA Engineer again'))));
  if (r->>'inserted')::int <> 0 or (r->>'refreshed')::int <> 1 or (r->>'skipped')::int <> 1 then raise exception 'second stage %', r; end if;
  if (select count(*) from ats.retrieved_job where external_key = 'https://jobs.alpha.test/1') <> 1 then raise exception 'duplicate row'; end if;
  if (select title from ats.retrieved_job where external_key = 'https://jobs.alpha.test/1') <> 'Senior Java Developer (updated)' then raise exception 'queued row not refreshed'; end if;
  if (select (title, status) from ats.retrieved_job where external_key = 'https://jobs.alpha.test/2') is distinct from ('QA Engineer'::text, 'DISCARDED'::text) then raise exception 'a discarded row was resurrected'; end if;

  r := g1_test.run(u, format($q$select ats.fn_stage_retrieved_jobs('%s', '[]'::jsonb, 'The feed could not be read.')$q$, v_src));
  if (select (last_status, last_error, last_count) from ats.job_source where id = v_src) is distinct from ('ERROR'::text, 'The feed could not be read.'::text, 0) then raise exception 'error not stamped'; end if;
  insert into g1_test.ids select 'job1', id from ats.retrieved_job where external_key = 'https://jobs.alpha.test/1';
  insert into g1_test.ids select 'job3', id from ats.retrieved_job where external_key = 'https://jobs.alpha.test/3';
end $$;
select 'PASS: r100_stage_validates_trims_and_dedupes';

-- @test r100_stage_refusals_write_nothing
-- Not a list 23514; 101 jobs 23514; another organization's source P0002 (org B user, org A source id); a full queue 55000. Nothing is written.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  v_src uuid := (select id from g1_test.ids where k = 'src_alpha');
  v_s text := g1_test.state100();
begin
  perform g1_test.x(u, format($q$select ats.fn_stage_retrieved_jobs('%s', '{"title":"x"}'::jsonb, null)$q$, v_src), '23514');
  perform g1_test.x(u, format($q$select ats.fn_stage_retrieved_jobs('%s', null, null)$q$, v_src), '23514');
  perform g1_test.x(u, format($q$select ats.fn_stage_retrieved_jobs('%s', (select jsonb_agg(jsonb_build_object('external_key', 'k' || n, 'title', 't')) from generate_series(1, 101) n), null)$q$, v_src), '23514');
  perform g1_test.x('bbbbbbbb-0000-0000-0000-000000000001', format($q$select ats.fn_stage_retrieved_jobs('%s', '[]'::jsonb, null)$q$, v_src), 'P0002');
  if g1_test.state100() <> v_s then raise exception 'a refused stage wrote something'; end if;
  insert into ats.retrieved_job (organization_id, source_id, external_key, title) select 1, v_src, 'fill-' || n, 'Filler' from generate_series(1, 990) n;
  v_s := g1_test.state100();
  perform g1_test.x(u, format($q$select ats.fn_stage_retrieved_jobs('%s', (select jsonb_agg(jsonb_build_object('external_key', 'over' || n, 'title', 't')) from generate_series(1, 20) n), null)$q$, v_src), '55000');
  if g1_test.state100() <> v_s then raise exception 'a refused full-queue stage wrote something'; end if;
  delete from ats.retrieved_job where external_key like 'fill-%';
end $$;
select 'PASS: r100_stage_refusals_write_nothing';

-- @test r100_queue_visibility_dismiss_and_no_other_writes
-- A reader sees queued jobs with the vendor contact; org B and a no-grant user see none. Dismiss = UPDATE status to DISCARDED by a user with
-- ATS_OPENING UPDATE (1 row); the reader cannot (0 rows); a discarded job cannot be put back (0 rows) and a queued one cannot be set to anything
-- but DISCARDED (42501); no other column can be changed (42501);
-- no client INSERT (42501) or DELETE (42501).
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  r uuid := 'aaaaaaaa-0000-0000-0000-0000000000e3';
  v_job uuid := (select id from g1_test.ids where k = 'job1');
  v_job3 uuid := (select id from g1_test.ids where k = 'job3');
begin
  if g1_test.n(r, $q$select 1 from ats.retrieved_job where status = 'QUEUED'$q$) <> 2 then raise exception 'reader should see the 2 queued jobs'; end if;
  if g1_test.run(r, format($q$select to_jsonb(j) - 'id' - 'organization_id' - 'source_id' - 'retrieved_at' - 'last_seen_at' - 'expires_at' - 'retrieved_by' - 'posted_at' - 'description' - 'external_key' from ats.retrieved_job j where id = '%s'$q$, v_job))
     is distinct from jsonb_build_object('title', 'Senior Java Developer (updated)', 'location', null, 'source_url', null, 'vendor_name', null, 'vendor_phone', null, 'vendor_email', null, 'status', 'QUEUED') then
    raise exception 'reader row shape';
  end if;
  if g1_test.n('bbbbbbbb-0000-0000-0000-000000000001', $q$select 1 from ats.retrieved_job$q$) <> 0 then raise exception 'org B saw the queue'; end if;
  if g1_test.n('aaaaaaaa-0000-0000-0000-000000000002', $q$select 1 from ats.retrieved_job$q$) <> 0 then raise exception 'a user without a grant saw the queue'; end if;
  if g1_test.n(r, format($q$update ats.retrieved_job set status = 'DISCARDED' where id = '%s'$q$, v_job)) <> 0 then raise exception 'a reader dismissed a job'; end if;
  perform g1_test.x(u, format($q$update ats.retrieved_job set vendor_email = 'x@evil.test' where id = '%s'$q$, v_job), '42501');
  perform g1_test.x(u, format($q$update ats.retrieved_job set title = 'Changed', status = 'DISCARDED' where id = '%s'$q$, v_job), '42501');
  perform g1_test.x(u, $q$insert into ats.retrieved_job (organization_id, source_id, external_key, title) select 1, id, 'direct', 'Direct' from ats.job_source limit 1$q$, '42501');
  perform g1_test.x(u, $q$delete from ats.retrieved_job$q$, '42501');
  if g1_test.n(u, format($q$update ats.retrieved_job set status = 'DISCARDED' where id = '%s'$q$, v_job)) <> 1 then raise exception 'dismiss failed'; end if;
  if g1_test.n(u, format($q$update ats.retrieved_job set status = 'QUEUED' where id = '%s'$q$, v_job)) <> 0 then raise exception 'a discarded job was put back'; end if;
  perform g1_test.x(u, format($q$update ats.retrieved_job set status = 'QUEUED' where id = '%s'$q$, v_job3), '42501');   -- QUEUED -> QUEUED is not a dismissal (policy check)
end $$;
select 'PASS: r100_queue_visibility_dismiss_and_no_other_writes';

-- @test r100_expired_rows_hidden_then_purged
-- A row past expires_at is invisible to readers at once, and the next plan deletes it (and only expired rows).
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  v_job3 uuid := (select id from g1_test.ids where k = 'job3');
  v_total bigint := (select count(*) from ats.retrieved_job);
begin
  update ats.retrieved_job set expires_at = now() - interval '1 minute' where id = v_job3;
  if g1_test.n(u, format($q$select 1 from ats.retrieved_job where id = '%s'$q$, v_job3)) <> 0 then raise exception 'an expired job is visible'; end if;
  perform g1_test.run(u, $q$select ats.fn_retrieval_plan()$q$);
  if exists (select 1 from ats.retrieved_job where id = v_job3) then raise exception 'the expired job was not purged'; end if;
  if (select count(*) from ats.retrieved_job) <> v_total - 1 then raise exception 'the purge removed more than the expired row'; end if;
end $$;
select 'PASS: r100_expired_rows_hidden_then_purged';

-- the rollback test compares queue and source rows against this
create table g1_test.audit_snap100 as
select (select count(*) from ats.audit_event) n, (select md5(string_agg(to_jsonb(e)::text, ',' order by id)) from ats.audit_event e) h;
