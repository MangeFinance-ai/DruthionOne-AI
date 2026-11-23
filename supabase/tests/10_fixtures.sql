-- TEST FIXTURES ONLY — scratch database after 00_stub_platform.sql + the two ats migrations. Run as postgres.
-- Id scheme: org A rows 0000000a-0000-0000-0000-0000000000NN, org B rows 0000000b-...; users:
--   a_recruiter     aaaaaaaa-0000-0000-0000-000000000001  org 1, every ATS interface x READ/CREATE/UPDATE/APPROVE
--   a_unprivileged  aaaaaaaa-0000-0000-0000-000000000002  org 1, member, no ATS grants
--   a_must_change   aaaaaaaa-0000-0000-0000-000000000003  org 1, full grants, must_change_password = true
--   b_recruiter     bbbbbbbb-0000-0000-0000-000000000001  org 2, every ATS grant (in org 2 only)

insert into admin.organization values (1, 'Org A'), (2, 'Org B');
insert into admin.test_membership values
  ('aaaaaaaa-0000-0000-0000-000000000001', 1, false),
  ('aaaaaaaa-0000-0000-0000-000000000002', 1, false),
  ('aaaaaaaa-0000-0000-0000-000000000003', 1, true),
  ('bbbbbbbb-0000-0000-0000-000000000001', 2, false);
insert into admin.test_interface_grant
select u.id, u.org, i, p
  from (values ('aaaaaaaa-0000-0000-0000-000000000001'::uuid, 1::bigint),
               ('aaaaaaaa-0000-0000-0000-000000000003', 1),
               ('bbbbbbbb-0000-0000-0000-000000000001', 2)) u(id, org)
 cross join unnest(array['ATS_DASHBOARD','ATS_OPENING','ATS_CANDIDATE','ATS_PIPELINE','ATS_SUBMISSION','ATS_INTERVIEW',
                         'ATS_OFFER','ATS_VENDOR','ATS_REPORT','ATS_SETUP','ATS_HANDOFF']) i
 cross join unnest(array['READ','CREATE','UPDATE','APPROVE']) p;

-- org A platform rows
insert into mfin.vendor values ('0000000a-0000-0000-0000-000000000001', 1, 'Vendor A');
insert into mfin.customer values ('0000000a-0000-0000-0000-000000000002', 1);
-- org B platform rows
insert into mfin.vendor values ('0000000b-0000-0000-0000-000000000001', 2, 'Vendor B');

insert into ats.vendor_contact (id, organization_id, vendor_id, full_name, email, is_primary)
values ('0000000a-0000-0000-0000-000000000003', 1, '0000000a-0000-0000-0000-000000000001', 'Vera Vendor', 'vera@vendor-a.test', true);

insert into ats.job_opening (id, organization_id, title, client_name, customer_id, vendor_id, status)
values ('0000000a-0000-0000-0000-000000000010', 1, 'Data Engineer', 'Client A', '0000000a-0000-0000-0000-000000000002',
        '0000000a-0000-0000-0000-000000000001', 'OPEN');
insert into ats.job_opening (id, organization_id, title, client_name, vendor_id, status)
values ('0000000b-0000-0000-0000-000000000010', 2, 'B Opening', 'Client B', '0000000b-0000-0000-0000-000000000001', 'OPEN');

insert into ats.candidate (id, organization_id, full_name, email_normalized) values
  ('0000000a-0000-0000-0000-000000000021', 1, 'Cand One',   'c1@a.test'),  -- create_application target
  ('0000000a-0000-0000-0000-000000000022', 1, 'Cand Two',   'c2@a.test'),  -- app2 pipeline flow
  ('0000000a-0000-0000-0000-000000000023', 1, 'Cand Three', 'c3@a.test'),  -- app3 offer
  ('0000000a-0000-0000-0000-000000000024', 1, 'Cand Four',  'c4@a.test'),  -- app4 interview / sent submission
  ('0000000b-0000-0000-0000-000000000021', 2, 'B Cand',     'cb@b.test');

insert into ats.candidate_application (id, organization_id, candidate_id, opening_id, current_stage) values
  ('0000000a-0000-0000-0000-000000000032', 1, '0000000a-0000-0000-0000-000000000022', '0000000a-0000-0000-0000-000000000010', 'SHORTLISTED'),
  ('0000000a-0000-0000-0000-000000000033', 1, '0000000a-0000-0000-0000-000000000023', '0000000a-0000-0000-0000-000000000010', 'OFFER'),
  ('0000000a-0000-0000-0000-000000000034', 1, '0000000a-0000-0000-0000-000000000024', '0000000a-0000-0000-0000-000000000010', 'INTERVIEW');
insert into ats.stage_history (organization_id, application_id, from_stage, to_stage, reason, actor_auth_user_id)
values (1, '0000000a-0000-0000-0000-000000000032', null, 'SHORTLISTED', 'fixture', 'aaaaaaaa-0000-0000-0000-000000000001');

insert into ats.submission (id, organization_id, application_id, vendor_id, status, sent_at, idempotency_key)
values ('0000000a-0000-0000-0000-000000000070', 1, '0000000a-0000-0000-0000-000000000034', '0000000a-0000-0000-0000-000000000001',
        'SENT', now(), '0000000a-0000-0000-0000-0000000000f0');

insert into ats.vendor_requisition_quota (id, organization_id, opening_id, vendor_id, quota_limit)
values ('0000000a-0000-0000-0000-000000000040', 1, '0000000a-0000-0000-0000-000000000010', '0000000a-0000-0000-0000-000000000001', 2);

insert into ats.offer (id, organization_id, application_id, version_no, status) values
  ('0000000a-0000-0000-0000-000000000050', 1, '0000000a-0000-0000-0000-000000000033', 1, 'SENT'),
  ('0000000a-0000-0000-0000-000000000051', 1, '0000000a-0000-0000-0000-000000000034', 1, 'DRAFT');

insert into ats.interview (id, organization_id, application_id, round_label, mode, starts_at, ends_at, status)
values ('0000000a-0000-0000-0000-000000000060', 1, '0000000a-0000-0000-0000-000000000034', 'Round 1', 'VIDEO',
        now() - interval '2 hours', now() - interval '1 hour', 'COMPLETED');

-- Added for 74_ats_commands_gaps_PROPOSED.sql tests (additive):
--   a_approver      aaaaaaaa-0000-0000-0000-000000000004  org 1, every ATS grant (second human for offer separation of duty)
insert into admin.test_membership values ('aaaaaaaa-0000-0000-0000-000000000004', 1, false);
insert into admin.test_interface_grant
select 'aaaaaaaa-0000-0000-0000-000000000004'::uuid, 1, i, p
  from unnest(array['ATS_DASHBOARD','ATS_OPENING','ATS_CANDIDATE','ATS_PIPELINE','ATS_SUBMISSION','ATS_INTERVIEW',
                    'ATS_OFFER','ATS_VENDOR','ATS_REPORT','ATS_SETUP','ATS_HANDOFF']) i
 cross join unnest(array['READ','CREATE','UPDATE','APPROVE']) p;
