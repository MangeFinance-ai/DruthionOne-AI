-- TEST ONLY — ${DB}_g7 after 98 + the pre-101 snapshot and 101_ats_company_master_PROPOSED.sql + its VERIFY. Reuses the g1_test helpers (t_as, x, run, n, ids). Users (10_fixtures.sql + ats_vendor_list_test.sql):
--   recruiter  aaaaaaaa-0000-0000-0000-000000000001  org 1, every ATS grant     reader  aaaaaaaa-0000-0000-0000-0000000000e3  org 1, ATS_OPENING READ only
--   vendor     aaaaaaaa-0000-0000-0000-0000000000e1  org 1, ATS_VENDOR READ only   nogrant aaaaaaaa-0000-0000-0000-000000000002  org 1, no grants
--   mustchange aaaaaaaa-0000-0000-0000-000000000003  org 1, full grants, must change password   orgb bbbbbbbb-0000-0000-0000-000000000001  org 2
grant execute on all functions in schema g1_test to authenticated, anon;

-- @test c101_backfill_reuses_ids_and_copies_nothing_else
-- The finance vendors ATS rows already referenced became companies with THE SAME id (explicit mapping), in their own organization; a finance vendor no ATS row references was NOT copied;
-- every vendor_id still resolves; the finance row itself is untouched.
do $$
begin
  if not exists (select 1 from ats.company where id = '0000000a-0000-0000-0000-000000000001' and organization_id = 1 and mfin_vendor_id = id and company_type = 'VENDOR' and status = 'ACTIVE' and name = 'Vendor A') then
    raise exception 'org A vendor was not mirrored with its own id'; end if;
  if not exists (select 1 from ats.company where id = '0000000b-0000-0000-0000-000000000001' and organization_id = 2 and mfin_vendor_id = id) then raise exception 'org B vendor was not mirrored'; end if;
  if exists (select 1 from ats.company where name = 'Unreferenced Vendor' or mfin_vendor_id = '0000000a-0000-0000-0000-00000000f100') then raise exception 'an unreferenced finance vendor was copied'; end if;
  if exists (select 1 from ats.company where mfin_vendor_id is distinct from id) then raise exception 'a mirrored company has a different id from its finance vendor'; end if;
  if exists (select 1 from ats.job_opening o where o.vendor_id is not null and not exists (select 1 from ats.company c where c.organization_id = o.organization_id and c.id = o.vendor_id)) then raise exception 'an opening lost its vendor'; end if;
  if exists (select 1 from ats.submission s where s.vendor_id is not null and not exists (select 1 from ats.company c where c.organization_id = s.organization_id and c.id = s.vendor_id)) then raise exception 'a submission lost its vendor'; end if;
  if (select vendor_name from mfin.vendor where id = '0000000a-0000-0000-0000-000000000001') <> 'Vendor A' then raise exception 'the finance vendor changed'; end if;
  if not exists (select 1 from ats.vendor_contact where id = '0000000a-0000-0000-0000-000000000003' and vendor_id = '0000000a-0000-0000-0000-000000000001') then raise exception 'the contact moved'; end if;
end $$;
select 'PASS: c101_backfill_reuses_ids_and_copies_nothing_else';

-- @test c101_company_rls_grants_and_duplicates
-- Create / read / update by privilege; a duplicate name (any case, any spacing) is 23505 inside one organization and fine in another; bad type, website, e-mail or phone is 23514; mfin_vendor_id and
-- organization_id are not client-writable; no DELETE; another organization cannot see or touch a company.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; r uuid := 'aaaaaaaa-0000-0000-0000-0000000000e3'; v uuid := 'aaaaaaaa-0000-0000-0000-0000000000e1';
  b uuid := 'bbbbbbbb-0000-0000-0000-000000000001';
begin
  perform g1_test.run(u, $q$with i as (insert into ats.company (organization_id, name, company_type, industry, website, email, phone, address_line, city, state, country, notes)
    values (1, 'Acme Corp', 'CLIENT', 'Software', 'https://acme.test', 'hr@acme.test', '+1 (214) 555-0100', '1 Main St', 'Dallas', 'TX', 'USA', 'First client') returning id) select to_jsonb(i) from i$q$);
  perform g1_test.run(u, $q$with i as (insert into ats.company (organization_id, name, company_type) values (1, 'Beta Staffing', 'VENDOR') returning id) select to_jsonb(i) from i$q$);
  perform g1_test.run(u, $q$with i as (insert into ats.company (organization_id, name, company_type) values (1, 'Gamma Both', 'BOTH') returning id) select to_jsonb(i) from i$q$);
  perform g1_test.run(u, $q$with i as (insert into ats.company (organization_id, name, company_type, status) values (1, 'Delta Dormant', 'BOTH', 'INACTIVE') returning id) select to_jsonb(i) from i$q$);
  insert into g1_test.ids select 'co_acme', id from ats.company where name = 'Acme Corp';
  insert into g1_test.ids select 'co_beta', id from ats.company where name = 'Beta Staffing';
  insert into g1_test.ids select 'co_gamma', id from ats.company where name = 'Gamma Both';
  insert into g1_test.ids select 'co_delta', id from ats.company where name = 'Delta Dormant';
  perform g1_test.x(u, $q$insert into ats.company (organization_id, name) values (1, '  acme   CORP ')$q$, '23505');
  perform g1_test.run(b, $q$with i as (insert into ats.company (organization_id, name) values (2, 'Acme Corp') returning id) select to_jsonb(i) from i$q$);
  perform g1_test.x(u, $q$insert into ats.company (organization_id, name) values (2, 'Smuggled')$q$, '42501');
  perform g1_test.x(u, $q$insert into ats.company (organization_id, name, company_type) values (1, 'Bad Type', 'SUPPLIER')$q$, '23514');
  perform g1_test.x(u, $q$insert into ats.company (organization_id, name) values (1, '   ')$q$, '23514');
  perform g1_test.x(u, $q$insert into ats.company (organization_id, name, website) values (1, 'Bad Web', 'javascript:alert(1)')$q$, '23514');
  perform g1_test.x(u, $q$insert into ats.company (organization_id, name, email) values (1, 'Bad Mail', 'not-an-email')$q$, '23514');
  perform g1_test.x(u, $q$insert into ats.company (organization_id, name, phone) values (1, 'Bad Phone', 'call me')$q$, '23514');
  perform g1_test.x(u, $q$insert into ats.company (organization_id, name, mfin_vendor_id) values (1, 'Linked', '0000000a-0000-0000-0000-00000000f100')$q$, '42501');
  perform g1_test.x(u, $q$update ats.company set mfin_vendor_id = '0000000a-0000-0000-0000-00000000f100' where name = 'Acme Corp'$q$, '42501');
  perform g1_test.x(u, $q$update ats.company set organization_id = 2 where name = 'Acme Corp'$q$, '42501');
  perform g1_test.x(u, $q$delete from ats.company where name = 'Acme Corp'$q$, '42501');
  perform g1_test.x(r, $q$insert into ats.company (organization_id, name) values (1, 'Reader Add')$q$, '42501');
  perform g1_test.x(v, $q$insert into ats.company (organization_id, name) values (1, 'Vendor Reader Add')$q$, '42501');
  if g1_test.n(r, $q$select 1 from ats.company$q$) < 5 then raise exception 'a reader should see the organization companies'; end if;
  if g1_test.n(v, $q$select 1 from ats.company$q$) < 5 then raise exception 'a vendor reader should see the organization companies'; end if;
  if g1_test.n('aaaaaaaa-0000-0000-0000-000000000002', $q$select 1 from ats.company$q$) <> 0 then raise exception 'a user without a grant saw companies'; end if;
  if g1_test.n(b, $q$select 1 from ats.company where organization_id = 1$q$) <> 0 then raise exception 'org B saw org A companies'; end if;
  if g1_test.n(b, $q$update ats.company set notes = 'x' where organization_id = 1$q$) <> 0 then raise exception 'org B changed an org A company'; end if;
  if g1_test.n(r, $q$update ats.company set notes = 'reader' where name = 'Acme Corp'$q$) <> 0 then raise exception 'a reader updated a company'; end if;
  if g1_test.n(u, $q$update ats.company set industry = 'Software and Data', status = 'ACTIVE' where name = 'Acme Corp'$q$) <> 1 then raise exception 'the recruiter could not edit'; end if;
  if g1_test.n(u, $q$update ats.company set status = 'INACTIVE' where name = 'Beta Staffing'$q$) <> 1 then raise exception 'archive failed'; end if;
  if g1_test.n(u, $q$update ats.company set status = 'ACTIVE' where name = 'Beta Staffing'$q$) <> 1 then raise exception 'unarchive failed'; end if;
  if (select revision from ats.company where name = 'Beta Staffing') <> 3 then raise exception 'revision did not advance on each edit'; end if;
end $$;
select 'PASS: c101_company_rls_grants_and_duplicates';

-- @test c101_requirement_company_links
-- A DRAFT saves with no company at all; a non-draft needs a client; the end client must be CLIENT/BOTH and the vendor VENDOR/BOTH, both ACTIVE and in this organization; the opening takes the client's
-- name from the company; a company cannot lose a role that a requirement still uses.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; b uuid := 'bbbbbbbb-0000-0000-0000-000000000001';
  acme uuid := (select id from g1_test.ids where k = 'co_acme'); beta uuid := (select id from g1_test.ids where k = 'co_beta');
  gamma uuid := (select id from g1_test.ids where k = 'co_gamma'); delta uuid := (select id from g1_test.ids where k = 'co_delta');
  v_open uuid;
begin
  perform g1_test.run(u, $q$with i as (insert into ats.job_opening (organization_id, title, status) values (1, 'Draft with no company', 'DRAFT') returning id) select to_jsonb(i) from i$q$);
  select id into v_open from ats.job_opening where title = 'Draft with no company';
  if (select client_name from ats.job_opening where id = v_open) is not null then raise exception 'a draft invented a client'; end if;
  perform g1_test.x(u, format($q$update ats.job_opening set status = 'OPEN' where id = %L$q$, v_open), '23514');
  perform g1_test.x(u, format($q$insert into ats.job_opening (organization_id, title, status) values (1, 'Open with no company', 'OPEN')$q$), '23514');
  perform g1_test.x(u, format($q$update ats.job_opening set client_company_id = %L where id = %L$q$, beta, v_open), '23514');      -- Beta is a Vendor only
  perform g1_test.x(u, format($q$update ats.job_opening set client_company_id = %L where id = %L$q$, delta, v_open), '23514');     -- inactive
  perform g1_test.x(u, format($q$update ats.job_opening set vendor_id = %L where id = %L$q$, acme, v_open), '23514');             -- Acme is a Client only
  perform g1_test.x(u, format($q$update ats.job_opening set vendor_id = %L where id = %L$q$, delta, v_open), '23514');            -- inactive
  perform g1_test.x(u, format($q$update ats.job_opening set client_company_id = '0000000b-0000-0000-0000-000000000001' where id = %L$q$, v_open), '23514');   -- another organization's company
  if g1_test.n(u, format($q$update ats.job_opening set client_company_id = %L, vendor_id = %L, status = 'OPEN' where id = %L$q$, acme, beta, v_open)) <> 1 then raise exception 'the valid link was refused'; end if;
  if (select client_name from ats.job_opening where id = v_open) <> 'Acme Corp' then raise exception 'client_name was not taken from the company'; end if;
  if g1_test.n(u, format($q$update ats.job_opening set client_company_id = %L, vendor_id = %L where id = %L$q$, gamma, gamma, v_open)) <> 1 then raise exception 'a BOTH company should serve either role'; end if;
  perform g1_test.x(u, format($q$update ats.company set company_type = 'VENDOR' where id = %L$q$, gamma), '55000');   -- still the end client
  perform g1_test.x(u, format($q$update ats.company set company_type = 'CLIENT' where id = %L$q$, gamma), '55000');   -- still the vendor
  if g1_test.n(u, format($q$update ats.job_opening set client_company_id = %L, vendor_id = null where id = %L$q$, acme, v_open)) <> 1 then raise exception 'could not free the roles'; end if;
  if g1_test.n(u, format($q$update ats.company set company_type = 'VENDOR' where id = %L$q$, gamma)) <> 1 then raise exception 'a free company could not change type'; end if;
  if g1_test.n(u, format($q$update ats.company set company_type = 'BOTH' where id = %L$q$, gamma)) <> 1 then raise exception 'could not restore BOTH'; end if;
  if g1_test.n(b, $q$select 1 from ats.job_opening where title = 'Draft with no company'$q$) <> 0 then raise exception 'org B saw the opening'; end if;
  insert into g1_test.ids values ('open_acme', v_open);
end $$;
select 'PASS: c101_requirement_company_links';

-- @test c101_contacts_primary_swap
-- Several contacts per company; the partial unique index allows ONE active primary; fn_set_primary_contact moves the flag atomically, replays when already primary, refuses an inactive contact (55000),
-- a stale revision (40001), a reader (42501), a must-change-password session (42501) and another organization's contact (P0002).
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; r uuid := 'aaaaaaaa-0000-0000-0000-0000000000e3'; b uuid := 'bbbbbbbb-0000-0000-0000-000000000001';
  acme uuid := (select id from g1_test.ids where k = 'co_acme');
  c1 uuid; c2 uuid; c3 uuid; j jsonb;
begin
  perform g1_test.run(u, format($q$with i as (insert into ats.vendor_contact (organization_id, vendor_id, full_name, role_title, email, phone, is_primary) values (1, %L, 'Ann Acme', 'Recruiter', 'ann@acme.test', '214-555-0111', true) returning id) select to_jsonb(i) from i$q$, acme));
  perform g1_test.run(u, format($q$with i as (insert into ats.vendor_contact (organization_id, vendor_id, full_name, email) values (1, %L, 'Bob Acme', 'bob@acme.test') returning id) select to_jsonb(i) from i$q$, acme));
  perform g1_test.run(u, format($q$with i as (insert into ats.vendor_contact (organization_id, vendor_id, full_name, email, status) values (1, %L, 'Cy Dormant', 'cy@acme.test', 'INACTIVE') returning id) select to_jsonb(i) from i$q$, acme));
  select id into c1 from ats.vendor_contact where full_name = 'Ann Acme'; select id into c2 from ats.vendor_contact where full_name = 'Bob Acme'; select id into c3 from ats.vendor_contact where full_name = 'Cy Dormant';
  perform g1_test.x(u, format($q$update ats.vendor_contact set is_primary = true where id = %L$q$, c2), '23505');   -- the index refuses a second primary
  perform g1_test.x(u, format($q$insert into ats.vendor_contact (organization_id, vendor_id, full_name, is_primary) values (1, %L, 'Dup Primary', true)$q$, acme), '23505');
  j := g1_test.run(u, format($q$select ats.fn_set_primary_contact(%L, 1)$q$, c2));
  if (j->>'replayed')::boolean then raise exception 'a real swap reported replay'; end if;
  if (select count(*) from ats.vendor_contact where vendor_id = acme and is_primary and status = 'ACTIVE') <> 1 or not (select is_primary from ats.vendor_contact where id = c2) or (select is_primary from ats.vendor_contact where id = c1) then
    raise exception 'the primary flag did not move cleanly'; end if;
  j := g1_test.run(u, format($q$select ats.fn_set_primary_contact(%L, %s)$q$, c2, (select revision from ats.vendor_contact where id = c2)));
  if not (j->>'replayed')::boolean then raise exception 'setting the current primary should replay'; end if;
  perform g1_test.x(u, format($q$select ats.fn_set_primary_contact(%L, 99)$q$, c1), '40001');
  perform g1_test.x(u, format($q$select ats.fn_set_primary_contact(%L, %s)$q$, c3, (select revision from ats.vendor_contact where id = c3)), '55000');
  perform g1_test.x(r, format($q$select ats.fn_set_primary_contact(%L, 1)$q$, c1), '42501');
  perform g1_test.x('aaaaaaaa-0000-0000-0000-000000000003', format($q$select ats.fn_set_primary_contact(%L, 1)$q$, c1), '42501');
  perform g1_test.x(b, format($q$select ats.fn_set_primary_contact(%L, 1)$q$, c1), 'P0002');
  perform g1_test.x(u, $q$select ats.fn_set_primary_contact('0000000a-0000-0000-0000-00000000f1ff', 1)$q$, 'P0002');
  if (select count(*) from ats.vendor_contact where vendor_id = acme) <> 3 then raise exception 'contacts were lost'; end if;
end $$;
select 'PASS: c101_contacts_primary_swap';

-- @test c101_commands_use_the_company_master
-- fn_record_vendor_metric accepts an ATS-created ACTIVE company (no finance vendor behind it) and refuses an unknown id, an INACTIVE company and another organization's company (P0002);
-- fn_check_submission_duplicates names the vendor from the company master.
do $$
declare
  u uuid := 'aaaaaaaa-0000-0000-0000-000000000001'; b uuid := 'bbbbbbbb-0000-0000-0000-000000000001';
  acme uuid := (select id from g1_test.ids where k = 'co_acme'); delta uuid := (select id from g1_test.ids where k = 'co_delta');
  j jsonb; v_app uuid;
begin
  j := g1_test.run(u, format($q$select ats.fn_record_vendor_metric(%L, 'CASHFLOW', '2026-10-01', '2026-10-31', 12.5, 'test')$q$, acme));
  if (j->>'replayed')::boolean then raise exception 'first metric should not replay'; end if;
  perform g1_test.x(u, $q$select ats.fn_record_vendor_metric('0000000a-0000-0000-0000-00000000f1ff', 'CASHFLOW', '2026-10-01', '2026-10-31', 1, 'test')$q$, 'P0002');
  perform g1_test.x(u, format($q$select ats.fn_record_vendor_metric(%L, 'CASHFLOW', '2026-10-01', '2026-10-31', 1, 'test')$q$, delta), 'P0002');
  perform g1_test.x(b, format($q$select ats.fn_record_vendor_metric(%L, 'CASHFLOW', '2026-10-01', '2026-10-31', 1, 'test')$q$, acme), 'P0002');
  -- duplicate advisory: candidate 24 already has a SENT submission through vendor A (fixture); a second application of the same candidate asks about the same vendor
  insert into ats.job_opening (id, organization_id, title, client_name, status) values ('0000000a-0000-0000-0000-00000000f110', 1, 'Dup Check Role', 'Client A', 'OPEN');
  insert into ats.candidate_application (id, organization_id, candidate_id, opening_id, current_stage) values ('0000000a-0000-0000-0000-00000000f111', 1, '0000000a-0000-0000-0000-000000000024', '0000000a-0000-0000-0000-00000000f110', 'SHORTLISTED');
  v_app := '0000000a-0000-0000-0000-00000000f111';
  j := g1_test.run(u, format($q$select ats.fn_check_submission_duplicates(%L, '0000000a-0000-0000-0000-000000000001')$q$, v_app));
  if j->'same_vendor'->0->>'vendor_name' is distinct from 'Vendor A' then raise exception 'the duplicate check did not name the vendor from the company master: %', j; end if;
end $$;
select 'PASS: c101_commands_use_the_company_master';
