-- DISPOSABLE LOCAL ASSERTIONS. Run by run_local_tests.sh after fixture + 01 + 02 + 06.
\set ON_ERROR_STOP on
create function pg_temp.as_user(u bigint, o bigint) returns void language sql as $$
  select set_config('test.user', u::text, false), set_config('test.org', o::text, false) $$;
-- expect_fail(sql, sqlstate-or-null): the statement must raise.
create function pg_temp.expect_fail(p_label text, p_sql text) returns void language plpgsql as $$
begin
  begin execute p_sql; exception when others then raise notice 'PASS (rejected) %: %', p_label, sqlerrm; return; end;
  raise exception 'FAIL %: statement succeeded but must be rejected', p_label;
end $$;
create function pg_temp.expect_count(p_label text, p_sql text, p_n bigint) returns void language plpgsql as $$
declare n bigint; begin execute p_sql into n;
  if n is distinct from p_n then raise exception 'FAIL %: expected %, got %', p_label, p_n, n; end if;
  raise notice 'PASS %: %', p_label, n; end $$;
grant execute on function pg_temp.expect_fail(text,text), pg_temp.expect_count(text,text,bigint), pg_temp.as_user(bigint,bigint) to authenticated;

insert into admin.test_grant values
  (10, 1, 'WFO_MY_RESUME', 'CREATE'), (10, 1, 'WFO_MY_RESUME', 'UPDATE'), (10, 1, 'WFO_MY_RESUME', 'READ'),
  (10, 1, 'WFO_MY_TASK', 'CREATE'), (10, 1, 'WFO_MY_TASK', 'READ'),
  (11, 1, 'WFO_HR_DOC_COMPLIANCE', 'READ'), (11, 1, 'WFO_HR_DOC_COMPLIANCE', 'APPROVE'), (11, 1, 'WFO_HR_EMPLOYEE', 'DELETE'),
  (21, 2, 'WFO_HR_DOC_COMPLIANCE', 'READ'), (21, 2, 'WFO_HR_DOC_COMPLIANCE', 'APPROVE');
insert into wfo.wfo_document_type (document_type_id, organization_id, type_code, display_name, category_code)
values ('aaaaaaaa-0000-0000-0000-000000000001', 1, 'PASSPORT', 'Passport', 'IDENTITY');

-- Minimal review function with the same shape as 05 (05 depends on 03/04, not loaded here).
create function wfo.fn_review_employee_document(p_id uuid, p_decision text, p_reason text default null)
returns void language plpgsql security definer set search_path = wfo, pg_temp as $$
declare v wfo.wfo_employee_document; begin
  if not admin.fn_has_interface_privilege_in_org(admin.fn_caller_organization_id(), array['WFO_HR_DOC_COMPLIANCE'], 'APPROVE') then raise exception 'no'; end if;
  select * into v from wfo.wfo_employee_document where employee_document_id = p_id and organization_id = admin.fn_caller_organization_id() for update;
  if not found then raise exception 'not found'; end if;
  if v.document_type_id is null or v.review_status not in ('SUBMITTED','UNDER_REVIEW') then raise exception 'not reviewable'; end if;
  update wfo.wfo_employee_document set review_status = p_decision, reviewed_by = admin.fn_caller_user_id(), reviewed_at = now(),
    rejection_reason = case when p_decision = 'REJECTED' then p_reason end where employee_document_id = p_id;
end $$;
grant execute on function wfo.fn_review_employee_document(uuid, text, text) to authenticated;

set role authenticated;

-- ---- 1. Legacy resume save, exactly as uploadMyResume does it (upsert on employee_id,document_type)
select pg_temp.as_user(10, 1);
insert into storage.objects (bucket_id, name) values ('employee-documents', '11111111-1111-1111-1111-111111111111/short_resume.pdf');
insert into wfo.wfo_employee_document (employee_id, organization_id, document_type, file_name, storage_path)
values ('11111111-1111-1111-1111-111111111111', 1, 'short_resume', 'cv.pdf', '11111111-1111-1111-1111-111111111111/short_resume.pdf')
on conflict (employee_id, document_type) do update set file_name = excluded.file_name, storage_path = excluded.storage_path, uploaded_at = excluded.uploaded_at;
insert into wfo.wfo_employee_document (employee_id, organization_id, document_type, file_name, storage_path)
values ('11111111-1111-1111-1111-111111111111', 1, 'short_resume', 'cv2.pdf', '11111111-1111-1111-1111-111111111111/short_resume.pdf')
on conflict (employee_id, document_type) do update set file_name = excluded.file_name, storage_path = excluded.storage_path, uploaded_at = excluded.uploaded_at;
-- legacy storage overwrite of a resume object still works (upsert:true path)
update storage.objects set owner_note = 'replaced' where name = '11111111-1111-1111-1111-111111111111/short_resume.pdf';
reset role;
select pg_temp.expect_count('resume upsert kept one row, replaced in place',
  $$select count(*) from wfo.wfo_employee_document where document_type = 'short_resume' and file_name = 'cv2.pdf'$$, 1);
select pg_temp.expect_count('resume row has no review state', $$select count(*) from wfo.wfo_employee_document where document_type='short_resume' and review_status is null and version_number is null$$, 1);
set role authenticated;

-- ---- 2. Evidence submission and approval-bypass attempts
select pg_temp.as_user(10, 1);
select pg_temp.expect_fail('evidence row before file exists', $$insert into wfo.wfo_employee_document (employee_id, organization_id, document_type_id, file_name, storage_path)
  values ('11111111-1111-1111-1111-111111111111', 1, 'aaaaaaaa-0000-0000-0000-000000000001', 'passport.pdf', '11111111-1111-1111-1111-111111111111/evidence/p1.pdf')$$);
insert into storage.objects (bucket_id, name) values ('employee-documents', '11111111-1111-1111-1111-111111111111/evidence/p1.pdf');
select pg_temp.expect_fail('employee inserts self-ACCEPTED evidence', $$insert into wfo.wfo_employee_document (employee_id, organization_id, document_type_id, file_name, storage_path, review_status, version_number)
  values ('11111111-1111-1111-1111-111111111111', 1, 'aaaaaaaa-0000-0000-0000-000000000001', 'passport.pdf', '11111111-1111-1111-1111-111111111111/evidence/p1.pdf', 'ACCEPTED', 1)$$);
insert into wfo.wfo_employee_document (employee_id, organization_id, document_type_id, file_name, storage_path)
  values ('11111111-1111-1111-1111-111111111111', 1, 'aaaaaaaa-0000-0000-0000-000000000001', 'passport.pdf', '11111111-1111-1111-1111-111111111111/evidence/p1.pdf');
select pg_temp.expect_fail('employee direct UPDATE review_status=ACCEPTED', $$update wfo.wfo_employee_document set review_status='ACCEPTED' where document_type_id is not null$$);
select pg_temp.expect_fail('forged session flag does not help', $$select set_config('wfo.review_context','on',true); update wfo.wfo_employee_document set review_status='ACCEPTED' where document_type_id is not null$$);
select pg_temp.expect_fail('employee reassigns resume to another employee', $$update wfo.wfo_employee_document set employee_id='22222222-2222-2222-2222-222222222222' where document_type='short_resume'$$);
select pg_temp.expect_fail('employee cannot review own submission (no APPROVE)', $$select wfo.fn_review_employee_document((select employee_document_id from wfo.wfo_employee_document where document_type_id is not null), 'ACCEPTED')$$);

-- Without WFO_MY_TASK CREATE, WFO_MY_RESUME CREATE alone cannot submit evidence.
reset role; delete from admin.test_grant where user_id = 10 and code = 'WFO_MY_TASK' and privilege = 'CREATE'; set role authenticated;
insert into storage.objects (bucket_id, name) values ('employee-documents', '11111111-1111-1111-1111-111111111111/evidence/p9.pdf');
select pg_temp.expect_fail('evidence via legacy WFO_MY_RESUME CREATE only', $$insert into wfo.wfo_employee_document (employee_id, organization_id, document_type_id, file_name, storage_path)
  values ('11111111-1111-1111-1111-111111111111', 1, 'aaaaaaaa-0000-0000-0000-000000000001', 'x.pdf', '11111111-1111-1111-1111-111111111111/evidence/p9.pdf')$$);
reset role; insert into admin.test_grant values (10, 1, 'WFO_MY_TASK', 'CREATE'); set role authenticated;

-- Cross-org reviewer cannot see or review org 1 evidence.
select pg_temp.as_user(21, 2);
select pg_temp.expect_count('cross-org reviewer sees no org-1 evidence', $$select count(*) from wfo.wfo_employee_document$$, 0);
select pg_temp.expect_count('cross-org reviewer reads no org-1 file', $$select count(*) from storage.objects where bucket_id='employee-documents'$$, 0);
select pg_temp.expect_fail('cross-org reviewer reviews org-1 evidence', $$select wfo.fn_review_employee_document((select employee_document_id from wfo.wfo_employee_document limit 1), 'ACCEPTED')$$);
-- Org-2 employee cannot read org-1 employee files.
select pg_temp.as_user(20, 2);
select pg_temp.expect_count('other-org employee reads no org-1 file', $$select count(*) from storage.objects where bucket_id='employee-documents'$$, 0);

-- Same-org reviewer: sees the evidence file, not the resume file; accepts it.
select pg_temp.as_user(11, 1);
select pg_temp.expect_count('reviewer reads evidence file only (not resume)', $$select count(*) from storage.objects where bucket_id='employee-documents'$$, 1);
select wfo.fn_review_employee_document((select employee_document_id from wfo.wfo_employee_document where document_type_id is not null and version_number = 1), 'ACCEPTED');

-- ---- 3. Replacement attempts on ACCEPTED evidence
select pg_temp.as_user(10, 1);
select pg_temp.expect_fail('employee repoints ACCEPTED evidence to another file', $$update wfo.wfo_employee_document set storage_path='11111111-1111-1111-1111-111111111111/evidence/p9.pdf' where version_number = 1$$);
select pg_temp.expect_fail('employee renames ACCEPTED evidence', $$update wfo.wfo_employee_document set file_name='other.pdf' where version_number = 1$$);
-- storage: upsert/overwrite and delete of the referenced object are silently filtered by RLS (0 rows) -- assert no change
update storage.objects set owner_note = 'tampered' where name = '11111111-1111-1111-1111-111111111111/evidence/p1.pdf';
delete from storage.objects where name = '11111111-1111-1111-1111-111111111111/evidence/p1.pdf';
select pg_temp.expect_fail('upsert overwrite of evidence object', $$insert into storage.objects (bucket_id, name, owner_note) values ('employee-documents','11111111-1111-1111-1111-111111111111/evidence/p1.pdf','x') on conflict (bucket_id, name) do update set owner_note = excluded.owner_note$$);
reset role;
select pg_temp.expect_count('evidence object unchanged and present', $$select count(*) from storage.objects where name='11111111-1111-1111-1111-111111111111/evidence/p1.pdf' and owner_note is null$$, 1);
set role authenticated;
-- HR delete of reviewed evidence is refused
select pg_temp.as_user(11, 1);
select pg_temp.expect_fail('HR deletes ACCEPTED evidence', $$delete from wfo.wfo_employee_document where version_number = 1$$);
select pg_temp.expect_fail('re-review of decided version', $$select wfo.fn_review_employee_document((select employee_document_id from wfo.wfo_employee_document where version_number = 1), 'REJECTED', 'x')$$);

-- ---- 4. Changed content = new version, fresh review, old one superseded
select pg_temp.as_user(10, 1);
insert into storage.objects (bucket_id, name) values ('employee-documents', '11111111-1111-1111-1111-111111111111/evidence/p2.pdf');
insert into wfo.wfo_employee_document (employee_id, organization_id, document_type_id, file_name, storage_path)
  values ('11111111-1111-1111-1111-111111111111', 1, 'aaaaaaaa-0000-0000-0000-000000000001', 'passport.pdf', '11111111-1111-1111-1111-111111111111/evidence/p2.pdf');
reset role;
select pg_temp.expect_count('v2 starts SUBMITTED', $$select count(*) from wfo.wfo_employee_document where version_number=2 and review_status='SUBMITTED' and reviewed_by is null$$, 1);
select pg_temp.expect_count('v1 superseded, row kept', $$select count(*) from wfo.wfo_employee_document where version_number=1 and review_status='SUPERSEDED'$$, 1);
select pg_temp.expect_count('storage policies on other buckets untouched',
  $$select count(*) from pg_policies where schemaname='storage' and policyname='public logos' and qual = '(bucket_id = ''application-logos''::text)'$$, 1);

-- ---- 5. Rerun of 02 refuses and changes nothing (exercised by the runner); interface placement
select pg_temp.expect_count('WFO_MY_TASK under WFO_SELF (module 19)', $$select count(*) from admin.application_interface where interface_code='WFO_MY_TASK' and module_id=19 and route='/wfo/me/tasks' and component_key='wfo.coming-soon'$$, 1);
select pg_temp.expect_count('no privilege granted by 06', $$select count(*) from admin.role_interface_privilege$$, 0);
\echo ALL ASSERTIONS PASSED
