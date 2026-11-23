-- C14c — rolled-back test: the OLD import path (mfin.fn_mfin_import_run) refuses open-ar duplicates.
-- Amended in C14b-6: once C14b-6 has revoked client execute on fn_mfin_import_run, this test checks that a client call is
-- refused and passes on that (the duplicates it guards can no longer be reached by a client).
-- Paste the whole file into the Supabase SQL Editor and run it once. NOTHING IS SAVED: the test customer, its
-- opening invoices, their journals and the import history rows are rolled back with everything else.
--
-- Choose the organization on the line marked ▼ right after BEGIN: 'ZAPPOS' (221) or 'AMAZON' (180).
--
-- STEP 1, as postgres: C14c must be applied (else FAILED). Before anything else the organization must have one
-- active legal entity and an OPEN period covering today in the book the import uses (else STOPPED, nothing
-- done). It finds an OLD-PATH USER: an active app user with this organization active, no password change
-- pending, and the old import's own privileges for open invoices (CREATE on MFIN_ADM_IMPORT, MFIN_MI_CUSTOMER
-- and MFIN_MI_INVOICE). None = STOPPED with every candidate's reason.
-- STEP 2, as that user, all through fn_mfin_import_run (real runs, not dry runs):
--   a test customer; an opening invoice INV1 dated today;
--   a file [inv1 in lower case, INV9]: the first row is REJECTED as DUPLICATE_IN_TENANT, the second CREATED
--   (the fix rejects duplicates only, not new references);
--   if the book's first period is OPEN: an opening invoice INV2 dated before it (its line reads
--   "… (dated <date>)"), then INV2 again: REJECTED as DUPLICATE_IN_TENANT.
-- STEP 3, as postgres: exactly the expected opening invoices exist for the test customer, each posted once,
-- and the C14c VERIFY's duplicate rule finds no duplicate group for it.
--   ERROR: C14c TEST PASSED (rolled back, nothing saved). REPORT: {...}
--   ERROR: C14c TEST STOPPED (rolled back, nothing saved): <why>
--   ERROR: C14c TEST FAILED: <what, and what was found>

begin;

-- ▼ CHOOSE THE ORGANIZATION: 'ZAPPOS' or 'AMAZON' ▼
select set_config('c14ct.target', 'ZAPPOS', true);

create function pg_temp.c14ct_reason(p_uid uuid, p_org bigint)
returns text
language plpgsql
as $$
declare v_missing text[]; c text;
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
  foreach c in array array['MFIN_ADM_IMPORT', 'MFIN_MI_CUSTOMER', 'MFIN_MI_INVOICE'] loop
    if not admin.fn_has_interface_privilege_in_org(p_org, array[c], 'CREATE') then v_missing := v_missing || ('CREATE on ' || c); end if;
  end loop;
  return case when v_missing is null then null else 'lacks ' || array_to_string(v_missing, ', ') end;
end $$;

-- STEP 1 — as postgres.
do $$
declare
  v_org bigint := case upper(btrim(current_setting('c14ct.target'))) when 'ZAPPOS' then 221 when 'AMAZON' then 180 end;
  v_le_n int; v_le uuid; v_book uuid; v_book_code text; v_period_code text; v_first_start date; v_first_code text;
  c record; v_reason text; v_user uuid; v_roles text; v_why text := '';
begin
  if v_org is null then raise exception 'C14c TEST FAILED: c14ct.target must be ZAPPOS or AMAZON.'; end if;
  -- d22a3751… = C14c's fixed body; ff6b3fac… = the same after C14b-7c (true dates, posting date), which keeps C14c's fix.
  if (select md5(p.prosrc) from pg_proc p where p.oid = 'mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'::regprocedure)
     not in ('d22a3751951f783f201861ba5da83e3f', 'ff6b3fac7fcf430f5de4d74d120b0fc1') then
    raise exception 'C14c TEST FAILED: C14c is not applied (fn_mfin_import_run_core is not the fixed body).';
  end if;

  select count(*), min(id::text)::uuid into v_le_n, v_le from mfin.legal_entity where organization_id = v_org and status = 'ACTIVE';
  if v_le_n <> 1 then
    raise exception 'C14c TEST STOPPED (rolled back, nothing saved): org % has % active legal entities; this test''s rows rely on the import''s sole-legal-entity default. Nothing was done.', v_org, v_le_n;
  end if;
  select ab.id, to_jsonb(ab)->>'book_code' into v_book, v_book_code from mfin.accounting_book ab
  where ab.legal_entity_id = v_le and ab.status = 'ACTIVE' order by ab.created_at limit 1;
  select ap.status_code into v_period_code
  from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
  join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and ap.status = 'ACTIVE'
  where ab.id = v_book and current_date between ap.start_date and ap.end_date limit 1;
  if v_period_code is distinct from 'OPEN' then
    raise exception 'C14c TEST STOPPED (rolled back, nothing saved): in org %, book %, the accounting period covering today (%) is %. The opening invoices are dated today and the import refuses them unless that period is OPEN. Nothing was done.',
      v_org, coalesce(v_book_code, '(no active book)'), current_date, coalesce(v_period_code, 'missing');
  end if;
  select ap.start_date, ap.status_code into v_first_start, v_first_code
  from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
  join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and ap.status = 'ACTIVE'
  where ab.id = v_book order by ap.start_date limit 1;

  for c in
    select ur.auth_user_id as uid, string_agg(distinct r.role_code::text, ',' order by r.role_code::text) as roles
    from admin.user_role ur join admin.role r on r.role_id = ur.role_id
    where ur.organization_id = v_org and ur.status and ur.auth_user_id is not null
    group by ur.auth_user_id order by 1
  loop
    v_reason := pg_temp.c14ct_reason(c.uid, v_org);
    if v_reason is null then v_user := c.uid; v_roles := c.roles; exit; end if;
    v_why := v_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason);
  end loop;
  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
  if v_user is null then
    raise exception 'C14c TEST STOPPED (rolled back, nothing saved): nobody in org % can run the old import for open invoices. %', v_org, coalesce(nullif(v_why, ''), 'Nobody holds a role in this organization.');
  end if;

  perform set_config('c14ct.org', v_org::text, true);
  perform set_config('c14ct.user', v_user::text, true);
  perform set_config('c14ct.roles', v_roles, true);
  perform set_config('c14ct.tag', 'C14CT-' || upper(left(md5(random()::text), 6)), true);
  perform set_config('c14ct.pre_date', case when v_first_code = 'OPEN' then (v_first_start - 1)::text else '' end, true);
  perform set_config('c14ct.pre_why', case when v_first_start is null then 'the book has no period'
                                           when v_first_code <> 'OPEN' then format('the book''s first period (from %s) is %s', v_first_start, v_first_code)
                                           else '' end, true);
  perform set_config('c14ct.journals', (select count(*) from mfin.journal_entry)::text, true);
  perform set_config('c14ct.result', '{}', true);
end $$;

-- STEP 2 — as the old-path user, through fn_mfin_import_run.
set local role authenticated;
do $$
declare
  t text := current_setting('c14ct.tag'); v_day text := current_date::text; v_pre text := nullif(current_setting('c14ct.pre_date'), '');
  r jsonb; v_out jsonb := '{}'::jsonb;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', current_setting('c14ct.user'), 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', current_setting('c14ct.user'), true);

  -- Once C14b-6 has retired the old path (client execute revoked), what this test guards can no longer be reached by a
  -- client: check exactly that, and stop there.
  if not has_function_privilege('mfin.fn_mfin_import_run(text,text,jsonb,boolean)', 'execute') then
    begin
      perform mfin.fn_mfin_import_run('customer', 'c14c-test.csv', jsonb_build_array(jsonb_build_object('code', t || '-C', 'name', 'C14c test customer')), true);
      raise exception 'C14c TEST FAILED: fn_mfin_import_run is revoked but a client call ran.';
    exception when insufficient_privilege then
      raise exception 'C14c TEST PASSED (rolled back, nothing saved): C14b-6 has retired the old import path: as % (%), a client call to fn_mfin_import_run was refused (%), so its open-ar duplicate checks can no longer be bypassed by a client. REPORT: {}',
        current_setting('c14ct.user'), current_setting('c14ct.roles'), sqlerrm;
    end;
  end if;

  r := mfin.fn_mfin_import_run('customer', 'c14c-test.csv', jsonb_build_array(jsonb_build_object('code', t || '-C', 'name', 'C14c test customer')), false);
  if (r->>'created')::int <> 1 then raise exception 'C14c TEST FAILED: the test customer was not created: %.', r; end if;
  r := mfin.fn_mfin_import_run('open-ar', 'c14c-test.csv',
         jsonb_build_array(jsonb_build_object('customerCode', t || '-C', 'reference', t || '-INV1', 'invoiceDate', v_day, 'amount', '10.00')), false);
  if (r->>'created')::int <> 1 then raise exception 'C14c TEST FAILED: opening invoice INV1 was not created: %.', r; end if;

  -- Another letter case: rejected; a new reference in the same file: still created.
  r := mfin.fn_mfin_import_run('open-ar', 'c14c-test.csv', jsonb_build_array(
         jsonb_build_object('customerCode', t || '-C', 'reference', lower(t || '-INV1'), 'invoiceDate', v_day, 'amount', '10.00'),
         jsonb_build_object('customerCode', t || '-C', 'reference', t || '-INV9', 'invoiceDate', v_day, 'amount', '90.00')), false);
  if r->'rows'->0->>'status' <> 'REJECTED' or r->'rows'->0->'issues'->0->>'code' <> 'DUPLICATE_IN_TENANT'
     or r->'rows'->1->>'status' <> 'CREATED' then
    raise exception 'C14c TEST FAILED: a different-case duplicate was not rejected (or the new reference was): %.', r;
  end if;
  v_out := v_out || jsonb_build_object('otherCase', r->'rows'->0->'issues'->0, 'newReferenceInSameFile', r->'rows'->1->>'status');

  -- Dated before the first period: its line reads "… (dated <date>)". Imported once, then refused.
  if v_pre is not null then
    r := mfin.fn_mfin_import_run('open-ar', 'c14c-test.csv',
           jsonb_build_array(jsonb_build_object('customerCode', t || '-C', 'reference', t || '-INV2', 'invoiceDate', v_pre, 'amount', '20.00')), false);
    if (r->>'created')::int <> 1 then raise exception 'C14c TEST FAILED: opening invoice INV2 (dated %) was not created: %.', v_pre, r; end if;
    r := mfin.fn_mfin_import_run('open-ar', 'c14c-test.csv',
           jsonb_build_array(jsonb_build_object('customerCode', t || '-C', 'reference', t || '-INV2', 'invoiceDate', v_pre, 'amount', '21.00')), false);
    if r->'rows'->0->>'status' <> 'REJECTED' or r->'rows'->0->'issues'->0->>'code' <> 'DUPLICATE_IN_TENANT' then
      raise exception 'C14c TEST FAILED: a duplicate dated before the first period was not rejected: %.', r;
    end if;
    v_out := v_out || jsonb_build_object('beforeFirstPeriod', r->'rows'->0->'issues'->0);
  end if;
  perform set_config('c14ct.result', v_out::text, true);
end $$;

-- STEP 3 — as postgres: what exists, and the report.
reset role;
do $$
declare
  v_org bigint := current_setting('c14ct.org')::bigint; t text := current_setting('c14ct.tag');
  v_res jsonb := current_setting('c14ct.result')::jsonb; v_pre boolean := current_setting('c14ct.pre_date') <> '';
  v_cust uuid; v_n int; v_groups int; v_journals int; v_want int := case when current_setting('c14ct.pre_date') <> '' then 3 else 2 end;
begin
  select id into v_cust from mfin.customer where organization_id = v_org and customer_code = t || '-C';
  select count(*) into v_n from mfin.ar_invoice i where i.customer_id = v_cust and i.status_code is distinct from 'VOID';
  if v_n <> v_want then raise exception 'C14c TEST FAILED: the test customer has % opening invoice(s); expected % (INV1, INV9%).', v_n, v_want, case when v_pre then ', INV2' else '' end; end if;
  v_journals := (select count(*) from mfin.journal_entry) - current_setting('c14ct.journals')::int;
  if v_journals <> v_want then raise exception 'C14c TEST FAILED: % journal(s) were written; expected % (one per opening invoice).', v_journals, v_want; end if;
  -- The VERIFY's rule: same customer, same reference ignoring case and the "(dated …)" suffix.
  select count(*) into v_groups from (
    select upper(regexp_replace(substr(l.description, length('Opening balance — ') + 1), ' \(dated \d{4}-\d{2}-\d{2}\)$', ''))
    from mfin.ar_invoice i join mfin.ar_invoice_line l on l.ar_invoice_id = i.id
    where i.customer_id = v_cust and l.description like 'Opening balance — %' and i.status_code is distinct from 'VOID'
    group by 1 having count(distinct i.id) > 1) g;
  if v_groups <> 0 then raise exception 'C14c TEST FAILED: % duplicate opening-invoice group(s) exist for the test customer.', v_groups; end if;

  raise exception 'C14c TEST PASSED (rolled back, nothing saved): as % (%), fn_mfin_import_run rejected a different-case duplicate as DUPLICATE_IN_TENANT while still creating a new reference in the same file; %; % opening invoice(s), % journal(s), no duplicates. REPORT: %',
    current_setting('c14ct.user'), current_setting('c14ct.roles'),
    case when v_pre then 'a duplicate dated before the first period was rejected too'
         else 'the duplicate dated before the first period was not exercised: ' || current_setting('c14ct.pre_why') end,
    v_n, v_journals, jsonb_pretty(v_res);
end $$;

rollback;
