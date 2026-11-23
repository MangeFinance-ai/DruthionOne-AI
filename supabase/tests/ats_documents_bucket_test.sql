-- TEST ONLY — 95 scratch database ${DB}_g3, after 95_ats_documents_bucket_PROPOSED.sql (reuses the g1_test helpers, users and
-- fixtures; the storage layer is tests/06_stub_storage.sql, so RLS on storage.objects is real but Storage's HTTP layer is not).
-- One DO block per test, then `select 'PASS: <name>'`. Users: -0001 recruiter (all grants), -0002 no grants, -0003 must-change,
-- -00e6 ATS_INTERVIEW READ+CREATE only, bbbbbbbb-...-0001 org 2 (all grants).
-- Fixtures used: candidate ...0021 (org 1), candidate 0000000b-...-0021 (org 2), application ...032 (org 1), org 1's first RTR.
-- Candidate path: 1/0000000a-0000-0000-0000-000000000021/RESUME/cv.pdf ; RTR path: 1/rtr/0000000a-0000-0000-0000-000000000032/e.pdf

create function g1_test.put(p_uid uuid, p_name text) returns text language plpgsql as $$
begin
  return g1_test.err(p_uid, format($q$insert into storage.objects (bucket_id, name) values ('ats-documents', %L)$q$, p_name));
end $$;
create function g1_test.seen(p_uid uuid, p_name text) returns bigint language plpgsql as $$
declare c bigint;
begin
  perform g1_test.t_as(p_uid);
  select count(*) into c from storage.objects where bucket_id = 'ats-documents' and name = p_name;
  perform g1_test.t_admin();
  return c;
end $$;
grant execute on all functions in schema g1_test to authenticated, anon;

-- @test a95_upload_rules
-- Insert needs: the first path part = caller's organization; exactly three folders; a candidate (or application) of that
-- organization; a doc_type folder from the eight; ATS_CANDIDATE CREATE (or ATS_PIPELINE UPDATE for rtr). Everything else is an
-- RLS violation (42501). Another bucket has no policy at all.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  c text := '0000000a-0000-0000-0000-000000000021';
  n bigint := (select count(*) from storage.objects);
begin
  if g1_test.put(u, '1/' || c || '/RESUME/cv.pdf') <> 'OK' then raise exception 'recruiter upload refused: %', g1_test.put(u, '1/' || c || '/RESUME/cv2.pdf'); end if;
  if g1_test.put(u, '1/rtr/0000000a-0000-0000-0000-000000000032/e.pdf') <> 'OK' then raise exception 'rtr evidence upload refused'; end if;
  if (select count(*) from storage.objects) <> n + 2 then raise exception 'setup: expected two new objects'; end if;
  n := (select count(*) from storage.objects);
  perform g1_test.x(u, format($q$insert into storage.objects (bucket_id, name) values ('ats-documents', %L)$q$, '2/' || c || '/RESUME/x.pdf'), '42501');            -- other org prefix
  perform g1_test.x(u, format($q$insert into storage.objects (bucket_id, name) values ('ats-documents', %L)$q$, '1/0000000b-0000-0000-0000-000000000021/RESUME/x.pdf'), '42501'); -- org 2 candidate
  perform g1_test.x(u, format($q$insert into storage.objects (bucket_id, name) values ('ats-documents', %L)$q$, '1/0000000a-0000-0000-0000-0000000009f1/RESUME/x.pdf'), '42501'); -- unknown candidate
  perform g1_test.x(u, format($q$insert into storage.objects (bucket_id, name) values ('ats-documents', %L)$q$, '1/' || c || '/SELFIE/x.pdf'), '42501');               -- bad doc type
  perform g1_test.x(u, format($q$insert into storage.objects (bucket_id, name) values ('ats-documents', %L)$q$, '1/' || c || '/x.pdf'), '42501');                      -- two parts
  perform g1_test.x(u, format($q$insert into storage.objects (bucket_id, name) values ('ats-documents', %L)$q$, '1/' || c || '/RESUME/deep/x.pdf'), '42501');           -- four folders
  perform g1_test.x(u, format($q$insert into storage.objects (bucket_id, name) values ('ats-documents', %L)$q$, '1/rtr/0000000b-0000-0000-0000-000000000031/x.pdf'), '42501'); -- org 2 application
  perform g1_test.x(u, format($q$insert into storage.objects (bucket_id, name) values ('ats-documents', %L)$q$, '1/rtr/not-a-uuid/x.pdf'), '42501');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000002', format($q$insert into storage.objects (bucket_id, name) values ('ats-documents', %L)$q$, '1/' || c || '/RESUME/y.pdf'), '42501'); -- no grants
  perform g1_test.x('aaaaaaaa-0000-0000-0000-0000000000e6', format($q$insert into storage.objects (bucket_id, name) values ('ats-documents', %L)$q$, '1/' || c || '/RESUME/y.pdf'), '42501'); -- no ATS_CANDIDATE
  perform g1_test.x('aaaaaaaa-0000-0000-0000-0000000000e6', format($q$insert into storage.objects (bucket_id, name) values ('ats-documents', %L)$q$, '1/rtr/0000000a-0000-0000-0000-000000000032/y.pdf'), '42501');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000003', format($q$insert into storage.objects (bucket_id, name) values ('ats-documents', %L)$q$, '1/' || c || '/RESUME/y.pdf'), '42501'); -- must change password
  perform g1_test.x('bbbbbbbb-0000-0000-0000-000000000001', format($q$insert into storage.objects (bucket_id, name) values ('ats-documents', %L)$q$, '1/' || c || '/RESUME/y.pdf'), '42501'); -- org 2 into org 1
  perform g1_test.x(null, format($q$insert into storage.objects (bucket_id, name) values ('ats-documents', %L)$q$, '1/' || c || '/RESUME/y.pdf'), '42501');                 -- no session
  insert into storage.buckets (id, name) values ('other', 'other');
  perform g1_test.x(u, format($q$insert into storage.objects (bucket_id, name) values ('other', %L)$q$, '1/' || c || '/RESUME/z.pdf'), '42501');
  if (select count(*) from storage.objects) <> n then raise exception 'a refused upload stored an object'; end if;
end $$;
select 'PASS: a95_upload_rules';

-- @test a95_read_only_registered_objects
-- An uploaded object nobody registered is unreadable. Registered by an ats.candidate_document row (org 1) it becomes readable
-- to ATS_CANDIDATE / ATS_SUBMISSION readers of org 1 only: not to a user with no grants, not to ATS_INTERVIEW-only, not to
-- org 2 even though org 2's own row points at the same path, not under must-change-password. Same for RTR evidence.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  p1 text := '1/0000000a-0000-0000-0000-000000000021/RESUME/cv.pdf';
  p2 text := '1/rtr/0000000a-0000-0000-0000-000000000032/e.pdf';
  v_rtr uuid := (select id from ats.rtr_authorization where organization_id = 1 order by created_at limit 1);
begin
  if g1_test.seen(u, p1) <> 0 or g1_test.seen(u, p2) <> 0 then raise exception 'an unregistered object is readable'; end if;
  insert into ats.candidate_document (organization_id, candidate_id, doc_type, storage_path)
    values (1, '0000000a-0000-0000-0000-000000000021', 'RESUME', p1);
  update ats.rtr_authorization set evidence_storage_path = p2 where id = v_rtr;
  if g1_test.seen(u, p1) <> 1 or g1_test.seen(u, p2) <> 1 then raise exception 'a registered object is not readable by the recruiter'; end if;
  if g1_test.seen('aaaaaaaa-0000-0000-0000-000000000002', p1) <> 0 or g1_test.seen('aaaaaaaa-0000-0000-0000-000000000002', p2) <> 0 then raise exception 'no-grant user reads'; end if;
  if g1_test.seen('aaaaaaaa-0000-0000-0000-0000000000e6', p1) <> 0 or g1_test.seen('aaaaaaaa-0000-0000-0000-0000000000e6', p2) <> 0 then raise exception 'ATS_INTERVIEW-only user reads'; end if;
  if g1_test.seen('aaaaaaaa-0000-0000-0000-000000000003', p1) <> 0 then raise exception 'must-change-password user reads'; end if;
  if g1_test.seen('bbbbbbbb-0000-0000-0000-000000000001', p1) <> 0 then raise exception 'org 2 reads org 1'; end if;
  insert into ats.candidate_document (organization_id, candidate_id, doc_type, storage_path)
    values (2, '0000000b-0000-0000-0000-000000000021', 'RESUME', p1);
  if g1_test.seen('bbbbbbbb-0000-0000-0000-000000000001', p1) <> 0 then raise exception 'org 2 row pointing at an org 1 path opens it'; end if;
  if g1_test.seen(null, p1) <> 0 then raise exception 'no session reads'; end if;
end $$;
select 'PASS: a95_read_only_registered_objects';

-- @test a95_no_update_no_delete
-- No UPDATE and no DELETE policy: both affect zero rows (and error nothing), the object keeps its name and its row stays.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001';
  p1 text := '1/0000000a-0000-0000-0000-000000000021/RESUME/cv.pdf';
  v text := (select md5(string_agg(to_jsonb(o)::text, ',' order by id)) from storage.objects o);
begin
  if g1_test.n(u, format($q$update storage.objects set name = %L where bucket_id = 'ats-documents' and name = %L$q$, p1 || '.moved', p1)) <> 0 then raise exception 'update affected a row'; end if;
  if g1_test.n(u, $q$update storage.objects set metadata = '{}' where bucket_id = 'ats-documents'$q$) <> 0 then raise exception 'metadata update affected a row'; end if;
  if g1_test.n(u, $q$delete from storage.objects where bucket_id = 'ats-documents'$q$) <> 0 then raise exception 'delete affected a row'; end if;
  if (select md5(string_agg(to_jsonb(o)::text, ',' order by id)) from storage.objects o) <> v then raise exception 'objects changed'; end if;
  if exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and cmd in ('UPDATE', 'DELETE', 'ALL') and permissive = 'PERMISSIVE'
               and (qual like '%ats-documents%' or with_check like '%ats-documents%')) then
    raise exception 'an update/delete/all policy exists for ats-documents';
  end if;
end $$;
select 'PASS: a95_no_update_no_delete';

-- @test a95_bucket_private_and_limited
do $$
begin
  if not exists (select 1 from storage.buckets where id = 'ats-documents' and public = false and file_size_limit = 10485760 and cardinality(allowed_mime_types) = 5) then
    raise exception 'bucket settings';
  end if;
end $$;
select 'PASS: a95_bucket_private_and_limited';

-- @test a95_no_grant_widened
-- Every ats table / column / function privilege equals the pre-95 dump except the two new helper functions (postgres +
-- authenticated EXECUTE only). Nothing in schema ats changed table-wise.
do $$
declare v_diff text;
begin
  select string_agg(coalesce(a.k, b.k), ', ') into v_diff
    from g1_pre.priv() a full join g1_pre.priv95 b on a.k = b.k
   where a.acl is distinct from b.acl
     and coalesce(a.k, b.k) not in ('function ats.fn_document_object_writable(text)', 'function ats.fn_document_object_readable(text)');
  if v_diff is not null then raise exception 'privileges changed: %', v_diff; end if;
  if (select count(*) from g1_pre.priv() where k in ('function ats.fn_document_object_writable(text)', 'function ats.fn_document_object_readable(text)')
         and acl = '{postgres=X/postgres,authenticated=X/postgres} owner postgres') <> 2 then
    raise exception 'new function ACLs are not postgres + authenticated EXECUTE only';
  end if;
end $$;
select 'PASS: a95_no_grant_widened';
