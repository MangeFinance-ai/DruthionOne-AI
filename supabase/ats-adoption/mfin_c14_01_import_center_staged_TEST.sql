-- C14 — rolled-back test of the staged Import Center path.
-- Amended in C14b-6: once C14b-6 has revoked client execute on fn_mfin_import_run, the old-path step expects that refusal.
-- Paste the whole file into the Supabase SQL Editor and run it once. NOTHING IS SAVED: every staged job, every
-- customer / vendor / project / account / opening invoice / opening bill it creates, their journals and every
-- audit_event row are rolled back with everything else. (A database sequence consumed on the way, if any,
-- is not rolled back; that only leaves a gap in a number series.)
--
-- Choose the organization on the line marked ▼ right after BEGIN: 'ZAPPOS' (221) or 'AMAZON' (180).
--
-- STEP 1, as postgres, before anything else checks the organization can take today's opening items: it has
-- exactly one active legal entity (the test's rows rely on the import's sole-legal-entity default) and the
-- accounting period covering today, in the book the import uses, is OPEN. Otherwise STOPPED, nothing done.
-- Then it finds the users (each must be an active app user with this organization active and no password
-- change pending):
--   IMPORTER      an OWNER or ACCOUNTANT user who can stage all six types: IMPORT on MFIN_ADM_IMPORT and on
--                 each type's screen, plus CREATE on the invoice screens for open-ar / open-ap. If none is
--                 eligible, an eligible MFIN_ADMIN user instead, and the PASSED message says
--                 "OWNER/ACCOUNTANT import not exercised: <reasons per candidate>". Neither = STOPPED.
--   NON-HOLDER    a user without IMPORT on MFIN_ADM_IMPORT (if any), to show refusals.
--   OLD-PATH USER a user who passes the live import's own check (CREATE on MFIN_ADM_IMPORT and on
--                 MFIN_MI_CUSTOMER), to show fn_mfin_import_run still works (if any).
-- STEP 2, as the importer (role authenticated):
--   A  stage → preview → commit, one row each, for customer, vendor, project, account, open-ar, open-ap;
--      committing again returns the stored result; staging again with the same requestId returns the same job;
--   B  a file with one bad row: staged with the error shown, commit refused, nothing written;
--   C  the same content refused after a commit (at stage, and at commit of a second copy staged earlier);
--      allowed again after a discard; a committed job cannot be discarded;
--   R  a re-sorted copy of a committed two-row file refused as the same content;
--   E  a commit that re-validates and catches data changed since staging (the code was created meanwhile);
--   O  files that only partly overlap a committed one (another hash): the overlapping open-ar row (another
--      letter case; and, if the book's first period is OPEN, one dated before it) and open-ap row are
--      rejected as DUPLICATE_IN_TENANT while the new rows are valid;
--   then the non-holder is refused stage / commit / discard, a session with no app user is refused, and the
--   old-path user runs fn_mfin_import_run (dry run, then a real one-row customer import).
-- STEP 3, as postgres: one staged job is back-dated 8 days. STEP 4, as the importer: its commit is refused
-- as EXPIRED. STEP 5, as postgres: the audit trail holds exactly the expected IMPORT_* rows; only the
-- open-item commits wrote journals; the bad-row file wrote nothing; closed jobs hold no row data.
-- The result arrives as an exception, because the SQL Editor only shows the last statement (ROLLBACK):
--   ERROR: C14 TEST PASSED (rolled back, nothing saved). REPORT: {...}
--   ERROR: C14 TEST STOPPED (rolled back): <who is missing>. REPORT: {...}
--   ERROR: C14 TEST FAILED: <what, and what was found>

begin;

-- ▼ CHOOSE THE ORGANIZATION: 'ZAPPOS' or 'AMAZON' ▼
select set_config('c14t.target', 'ZAPPOS', true);

create function pg_temp.c14t_session(p_uid uuid, p_org bigint)
returns text
language plpgsql
as $$
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', p_uid::text, true);
  if admin.fn_session_must_change_password() is true then return 'password change pending'; end if;
  -- ⚠️ admin.fn_session_account_usable(), the check every MFIN RPC makes since 20261007210000 (Auth account usable). NOT
  --    mfin.fn_mfin_is_active_app_user(): 20261007220000 dropped it with admin.app_user, so the repo holds no current body.
  if not admin.fn_session_account_usable() then return 'auth account not usable'; end if;
  if admin.fn_caller_organization_id() is distinct from p_org then
    return format('active organization is %s, not %s', coalesce(admin.fn_caller_organization_id()::text, 'none'), p_org);
  end if;
  return null;
end $$;

-- Why p_uid cannot stage every type in p_org (null = can).
create function pg_temp.c14t_import_reason(p_uid uuid, p_org bigint)
returns text
language plpgsql
as $$
declare v text; t record; v_missing text[];
begin
  v := pg_temp.c14t_session(p_uid, p_org);
  if v is not null then return v; end if;
  if not admin.fn_has_interface_privilege_in_org(p_org, array['MFIN_ADM_IMPORT'], 'IMPORT') then v_missing := v_missing || 'IMPORT on MFIN_ADM_IMPORT'::text; end if;
  for t in select * from (values ('MFIN_MI_CUSTOMER', false), ('MFIN_MO_VENDOR', false), ('MFIN_ADM_PROJECT', false), ('MFIN_ADM_COA', false),
                                 ('MFIN_MI_INVOICE', true), ('MFIN_MO_INVOICE', true)) x(code, invoice) loop
    if not admin.fn_has_interface_privilege_in_org(p_org, array[t.code], 'IMPORT') then v_missing := v_missing || ('IMPORT on ' || t.code); end if;
    if t.invoice and not admin.fn_has_interface_privilege_in_org(p_org, array[t.code], 'CREATE') then v_missing := v_missing || ('CREATE on ' || t.code); end if;
  end loop;
  return case when v_missing is null then null else 'lacks ' || array_to_string(v_missing, ', ') end;
end $$;

-- STEP 1 — as postgres: the users and the baseline.
do $$
declare
  v_org bigint := case upper(btrim(current_setting('c14t.target'))) when 'ZAPPOS' then 221 when 'AMAZON' then 180 end;
  c record; v_reason text; v_importer uuid; v_importer_roles text; v_noprv uuid; v_old uuid; v_why text := '';
  v_admin uuid; v_admin_roles text; v_admin_why text := ''; v_le_n int; v_le uuid; v_book uuid; v_book_code text;
  v_period_code text; v_first_start date; v_first_code text;
begin
  if v_org is null then raise exception 'C14 TEST FAILED: c14t.target must be ZAPPOS or AMAZON.'; end if;
  if to_regprocedure('mfin.fn_mfin_import_stage(jsonb)') is null then raise exception 'C14 TEST FAILED: C14 is not applied.'; end if;

  -- Before anything else: one legal entity, and the period covering today OPEN in the book the import uses
  -- (the same lookups as the import's open-item rows).
  select count(*), min(id::text)::uuid into v_le_n, v_le from mfin.legal_entity where organization_id = v_org and status = 'ACTIVE';
  if v_le_n <> 1 then
    raise exception 'C14 TEST STOPPED (rolled back, nothing saved): org % has % active legal entities; this test''s rows rely on the import''s sole-legal-entity default. Nothing was done.', v_org, v_le_n;
  end if;
  select ab.id, to_jsonb(ab)->>'book_code' into v_book, v_book_code from mfin.accounting_book ab
  where ab.legal_entity_id = v_le and ab.status = 'ACTIVE' order by ab.created_at limit 1;
  select ap.status_code into v_period_code
  from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
  join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and ap.status = 'ACTIVE'
  where ab.id = v_book and current_date between ap.start_date and ap.end_date limit 1;
  if v_period_code is distinct from 'OPEN' then
    raise exception 'C14 TEST STOPPED (rolled back, nothing saved): in org %, book %, the accounting period covering today (%) is %. The opening invoice and bill rows are dated today and the import refuses them unless that period is OPEN. Nothing was done.',
      v_org, coalesce(v_book_code, '(no active book)'), current_date, coalesce(v_period_code, 'missing');
  end if;
  -- The book's first period: an invoice dated before it is booked on its first day (case O, if it is OPEN).
  select ap.start_date, ap.status_code into v_first_start, v_first_code
  from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
  join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and ap.status = 'ACTIVE'
  where ab.id = v_book order by ap.start_date limit 1;

  for c in
    select ur.auth_user_id as uid, string_agg(distinct r.role_code::text, ',' order by r.role_code::text) as roles,
           bool_or(r.role_code::text in ('OWNER', 'ACCOUNTANT')) as owner_or_accountant,
           bool_or(r.role_code::text = 'MFIN_ADMIN') as mfin_admin
    from admin.user_role ur join admin.role r on r.role_id = ur.role_id
    where ur.organization_id = v_org and ur.status and ur.auth_user_id is not null
    group by ur.auth_user_id order by 1
  loop
    if c.owner_or_accountant and v_importer is null then
      v_reason := pg_temp.c14t_import_reason(c.uid, v_org);
      if v_reason is null then v_importer := c.uid; v_importer_roles := c.roles;
      else v_why := v_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason); end if;
    end if;
    if c.mfin_admin and not c.owner_or_accountant and v_admin is null then
      v_reason := pg_temp.c14t_import_reason(c.uid, v_org);
      if v_reason is null then v_admin := c.uid; v_admin_roles := c.roles;
      else v_admin_why := v_admin_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason); end if;
    end if;
    if v_noprv is null and pg_temp.c14t_session(c.uid, v_org) is null
       and not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_ADM_IMPORT'], 'IMPORT') then
      v_noprv := c.uid;
    end if;
    if v_old is null and pg_temp.c14t_session(c.uid, v_org) is null
       and admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_ADM_IMPORT'], 'CREATE')
       and admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MI_CUSTOMER'], 'CREATE') then
      v_old := c.uid;
    end if;
  end loop;
  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.jwt.claim.sub', '', true);

  v_why := coalesce(nullif(v_why, ''), 'nobody in the organization holds the OWNER or ACCOUNTANT role');
  perform set_config('c14t.oa_exercised', (v_importer is not null)::text, true);
  perform set_config('c14t.oa_why', v_why, true);
  if v_importer is null then   -- fall back to an MFIN_ADMIN importer; the PASSED message says so
    v_importer := v_admin; v_importer_roles := v_admin_roles;
  end if;
  if v_importer is null then
    raise exception 'C14 TEST STOPPED (rolled back, nothing saved): nobody in org % can stage all six import types. OWNER/ACCOUNTANT: %. MFIN_ADMIN: %',
      v_org, v_why, coalesce(nullif(v_admin_why, ''), 'nobody in the organization holds the MFIN_ADMIN role');
  end if;

  perform set_config('c14t.pre_date', case when v_first_code = 'OPEN' then (v_first_start - 1)::text else '' end, true);
  perform set_config('c14t.pre_why', case when v_first_start is null then 'the book has no period'
                                          when v_first_code <> 'OPEN' then format('the book''s first period (from %s) is %s', v_first_start, v_first_code)
                                          else '' end, true);
  perform set_config('c14t.org', v_org::text, true);
  perform set_config('c14t.importer', v_importer::text, true);
  perform set_config('c14t.importer_roles', v_importer_roles, true);
  perform set_config('c14t.noprv', coalesce(v_noprv::text, ''), true);
  perform set_config('c14t.old', coalesce(v_old::text, ''), true);
  perform set_config('c14t.tag', upper(left(md5(random()::text), 6)), true);
  perform set_config('c14t.journals', (select count(*) from mfin.journal_entry)::text, true);
  perform set_config('c14t.result', '{}', true);
end $$;

-- STEP 2 — as the importer, the non-holder and the old-path user, under role authenticated.
set local role authenticated;
do $$
declare
  v_org bigint := current_setting('c14t.org')::bigint;
  v_imp text := current_setting('c14t.importer');
  v_noprv text := nullif(current_setting('c14t.noprv'), '');
  v_old text := nullif(current_setting('c14t.old'), '');
  t text := 'C14T-' || current_setting('c14t.tag');
  v_day text := current_date::text;
  v_req uuid := gen_random_uuid();
  r jsonb; s jsonb; p jsonb; v_jobs jsonb := '{}'::jsonb; v_out jsonb := '{}'::jsonb; v_refused jsonb := '{}'::jsonb;
  v_rows jsonb; x record; v_job uuid; v_a uuid; v_b uuid; v_msg text;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', v_imp, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', v_imp, true);

  -- A. Each of the six types: stage, preview, commit. Customers first: the others refer to them.
  for x in select * from (values
      (1, 'customer', jsonb_build_array(jsonb_build_object('code', ' ' || t || '-C ', 'name', 'C14 test customer', 'billingEmail', ''))),
      (2, 'vendor',   jsonb_build_array(jsonb_build_object('code', t || '-V', 'name', 'C14 test vendor'))),
      (3, 'project',  jsonb_build_array(jsonb_build_object('code', t || '-P', 'name', 'C14 test project', 'customerCode', t || '-C'))),
      (4, 'account',  jsonb_build_array(jsonb_build_object('code', t || '-A', 'name', 'C14 test account', 'type', 'Expense'))),
      (5, 'open-ar',  jsonb_build_array(jsonb_build_object('customerCode', t || '-C', 'reference', t || '-INV', 'invoiceDate', v_day, 'amount', '100.00'))),
      (6, 'open-ap',  jsonb_build_array(jsonb_build_object('vendorCode', t || '-V', 'reference', t || '-BILL', 'invoiceDate', v_day, 'amount', '50.00')))
    ) as z(ord, typ, rows) order by ord loop
    s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', x.typ, 'fileName', 'c14-test-' || x.typ || '.csv', 'rows', x.rows,
           'fileSha256', repeat('a', 64)) || case when x.typ = 'customer' then jsonb_build_object('requestId', v_req) else '{}'::jsonb end);
    if s->>'outcome' <> 'STAGED' or (s->>'valid')::int <> 1 or (s->>'rejected')::int <> 0 or (s->>'canCommit')::boolean is not true then
      raise exception 'C14 TEST FAILED: staging % returned %.', x.typ, s;
    end if;
    v_job := (s->>'jobId')::uuid;
    p := mfin.fn_mfin_import_preview(jsonb_build_object('jobId', v_job));
    if p->>'status' <> 'STAGED' or p->'rows'->0->>'stageStatus' <> 'VALID' or p->'rows'->0->'data' is null or p->'rows'->0->'data' = 'null'::jsonb
       or (x.typ = 'customer' and (p->'rows'->0->'data'->>'code' <> t || '-C' or p->'rows'->0->'data' ? 'billingEmail')) then
      raise exception 'C14 TEST FAILED: preview of % returned %.', x.typ, p;
    end if;
    r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', v_job));
    if r->>'outcome' <> 'COMMITTED' or (r->>'created')::int <> 1 or r->'rows'->0->>'recordId' is null or r->>'importJobId' is null then
      raise exception 'C14 TEST FAILED: commit of % returned %.', x.typ, r;
    end if;
    v_jobs := v_jobs || jsonb_build_object(x.typ, v_job);
    v_out := v_out || jsonb_build_object(x.typ, jsonb_build_object('jobId', v_job, 'recordId', r->'rows'->0->'recordId', 'importJobId', r->'importJobId'));
  end loop;

  -- Idempotency (L16): commit again → the stored result; stage again with the same requestId → the same job.
  r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', v_jobs->>'customer'));
  if (r->>'alreadyCommitted')::boolean is not true or r->'rows'->0->>'recordId' <> v_out->'customer'->>'recordId' then
    raise exception 'C14 TEST FAILED: a second commit returned %.', r;
  end if;
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'customer', 'requestId', v_req,
         'rows', jsonb_build_array(jsonb_build_object('code', ' ' || t || '-C ', 'name', 'C14 test customer', 'billingEmail', ''))));
  if (s->>'alreadyStaged')::boolean is not true or s->>'jobId' <> v_jobs->>'customer' then
    raise exception 'C14 TEST FAILED: staging again with the same requestId returned %.', s;
  end if;

  -- B. One bad row: staged with its error, commit refused, nothing written.
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'customer',
         'rows', jsonb_build_array(jsonb_build_object('code', t || '-B1', 'name', 'Fine'), jsonb_build_object('code', t || '-B2'))));
  if s->>'outcome' <> 'STAGED' or (s->>'rejected')::int <> 1 or (s->>'canCommit')::boolean is not false
     or s->'rows'->1->'issues'->0->>'code' <> 'REQUIRED_VALUE_MISSING' then
    raise exception 'C14 TEST FAILED: staging a file with a bad row returned %.', s;
  end if;
  v_jobs := v_jobs || jsonb_build_object('badRow', s->'jobId');
  r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
  if r->>'outcome' <> 'REFUSED' or r->'refusal'->>'code' <> 'VALIDATION_FAILED' or r->>'status' <> 'FAILED'
     or r->'rows'->0->>'status' <> 'NOT_COMMITTED' or r->'rows'->1->>'status' <> 'REJECTED'
     or r->'rows'->1->'issues'->0->>'code' <> 'REQUIRED_VALUE_MISSING' then
    raise exception 'C14 TEST FAILED: committing a file with a bad row returned %.', r;
  end if;
  v_refused := v_refused || jsonb_build_object('badRow', r->'refusal');
  p := mfin.fn_mfin_import_preview(jsonb_build_object('jobId', s->'jobId'));
  if p->>'status' <> 'FAILED' or exists (select 1 from jsonb_array_elements(p->'rows') e where e->'data' <> 'null'::jsonb) then
    raise exception 'C14 TEST FAILED: after the refused commit the preview shows %.', p;
  end if;

  -- C. Same content: refused after a commit, at stage …
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'customer',
         'rows', jsonb_build_array(jsonb_build_object('code', ' ' || t || '-C ', 'name', 'C14 test customer', 'billingEmail', ''))));
  if s->>'outcome' <> 'REFUSED' or s->'refusal'->>'code' <> 'DUPLICATE_CONTENT' or s->>'jobId' is not null then
    raise exception 'C14 TEST FAILED: staging committed content again returned %.', s;
  end if;
  v_refused := v_refused || jsonb_build_object('sameContentAtStage', s->'refusal');
  -- … allowed again after a discard …
  v_rows := jsonb_build_array(jsonb_build_object('code', t || '-D', 'name', 'Discarded once'));
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'customer', 'rows', v_rows));
  r := mfin.fn_mfin_import_discard(jsonb_build_object('jobId', s->'jobId', 'reason', 'C14 test'));
  if r->>'outcome' <> 'DISCARDED' or r->>'status' <> 'DISCARDED' then raise exception 'C14 TEST FAILED: discard returned %.', r; end if;
  r := mfin.fn_mfin_import_discard(jsonb_build_object('jobId', s->'jobId'));
  if (r->>'alreadyDiscarded')::boolean is not true then raise exception 'C14 TEST FAILED: a second discard returned %.', r; end if;
  v_jobs := v_jobs || jsonb_build_object('discarded', s->'jobId');
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'customer', 'rows', v_rows));
  r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
  if s->>'outcome' <> 'STAGED' or r->>'outcome' <> 'COMMITTED' then
    raise exception 'C14 TEST FAILED: content discarded earlier could not be staged and committed again: % / %.', s, r;
  end if;
  v_jobs := v_jobs || jsonb_build_object('afterDiscard', s->'jobId');
  -- … and refused at commit when a second copy, staged before the first was committed, is committed.
  v_rows := jsonb_build_array(jsonb_build_object('code', t || '-E', 'name', 'Staged twice'));
  v_a := (mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'customer', 'rows', v_rows))->>'jobId')::uuid;
  v_b := (mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'customer', 'rows', v_rows))->>'jobId')::uuid;
  r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', v_a));
  if r->>'outcome' <> 'COMMITTED' then raise exception 'C14 TEST FAILED: the first copy did not commit: %.', r; end if;
  r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', v_b));
  if r->>'outcome' <> 'REFUSED' or r->'refusal'->>'code' <> 'DUPLICATE_CONTENT' or r->>'status' <> 'FAILED' then
    raise exception 'C14 TEST FAILED: committing the second copy returned %.', r;
  end if;
  v_refused := v_refused || jsonb_build_object('sameContentAtCommit', r->'refusal');
  r := mfin.fn_mfin_import_discard(jsonb_build_object('jobId', v_a));
  if r->>'outcome' <> 'REFUSED' or r->'refusal'->>'code' <> 'COMMITTED_CANNOT_BE_DISCARDED' then
    raise exception 'C14 TEST FAILED: discarding a committed job returned %.', r;
  end if;
  v_refused := v_refused || jsonb_build_object('discardCommitted', r->'refusal');
  v_jobs := v_jobs || jsonb_build_object('copy1', v_a, 'copy2', v_b);

  -- E. Commit re-validates: the code is created by another import after staging.
  v_a := (mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'customer',
            'rows', jsonb_build_array(jsonb_build_object('code', t || '-G', 'name', 'First')))) ->>'jobId')::uuid;
  v_b := (mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'customer',
            'rows', jsonb_build_array(jsonb_build_object('code', t || '-G', 'name', 'Second')))) ->>'jobId')::uuid;
  r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', v_b));
  if r->>'outcome' <> 'COMMITTED' then raise exception 'C14 TEST FAILED: %.', r; end if;
  r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', v_a));
  if r->>'outcome' <> 'REFUSED' or r->'refusal'->>'code' <> 'VALIDATION_FAILED' or r->'rows'->0->>'status' <> 'REJECTED'
     or r->'rows'->0->'issues'->0->>'code' <> 'DUPLICATE_IN_TENANT' then
    raise exception 'C14 TEST FAILED: committing after the data changed returned %.', r;
  end if;
  v_refused := v_refused || jsonb_build_object('changedSinceStaging', r->'rows'->0->'issues'->0);
  v_jobs := v_jobs || jsonb_build_object('revalidateLoser', v_a, 'revalidateWinner', v_b);

  -- R. Row order is not content: a re-sorted copy of a committed file is refused.
  v_rows := jsonb_build_array(jsonb_build_object('code', t || '-R1', 'name', 'First row'), jsonb_build_object('code', t || '-R2', 'name', 'Second row'));
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'customer', 'rows', v_rows));
  r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
  if r->>'outcome' <> 'COMMITTED' then raise exception 'C14 TEST FAILED: the two-row file did not commit: %.', r; end if;
  v_jobs := v_jobs || jsonb_build_object('sortedOriginal', s->'jobId');
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'customer', 'rows', jsonb_build_array(v_rows->1, v_rows->0)));
  if s->>'outcome' <> 'REFUSED' or s->'refusal'->>'code' <> 'DUPLICATE_CONTENT' then
    raise exception 'C14 TEST FAILED: the re-sorted file was not refused as the same content: %.', s;
  end if;
  v_refused := v_refused || jsonb_build_object('resortedFile', s->'refusal');

  -- O. Files that only partly overlap a committed one: another hash, so the overlapping rows must be caught
  --    by the validator itself. Each: commit one row, stage [overlapping row, new row], check, discard.
  for x in select * from (values
      (1, 'open-ar', 'arOtherCase',
          jsonb_build_object('customerCode', t || '-C', 'reference', t || '-OV1', 'invoiceDate', v_day, 'amount', '10.00'),
          jsonb_build_object('customerCode', t || '-C', 'reference', lower(t || '-OV1'), 'invoiceDate', v_day, 'amount', '10.00'),
          jsonb_build_object('customerCode', t || '-C', 'reference', t || '-OV2', 'invoiceDate', v_day, 'amount', '20.00')),
      (2, 'open-ar', 'arBeforeFirstPeriod',
          jsonb_build_object('customerCode', t || '-C', 'reference', t || '-OV3', 'invoiceDate', nullif(current_setting('c14t.pre_date'), ''), 'amount', '30.00'),
          jsonb_build_object('customerCode', t || '-C', 'reference', t || '-OV3', 'invoiceDate', nullif(current_setting('c14t.pre_date'), ''), 'amount', '31.00'),
          jsonb_build_object('customerCode', t || '-C', 'reference', t || '-OV4', 'invoiceDate', v_day, 'amount', '40.00')),
      (3, 'open-ap', 'apOtherCase',
          jsonb_build_object('vendorCode', t || '-V', 'reference', t || '-OV5', 'invoiceDate', v_day, 'amount', '50.00'),
          jsonb_build_object('vendorCode', t || '-V', 'reference', lower(t || '-OV5'), 'invoiceDate', v_day, 'amount', '55.00'),
          jsonb_build_object('vendorCode', t || '-V', 'reference', t || '-OV6', 'invoiceDate', v_day, 'amount', '60.00'))
    ) as z(ord, typ, label, committed, overlap, fresh) order by ord loop
    continue when x.label = 'arBeforeFirstPeriod' and current_setting('c14t.pre_date') = '';
    s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', x.typ, 'rows', jsonb_build_array(x.committed)));
    r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
    if r->>'outcome' <> 'COMMITTED' then raise exception 'C14 TEST FAILED: overlap case %: the first file did not commit: % / %.', x.label, s, r; end if;
    s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', x.typ, 'rows', jsonb_build_array(x.overlap, x.fresh)));
    if s->>'outcome' <> 'STAGED' or (s->>'rejected')::int <> 1 or s->'rows'->0->>'status' <> 'REJECTED'
       or s->'rows'->0->'issues'->0->>'code' <> 'DUPLICATE_IN_TENANT' or s->'rows'->1->>'status' <> 'VALID' then
      raise exception 'C14 TEST FAILED: overlap case %: the overlapping row was not rejected as DUPLICATE_IN_TENANT: %.', x.label, s;
    end if;
    r := mfin.fn_mfin_import_discard(jsonb_build_object('jobId', s->'jobId', 'reason', 'C14 test overlap'));
    v_refused := v_refused || jsonb_build_object('overlap_' || x.label, s->'rows'->0->'issues'->0);
  end loop;

  -- The job STEP 3 back-dates.
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'customer',
         'rows', jsonb_build_array(jsonb_build_object('code', t || '-X', 'name', 'Expires'))));
  v_jobs := v_jobs || jsonb_build_object('expired', s->'jobId');

  -- Non-holder: refused stage, commit and discard (raised, 42501).
  if v_noprv is not null then
    perform set_config('request.jwt.claims', json_build_object('sub', v_noprv, 'role', 'authenticated')::text, true);
    perform set_config('request.jwt.claim.sub', v_noprv, true);
    foreach v_msg in array array['stage', 'commit', 'discard'] loop
      begin
        if v_msg = 'stage' then
          perform mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'customer', 'rows', jsonb_build_array(jsonb_build_object('code', t || '-N', 'name', 'n'))));
        elsif v_msg = 'commit' then perform mfin.fn_mfin_import_commit(jsonb_build_object('jobId', v_jobs->'expired'));
        else perform mfin.fn_mfin_import_discard(jsonb_build_object('jobId', v_jobs->'expired')); end if;
        raise exception 'C14 TEST FAILED: a user without IMPORT could %.', v_msg;
      exception when others then
        if sqlerrm like 'C14 TEST FAILED%' or sqlerrm not like 'You do not have permission%' then
          raise exception 'C14 TEST FAILED: the user without IMPORT was refused % for the wrong reason: %', v_msg, sqlerrm;
        end if;
        v_refused := v_refused || jsonb_build_object('nonHolder_' || v_msg, sqlerrm);
      end;
    end loop;
  end if;
  v_msg := gen_random_uuid()::text;
  perform set_config('request.jwt.claims', json_build_object('sub', v_msg, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', v_msg, true);
  begin
    perform mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'customer', 'rows', jsonb_build_array(jsonb_build_object('code', 'x', 'name', 'x'))));
    raise exception 'C14 TEST FAILED: a session with no app user staged an import.';
  exception when others then
    if sqlerrm like 'C14 TEST FAILED%' then raise; end if;
    v_refused := v_refused || jsonb_build_object('sessionWithoutAppUser', sqlerrm);
  end;

  -- The old path still works — or, once C14b-6 has retired it (client execute revoked), is refused.
  if v_old is not null and not has_function_privilege('mfin.fn_mfin_import_run(text,text,jsonb,boolean)', 'execute') then
    perform set_config('request.jwt.claims', json_build_object('sub', v_old, 'role', 'authenticated')::text, true);
    perform set_config('request.jwt.claim.sub', v_old, true);
    begin
      perform mfin.fn_mfin_import_run('customer', 'c14-test-old.csv', jsonb_build_array(jsonb_build_object('code', t || '-O', 'name', 'Old path')), true);
      raise exception 'C14 TEST FAILED: fn_mfin_import_run is revoked but a client call ran.';
    exception when insufficient_privilege then
      v_out := v_out || jsonb_build_object('oldPathRetired', sqlerrm);
    end;
  elsif v_old is not null then
    perform set_config('request.jwt.claims', json_build_object('sub', v_old, 'role', 'authenticated')::text, true);
    perform set_config('request.jwt.claim.sub', v_old, true);
    v_rows := jsonb_build_array(jsonb_build_object('code', t || '-O', 'name', 'Old path'));
    r := mfin.fn_mfin_import_run('customer', 'c14-test-old.csv', v_rows, true);
    s := mfin.fn_mfin_import_run('customer', 'c14-test-old.csv', v_rows, false);
    if (r->>'valid')::int <> 1 or (s->>'created')::int <> 1 then
      raise exception 'C14 TEST FAILED: fn_mfin_import_run returned % (dry run) and % (run).', r, s;
    end if;
    v_out := v_out || jsonb_build_object('oldPath', jsonb_build_object('dryRunValid', r->'valid', 'created', s->'created', 'importJobId', s->'jobId'));
  end if;

  perform set_config('c14t.result', jsonb_build_object('committed', v_out, 'jobs', v_jobs, 'refused', v_refused)::text, true);
end $$;

-- STEP 3 — as postgres: one staged job is now 8 days old.
reset role;
update mfin.import_stage_job
   set staged_at = staged_at - interval '8 days', expires_at = expires_at - interval '8 days'
 where id = (current_setting('c14t.result')::jsonb->'jobs'->>'expired')::uuid and status = 'STAGED';

-- STEP 4 — as the importer: its commit is refused as expired.
set local role authenticated;
do $$
declare v_res jsonb := current_setting('c14t.result')::jsonb; r jsonb; p jsonb;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', current_setting('c14t.importer'), 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', current_setting('c14t.importer'), true);
  r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', v_res->'jobs'->'expired'));
  if r->>'outcome' <> 'REFUSED' or r->'refusal'->>'code' <> 'EXPIRED' or r->>'status' <> 'EXPIRED' then
    raise exception 'C14 TEST FAILED: committing a job staged 8 days ago returned %.', r;
  end if;
  p := mfin.fn_mfin_import_preview(jsonb_build_object('jobId', v_res->'jobs'->'expired'));
  if p->'rows'->0->'data' <> 'null'::jsonb then raise exception 'C14 TEST FAILED: the expired job still holds row data: %.', p; end if;
  perform set_config('c14t.result', jsonb_set(v_res, '{refused,expired}', r->'refusal')::text, true);
end $$;

-- STEP 5 — as postgres: audit trail, journals, data, and the report.
reset role;
do $$
declare
  v_res jsonb := current_setting('c14t.result')::jsonb;
  v_org bigint := current_setting('c14t.org')::bigint;
  v_imp uuid := current_setting('c14t.importer')::uuid;
  t text := 'C14T-' || current_setting('c14t.tag');
  v_audit jsonb; v_want jsonb; v_bad text; v_journals int;
  -- Overlap cases run: 2, or 3 when the book's first period is OPEN. Each stages 2, commits 1, discards 1.
  v_overlaps int := case when current_setting('c14t.pre_date') = '' then 2 else 3 end;
begin
  -- The audit trail of this run (this transaction's rows: occurred_at is the transaction's now()).
  select coalesce(jsonb_object_agg(k, n), '{}'::jsonb) into v_audit
  from (select e.event_type || coalesce(':' || (e.detail->>'refusal'), '') as k, count(*) as n
        from mfin.audit_event e
        where e.organization_id = v_org and e.actor = v_imp and e.occurred_at >= now()
          and e.event_type in ('IMPORT_STAGED', 'IMPORT_COMMITTED', 'IMPORT_DISCARDED', 'IMPORT_REFUSED')
        group by 1) x;
  -- A 6 + B 1 + C 4 + E 2 + expiry 1 + R 1 staged; A 6 + C 2 + E 1 + R 1 committed; C 1 discarded; plus k overlap cases.
  v_want := jsonb_build_object('IMPORT_STAGED', 15 + 2 * v_overlaps, 'IMPORT_COMMITTED', 10 + v_overlaps, 'IMPORT_DISCARDED', 1 + v_overlaps,
              'IMPORT_REFUSED:VALIDATION_FAILED', 2, 'IMPORT_REFUSED:DUPLICATE_CONTENT', 3,
              'IMPORT_REFUSED:COMMITTED_CANNOT_BE_DISCARDED', 1, 'IMPORT_REFUSED:EXPIRED', 1);
  if v_audit <> v_want then raise exception 'C14 TEST FAILED: audit rows are % ; expected %.', v_audit, v_want; end if;

  -- Journals: exactly the open-item commits (A's two, and one per overlap case); nothing from staging, previews or refusals.
  v_journals := (select count(*) from mfin.journal_entry) - current_setting('c14t.journals')::int;
  if v_journals <> 2 + v_overlaps then raise exception 'C14 TEST FAILED: % journal(s) were written; expected % (the open-item commits).', v_journals, 2 + v_overlaps; end if;
  if (select count(*) from mfin.ar_invoice i where i.id = (v_res->'committed'->'open-ar'->>'recordId')::uuid and i.posted_journal_entry_id is not null) <> 1
     or (select count(*) from mfin.ap_invoice i where i.id = (v_res->'committed'->'open-ap'->>'recordId')::uuid and i.posted_journal_entry_id is not null) <> 1 then
    raise exception 'C14 TEST FAILED: the opening invoice or bill is missing or was not posted.';
  end if;

  -- The records exist; the bad-row file and the losing re-validation wrote nothing.
  if not exists (select 1 from mfin.customer where id = (v_res->'committed'->'customer'->>'recordId')::uuid and customer_code = t || '-C')
     or not exists (select 1 from mfin.vendor where id = (v_res->'committed'->'vendor'->>'recordId')::uuid)
     or not exists (select 1 from mfin.project where id = (v_res->'committed'->'project'->>'recordId')::uuid)
     or not exists (select 1 from mfin.account where id = (v_res->'committed'->'account'->>'recordId')::uuid) then
    raise exception 'C14 TEST FAILED: a committed master-data record is missing.';
  end if;
  if exists (select 1 from mfin.customer where organization_id = v_org and upper(customer_code) in (upper(t || '-B1'), upper(t || '-B2'))) then
    raise exception 'C14 TEST FAILED: the file with a bad row wrote a customer.';
  end if;
  if (select count(*) from mfin.customer where organization_id = v_org and upper(customer_code) = upper(t || '-G')) <> 1
     or (select customer_name from mfin.customer where organization_id = v_org and upper(customer_code) = upper(t || '-G')) <> 'Second' then
    raise exception 'C14 TEST FAILED: the re-validated commit wrote a second % or overwrote it.', t || '-G';
  end if;

  -- Closed jobs hold no row data; committed jobs point at the live import's history row.
  select string_agg(j.id::text || ' ' || j.status, ', ') into v_bad
  from mfin.import_stage_job j join mfin.import_stage_row r on r.job_id = j.id
  where j.organization_id = v_org and j.staged_by = v_imp and j.staged_at >= now() - interval '9 days' and j.status <> 'STAGED' and r.payload is not null;
  if v_bad is not null then raise exception 'C14 TEST FAILED: closed jobs still hold row data: %.', v_bad; end if;
  if exists (select 1 from mfin.import_stage_job j left join mfin.import_job ij on ij.id = j.import_job_id
             where j.organization_id = v_org and j.staged_by = v_imp and j.status = 'COMMITTED' and j.staged_at >= now()
               and (ij.id is null or ij.status_code <> 'COMPLETED')) then
    raise exception 'C14 TEST FAILED: a committed job has no COMPLETED import_job history row.';
  end if;

  raise exception 'C14 TEST PASSED (rolled back, nothing saved): importer % (%) staged and committed all six types; one bad row committed nothing; same content (also re-sorted) refused after commit, allowed after discard; partly overlapping files: overlapping rows rejected%; expired and changed-data commits refused; %; old path %; audit rows exact.% REPORT: %',
    v_imp, current_setting('c14t.importer_roles'),
    case when v_overlaps = 2 then ' (open-ar before the first period not exercised: ' || current_setting('c14t.pre_why') || ')' else '' end,
    case when v_res->'refused' ? 'nonHolder_stage' then 'a user without IMPORT was refused' else 'no user without IMPORT was found (only the no-app-user refusal ran)' end,
    case when v_res->'committed' ? 'oldPath' then 'works' when v_res->'committed' ? 'oldPathRetired' then 'retired by C14b-6 (a client call was refused)'
         else 'not checked: nobody passes its CREATE check' end,
    case when current_setting('c14t.oa_exercised')::boolean then ''
         else ' OWNER/ACCOUNTANT import not exercised: ' || current_setting('c14t.oa_why') end,
    jsonb_pretty(v_res || jsonb_build_object('auditRows', v_audit, 'journalsWritten', v_journals));
end $$;

rollback;
