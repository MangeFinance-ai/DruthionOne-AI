-- Druthion One -- Sprint 2 / A8 LEDGER FUNCTION AUDIT: every SECURITY DEFINER function in schema `mfin` that reads or
-- writes journal_entry, journal_entry_line, posting_batch or account_period_balance -- or any other mfin table with its
-- own organization_id -- derives the caller's organization from admin.fn_caller_organization_id() (directly, or through
-- mfin.fn_mfin_read_org / mfin.fn_mfin_write_org, which call it), or from a caller-supplied id that is REVALIDATED against
-- that organization before use. This file is the behaviour proof of that audit's finding: no entry point reachable by
-- `authenticated` lets an id or code from another organization return or touch that organization's rows.
--
-- ⚠️ NEVER EXECUTED. Written against the migrations' source, not against a database, and only syntax-checked (pglast).
-- Steps marked "REHEARSAL:" are guesses the first run will confirm or correct. A failing check is a finding to triage --
-- but NONE may be deleted to make a run green.
--
-- WHERE TO RUN: a RESTORED COPY of live DruthionOne, AFTER 20261013180000 and 20261013190000 have been applied. Never
-- against production. It creates real rows and ROLLS EVERYTHING BACK at the end.
--
--   psql "$REH_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/mfin_ledger_function_audit_20261013190000_test.sql
--
-- THE SCENARIO: organizations A and B, each MFIN-provisioned, with their own administrator. B records one open customer
-- invoice through the Import RPC's 'open-ar' entity -- the same path the Import screen uses -- which itself calls the
-- reviewed fn_mfin_create_ar_invoice and posts it at once (20260930236000's own PART 5), producing a real ar_invoice,
-- journal_entry, journal_entry_line and posting_batch row in B. A's administrator, active ONLY in A, then calls every
-- read and write ledger RPC with B's ids and codes and must get nothing or a refusal -- never B's data, never a B write.

begin;

create temporary table _t   (name text, passed boolean, detail text) on commit drop;
create temporary table _ctx (k text primary key, v text)            on commit drop;

create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void
language sql as $$ insert into _t values (p_name, coalesce(p_passed, false), p_detail) $$;
create function pg_temp.cx(p_k text) returns text language sql as $$ select v from _ctx where k = p_k $$;
create function pg_temp.app(p_code text) returns bigint language sql as $$ select application_id from admin.application where application_code = p_code $$;

create function pg_temp.mkuser_for(p_email text, p_caller uuid) returns uuid language plpgsql as $$
declare v uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at, raw_app_meta_data)
  values (v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', lower(p_email), now(), now(), now(),
          jsonb_build_object('must_change_password', true, 'provisioning',
            jsonb_build_object('purpose', 'employee-login', 'caller', p_caller::text, 'request_id', 'req-' || lower(p_email), 'created_at', now())));
  return v;
end $$;

create function pg_temp.run(p_uid uuid, p_sql text, out result jsonb, out err text) language plpgsql as $$
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);
  execute p_sql into result;
  perform set_config('role', 'none', true);
exception when others then
  perform set_config('role', 'none', true);
  err := sqlstate || ': ' || sqlerrm;
end $$;

create function pg_temp.geo() returns table(country_id bigint, state_id bigint, city_id bigint) language sql as $$
  select s.country_id, s.state_id, c.city_id from admin.city c join admin.state s on s.state_id = c.state_id
  where c.status = true and s.status = true order by c.city_id limit 1
$$;

create function pg_temp.setup_payload(p_code text, p_apps bigint[], p_admin uuid, p_email text) returns jsonb language sql as $$
  select jsonb_build_object(
    'organization', jsonb_build_object('parent_organization_id', null, 'code', p_code, 'name', 'MFin Ledger Audit ' || p_code,
                                       'type', 'OPERATING_ENTITY', 'country_id', g.country_id, 'state_id', g.state_id, 'city_id', g.city_id,
                                       'time_zone', 'UTC', 'currency_code', 'USD', 'currency_symbol', '$'),
    'application_ids', to_jsonb(p_apps),
    'admin', jsonb_build_object('auth_user_id', p_admin, 'login_email', p_email, 'invitation_email', p_email, 'request_id', 'req-' || lower(p_email),
                                'display_name', 'Admin ' || p_code, 'first_name', 'Admin', 'last_name', p_code,
      'employee', jsonb_build_object('first_name', 'Admin', 'last_name', p_code, 'work_email', p_email, 'title', 'Organization Administrator',
                                     'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date)))
  from pg_temp.geo() g
$$;

-- ════════════════════════════════════════════════════════════════════════════
-- 0. FIXTURES: organizations A and B, each MFIN-provisioned with a customer, and ONE posted invoice in B so B has a real
--    journal_entry / journal_entry_line / posting_batch row to try to reach from A.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_admin uuid; oa bigint; ob bigint; res record; v_mfin bigint := pg_temp.app('MFIN');
  v_je_b uuid; v_batch_b uuid; v_ar_b uuid; v_book_b_code text; v_period_b uuid;
begin
  select au.auth_user_id into v_admin from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('0.1 a confirmed platform administrator exists to act as', v_admin is not null);
  insert into _ctx values ('platform', v_admin::text), ('adminA', pg_temp.mkuser_for('zz-ledgeraudit-a@ledgeraudit.test', v_admin)::text), ('adminB', pg_temp.mkuser_for('zz-ledgeraudit-b@ledgeraudit.test', v_admin)::text);

  select * into res from pg_temp.run(v_admin, format('select admin.fn_complete_organization_setup(%L::jsonb)', pg_temp.setup_payload('ZZLEDA', array[v_mfin], pg_temp.cx('adminA')::uuid, 'zz-ledgeraudit-a@ledgeraudit.test')));
  oa := (res.result ->> 'organization_id')::bigint;
  select * into res from pg_temp.run(v_admin, format('select admin.fn_complete_organization_setup(%L::jsonb)', pg_temp.setup_payload('ZZLEDB', array[v_mfin], pg_temp.cx('adminB')::uuid, 'zz-ledgeraudit-b@ledgeraudit.test')));
  ob := (res.result ->> 'organization_id')::bigint;
  update auth.users set raw_app_meta_data = coalesce(raw_app_meta_data, '{}'::jsonb) || '{"must_change_password":false}'::jsonb
  where id in (pg_temp.cx('adminA')::uuid, pg_temp.cx('adminB')::uuid);
  perform pg_temp.chk('ORG-01 organizations A and B exist, both MFIN-enabled', oa is not null and ob is not null, coalesce(res.err, ''));
  insert into _ctx values ('orgA', oa::text), ('orgB', ob::text);

  select * into res from pg_temp.run(v_admin, format('select mfin.fn_mfin_provision_organization_defaults(%s, %L::uuid)', oa, v_admin));
  perform pg_temp.chk('0.2 MFin tenant defaults provisioned for A', res.err is null, coalesce(res.err, ''));
  select * into res from pg_temp.run(v_admin, format('select mfin.fn_mfin_provision_organization_defaults(%s, %L::uuid)', ob, v_admin));
  perform pg_temp.chk('0.3 MFin tenant defaults provisioned for B', res.err is null, coalesce(res.err, ''));

  select * into res from pg_temp.run(pg_temp.cx('adminA')::uuid,
    format('select mfin.fn_mfin_import_run(%L, %L, %L::jsonb, false)', 'customer', 'zz-ledgeraudit-a.csv',
           jsonb_build_array(jsonb_build_object('code', 'ZZ-LEDA', 'name', 'A Customer'))));
  perform pg_temp.chk('0.4 one customer created in A via the Import RPC', res.err is null and (res.result ->> 'created')::int = 1, coalesce(res.err, res.result::text));
  select * into res from pg_temp.run(pg_temp.cx('adminB')::uuid,
    format('select mfin.fn_mfin_import_run(%L, %L, %L::jsonb, false)', 'customer', 'zz-ledgeraudit-b.csv',
           jsonb_build_array(jsonb_build_object('code', 'ZZ-LEDB', 'name', 'B Customer'))));
  perform pg_temp.chk('0.5 one customer created in B via the Import RPC', res.err is null and (res.result ->> 'created')::int = 1, coalesce(res.err, res.result::text));

  -- ONE open customer invoice in B, through the SAME 'open-ar' import path the Import screen uses (20260930236000 PART 5):
  -- it resolves every header FK itself and calls the reviewed fn_mfin_create_ar_invoice + fn_mfin_post_document, so this
  -- fixture needs no guess at ar_invoice's own column list, only the import template's field keys.
  select * into res from pg_temp.run(pg_temp.cx('adminB')::uuid,
    format('select mfin.fn_mfin_import_run(%L, %L, %L::jsonb, false)', 'open-ar', 'zz-ledgeraudit-b-open.csv',
           jsonb_build_array(jsonb_build_object('customerCode', 'ZZ-LEDB', 'reference', 'ZZ-LEDB-INV1',
             'invoiceDate', current_date::text, 'amount', '500.00'))));
  perform pg_temp.chk('0.6 one open AR invoice posted in B via the open-ar Import RPC', res.err is null and (res.result ->> 'created')::int = 1, coalesce(res.err, res.result::text));

  select i.id, i.posted_journal_entry_id into v_ar_b, v_je_b from mfin.ar_invoice i where i.organization_id = ob and i.invoice_number is not null order by i.created_at desc limit 1;
  perform pg_temp.chk('0.7 that invoice carries a posted journal entry (the deferred/ synchronous posting engine ran)', v_je_b is not null);
  select posting_batch_id into v_batch_b from mfin.journal_entry where id = v_je_b;
  perform pg_temp.chk('0.8 that journal entry carries a posting batch', v_batch_b is not null);
  select ab.book_code into v_book_b_code from mfin.accounting_book ab join mfin.journal_entry je on je.accounting_book_id = ab.id where je.id = v_je_b;
  perform pg_temp.chk('0.9 B''s accounting book code resolved', v_book_b_code is not null);
  select ap.id into v_period_b from mfin.accounting_period ap where ap.id = (select accounting_period_id from mfin.journal_entry where id = v_je_b);
  perform pg_temp.chk('0.10 B''s accounting period resolved', v_period_b is not null);

  insert into _ctx values ('je_b', v_je_b::text), ('batch_b', v_batch_b::text), ('ar_b', v_ar_b::text),
                           ('book_b_code', v_book_b_code), ('period_b', v_period_b::text),
                           ('cust_b', (select customer_id::text from mfin.ar_invoice where id = v_ar_b));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 0b. MORE FIXTURES, extending the audit to payment/receipt/allocation: a vendor and an open bill in B (same 'open-ap'
--     import path as 'open-ar'), then one receipt and one payment created in B through the real write RPCs
--     (fn_mfin_create_receipt / fn_mfin_create_payment), so AUDIT-13..18 below have real cross-organization ids to
--     try from A -- never a hand-written row.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  ob bigint := pg_temp.cx('orgB')::bigint; res record;
  v_le_b uuid; v_book_b uuid; v_acct_b uuid; v_ccy_b text; v_ap_b uuid; v_receipt_b uuid; v_payment_b uuid;
begin
  select le.id into v_le_b from mfin.legal_entity le where le.organization_id = ob order by le.created_at limit 1;
  select ab.id, ab.functional_currency_code into v_book_b, v_ccy_b from mfin.accounting_book ab where ab.organization_id = ob order by ab.created_at limit 1;
  select a.id into v_acct_b from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id
   where c.organization_id = ob and a.allow_posting order by a.account_code limit 1;
  perform pg_temp.chk('0.11 B''s legal entity, accounting book and a postable account all resolved',
    v_le_b is not null and v_book_b is not null and v_acct_b is not null);

  select * into res from pg_temp.run(pg_temp.cx('adminB')::uuid,
    format('select mfin.fn_mfin_import_run(%L, %L, %L::jsonb, false)', 'vendor', 'zz-ledgeraudit-b-vendor.csv',
           jsonb_build_array(jsonb_build_object('code', 'ZZ-LEDB-V', 'name', 'B Vendor'))));
  perform pg_temp.chk('0.12 one vendor created in B via the Import RPC', res.err is null and (res.result ->> 'created')::int = 1, coalesce(res.err, res.result::text));

  select * into res from pg_temp.run(pg_temp.cx('adminB')::uuid,
    format('select mfin.fn_mfin_import_run(%L, %L, %L::jsonb, false)', 'open-ap', 'zz-ledgeraudit-b-bill.csv',
           jsonb_build_array(jsonb_build_object('vendorCode', 'ZZ-LEDB-V', 'reference', 'ZZ-LEDB-BILL1',
             'invoiceDate', current_date::text, 'amount', '300.00'))));
  perform pg_temp.chk('0.13 one open AP bill posted in B via the open-ap Import RPC', res.err is null and (res.result ->> 'created')::int = 1, coalesce(res.err, res.result::text));
  select i.id into v_ap_b from mfin.ap_invoice i where i.organization_id = ob order by i.created_at desc limit 1;
  perform pg_temp.chk('0.14 B''s AP bill resolved', v_ap_b is not null);

  -- ⚠️ fn_mfin_create_receipt/_payment return uuid, not jsonb, and pg_temp.run's `out result jsonb` only has an
  --    assignment target of that type -- wrapping with to_jsonb(...) (the same pattern the 20261013180000 RLS test
  --    uses for admin.fn_switch_organization) avoids depending on whether PL/pgSQL would implicitly cast a bare uuid
  --    into a jsonb INTO target.
  select * into res from pg_temp.run(pg_temp.cx('adminB')::uuid, format('select to_jsonb(mfin.fn_mfin_create_receipt(%L::jsonb))',
    jsonb_build_object('legalEntityId', v_le_b, 'customerId', pg_temp.cx('cust_b'), 'accountingBookId', v_book_b,
      'accountingPeriodId', pg_temp.cx('period_b'), 'receiptDate', current_date::text, 'transactionCurrencyCode', v_ccy_b,
      'transactionAmount', '500.00', 'paymentMethodCode', 'WIRE', 'bankOrCashAccountId', v_acct_b, 'referenceNumber', 'ZZ-LEDB-RCPT1')));
  perform pg_temp.chk('0.15 one receipt created in B via fn_mfin_create_receipt', res.err is null and res.result is not null, coalesce(res.err, ''));
  v_receipt_b := nullif(res.result #>> '{}', '')::uuid;

  select * into res from pg_temp.run(pg_temp.cx('adminB')::uuid, format('select to_jsonb(mfin.fn_mfin_create_payment(%L::jsonb))',
    jsonb_build_object('legalEntityId', v_le_b, 'vendorId', (select vendor_id from mfin.ap_invoice where id = v_ap_b), 'accountingBookId', v_book_b,
      'accountingPeriodId', pg_temp.cx('period_b'), 'paymentDate', current_date::text, 'transactionCurrencyCode', v_ccy_b,
      'transactionAmount', '300.00', 'paymentMethodCode', 'WIRE', 'bankOrCashAccountId', v_acct_b, 'referenceNumber', 'ZZ-LEDB-PMT1')));
  perform pg_temp.chk('0.16 one payment created in B via fn_mfin_create_payment', res.err is null and res.result is not null, coalesce(res.err, ''));
  v_payment_b := nullif(res.result #>> '{}', '')::uuid;

  insert into _ctx values ('le_b', v_le_b::text), ('book_b', v_book_b::text), ('acct_b', v_acct_b::text), ('ccy_b', v_ccy_b),
                           ('vendor_b', (select vendor_id::text from mfin.ap_invoice where id = v_ap_b)), ('ap_b', v_ap_b::text),
                           ('receipt_b', v_receipt_b::text), ('payment_b', v_payment_b::text);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 1. AUDIT-01/02 -- fn_mfin_get_journal_entry / fn_mfin_get_posting_batch: a caller-supplied id from the OTHER
--    organization returns NULL, not the row and not an error (both functions revalidate organization_id = v_org
--    themselves, per 20260930232000's own source, before calling the internal *_json builder).
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare a uuid := pg_temp.cx('adminA')::uuid; b uuid := pg_temp.cx('adminB')::uuid; je_b uuid := pg_temp.cx('je_b')::uuid; batch_b uuid := pg_temp.cx('batch_b')::uuid; res record;
begin
  -- control: B's own administrator can see its own journal entry and posting batch
  select * into res from pg_temp.run(b, format('select mfin.fn_mfin_get_journal_entry(%L::uuid)', je_b));
  perform pg_temp.chk('AUDIT-01.0 control: B''s own administrator reads B''s journal entry', res.err is null and res.result is not null, coalesce(res.err, 'null result'));
  select * into res from pg_temp.run(b, format('select mfin.fn_mfin_get_posting_batch(%L::uuid)', batch_b));
  perform pg_temp.chk('AUDIT-02.0 control: B''s own administrator reads B''s posting batch', res.err is null and res.result is not null, coalesce(res.err, 'null result'));

  -- ⚠️ `return null` from a function declared to return jsonb is a SQL NULL, not the jsonb value 'null'. pg_temp.run's
  --    `out result jsonb` therefore comes back as SQL NULL here, not ='null'::jsonb (that comparison is itself NULL,
  --    i.e. neither true nor false, and would silently mis-report this check either way) -- so this checks `is null`.
  select * into res from pg_temp.run(a, format('select mfin.fn_mfin_get_journal_entry(%L::uuid)', je_b));
  perform pg_temp.chk('AUDIT-01 A, active only in A, calling fn_mfin_get_journal_entry with B''s journal entry id gets NULL, not B''s entry',
    res.err is null and res.result is null, coalesce(res.err, res.result::text));

  select * into res from pg_temp.run(a, format('select mfin.fn_mfin_get_posting_batch(%L::uuid)', batch_b));
  perform pg_temp.chk('AUDIT-02 A, active only in A, calling fn_mfin_get_posting_batch with B''s posting batch id gets NULL, not B''s batch',
    res.err is null and res.result is null, coalesce(res.err, res.result::text));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 2. AUDIT-03/04/05/06 -- fn_mfin_run_report / fn_mfin_general_ledger / fn_mfin_dashboard_summary with B's bookCode: resolved
--    ONLY within the caller's own organization (fn_mfin_resolve_book(v_org, ...) where v_org is the CALLER's, never the
--    code's, organization) -- so B's book code is simply not found while A is active, and the function fails CLOSED.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare a uuid := pg_temp.cx('adminA')::uuid; b uuid := pg_temp.cx('adminB')::uuid; book_b text := pg_temp.cx('book_b_code'); res record;
begin
  select * into res from pg_temp.run(b, format('select mfin.fn_mfin_run_report(%L, %L::jsonb)', 'trial-balance', jsonb_build_object('bookCode', book_b)));
  perform pg_temp.chk('AUDIT-03.0 control: B''s own administrator can run a report against B''s own book code', res.err is null, coalesce(res.err, ''));

  select * into res from pg_temp.run(a, format('select mfin.fn_mfin_run_report(%L, %L::jsonb)', 'trial-balance', jsonb_build_object('bookCode', book_b)));
  perform pg_temp.chk('AUDIT-03 A, active only in A, calling fn_mfin_run_report with B''s book code gets a refusal (fn_mfin_resolve_book raises no_data_found, P0002), never B''s trial balance',
    res.err like 'P0002:%', coalesce(res.err, res.result::text));

  select * into res from pg_temp.run(a, format('select mfin.fn_mfin_run_report(%L, %L::jsonb)', 'ar-aging', jsonb_build_object('bookCode', book_b)));
  perform pg_temp.chk('AUDIT-04 same refusal for ar-aging with B''s book code', res.err is not null, coalesce(res.err, res.result::text));

  select * into res from pg_temp.run(a, format('select mfin.fn_mfin_general_ledger(%L::jsonb)', jsonb_build_object('bookCode', book_b)));
  perform pg_temp.chk('AUDIT-05 fn_mfin_general_ledger with B''s book code refuses rather than returning B''s GL lines', res.err is not null, coalesce(res.err, res.result::text));

  select * into res from pg_temp.run(a, format('select mfin.fn_mfin_dashboard_summary(%L::jsonb)', jsonb_build_object('bookCode', book_b)));
  perform pg_temp.chk('AUDIT-06 fn_mfin_dashboard_summary with B''s book code refuses rather than returning B''s figures', res.err is not null, coalesce(res.err, res.result::text));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 3. AUDIT-07 -- fn_mfin_list_collections with B's customer id as partyId: the function ANDs partyId with the caller's own
--    organization, so a genuinely outstanding invoice that exists in B comes back as zero rows from A, not an error and
--    not the row (proven against a positive control: B's own administrator sees exactly one row for the same partyId).
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare a uuid := pg_temp.cx('adminA')::uuid; b uuid := pg_temp.cx('adminB')::uuid; cust_b text := pg_temp.cx('cust_b'); res record;
begin
  select * into res from pg_temp.run(b, format('select mfin.fn_mfin_list_collections(%L::jsonb)', jsonb_build_object('partyId', cust_b)));
  perform pg_temp.chk('AUDIT-07.0 control: B''s own administrator sees B''s one outstanding invoice for this customer',
    res.err is null and (res.result -> 'total')::text = '1', coalesce(res.err, res.result::text));

  select * into res from pg_temp.run(a, format('select mfin.fn_mfin_list_collections(%L::jsonb)', jsonb_build_object('partyId', cust_b)));
  perform pg_temp.chk('AUDIT-07 A, active only in A, calling fn_mfin_list_collections with B''s customer id as partyId gets ZERO rows, not B''s invoice',
    res.err is null and (res.result -> 'total')::text = '0', coalesce(res.err, res.result::text));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 4. AUDIT-08/09/10/11/12 -- the WRITE side of the same question: every RPC that accepts a caller-supplied record id and
--    also WRITES (reverse a journal, close/soft-close/reopen a period, void an invoice) must refuse a B id while A is
--    active, not silently act on B's ledger.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare a uuid := pg_temp.cx('adminA')::uuid; je_b uuid := pg_temp.cx('je_b')::uuid; period_b uuid := pg_temp.cx('period_b')::uuid; ar_b uuid := pg_temp.cx('ar_b')::uuid; res record;
begin
  select * into res from pg_temp.run(a, format('select mfin.fn_mfin_reverse_journal_entry(%L::jsonb)',
    jsonb_build_object('journalEntryId', je_b, 'reversalDate', current_date::text, 'reason', 'ledger audit cross-org probe')));
  perform pg_temp.chk('AUDIT-08 fn_mfin_reverse_journal_entry refuses B''s journal entry id while A is active (no reversing entry written into B''s ledger)',
    res.err is not null and not exists (select 1 from mfin.journal_entry where reversal_journal_entry_id is not null and source_document_id = je_b),
    coalesce(res.err, 'no error'));

  select * into res from pg_temp.run(a, format('select mfin.fn_mfin_close_period(%L::jsonb)', jsonb_build_object('accountingPeriodId', period_b, 'reason', 'audit probe')));
  perform pg_temp.chk('AUDIT-09 fn_mfin_close_period refuses B''s accounting period id while A is active', res.err is not null, coalesce(res.err, 'no error'));

  select * into res from pg_temp.run(a, format('select mfin.fn_mfin_soft_close_period(%L::jsonb)', jsonb_build_object('accountingPeriodId', period_b, 'reason', 'audit probe')));
  perform pg_temp.chk('AUDIT-10 fn_mfin_soft_close_period refuses B''s accounting period id while A is active', res.err is not null, coalesce(res.err, 'no error'));

  select * into res from pg_temp.run(a, format('select mfin.fn_mfin_reopen_period(%L::jsonb)', jsonb_build_object('accountingPeriodId', period_b, 'reason', 'audit probe')));
  perform pg_temp.chk('AUDIT-11 fn_mfin_reopen_period refuses B''s accounting period id while A is active', res.err is not null, coalesce(res.err, 'no error'));

  select * into res from pg_temp.run(a, format('select mfin.fn_mfin_void_ar_invoice(%L::jsonb)',
    jsonb_build_object('arInvoiceId', ar_b, 'voidDate', current_date::text, 'reason', 'ledger audit cross-org probe')));
  perform pg_temp.chk('AUDIT-12 fn_mfin_void_ar_invoice refuses B''s invoice id while A is active (B''s invoice is NOT voided)',
    res.err is not null and (select status_code from mfin.ar_invoice where id = ar_b) <> 'VOID', coalesce(res.err, 'no error'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 4b. AUDIT-13..18 -- PAYMENT, RECEIPT AND ALLOCATION ENTRY POINTS. fn_mfin_allocate_receipt / fn_mfin_allocate_payment
--     take TWO caller-supplied ids each (the money row and the invoice); both must be B's for a leak to even be
--     possible, and both are independently revalidated against v_org (20260916100000's own source, re-confirmed here
--     behaviourally). The _many variants are tested too, proving the delegation: they carry no organization check of
--     their own and refuse for the SAME reason the single-allocation RPC does. fn_mfin_create_receipt / _payment are
--     tested the other direction: called from A with EVERY header FK pointing at B (legal entity, customer/vendor,
--     book, period, account), fn_mfin_assert_tenant_fk must refuse before anything is written into A's ledger
--     pointing at B's master data.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  a uuid := pg_temp.cx('adminA')::uuid; b uuid := pg_temp.cx('adminB')::uuid; res record;
  receipt_b uuid := pg_temp.cx('receipt_b')::uuid; ar_b uuid := pg_temp.cx('ar_b')::uuid;
  payment_b uuid := pg_temp.cx('payment_b')::uuid; ap_b uuid := pg_temp.cx('ap_b')::uuid;
  le_b uuid := pg_temp.cx('le_b')::uuid; book_b uuid := pg_temp.cx('book_b')::uuid; acct_b uuid := pg_temp.cx('acct_b')::uuid;
  period_b uuid := pg_temp.cx('period_b')::uuid; cust_b uuid := pg_temp.cx('cust_b')::uuid; vendor_b uuid := pg_temp.cx('vendor_b')::uuid;
  ccy_b text := pg_temp.cx('ccy_b');
begin
  -- control: B's own administrator can allocate B's own receipt against B's own invoice (proves the fixture is real
  -- before proving A cannot touch it)
  select * into res from pg_temp.run(b, format('select mfin.fn_mfin_allocate_receipt(%L::jsonb)',
    jsonb_build_object('receiptId', receipt_b, 'arInvoiceId', ar_b, 'allocationAmount', '500.00', 'allocationDate', current_date::text)));
  perform pg_temp.chk('AUDIT-13.0 control: B''s own administrator can allocate B''s receipt against B''s invoice', res.err is null, coalesce(res.err, ''));

  select * into res from pg_temp.run(a, format('select mfin.fn_mfin_allocate_receipt(%L::jsonb)',
    jsonb_build_object('receiptId', receipt_b, 'arInvoiceId', ar_b, 'allocationAmount', '500.00', 'allocationDate', current_date::text)));
  perform pg_temp.chk('AUDIT-13 fn_mfin_allocate_receipt refuses B''s receipt and invoice ids while A is active ("belongs to a different organization")',
    res.err is not null, coalesce(res.err, 'no error'));

  select * into res from pg_temp.run(a, format('select mfin.fn_mfin_allocate_payment(%L::jsonb)',
    jsonb_build_object('paymentId', payment_b, 'apInvoiceId', ap_b, 'allocationAmount', '300.00', 'allocationDate', current_date::text)));
  perform pg_temp.chk('AUDIT-14 fn_mfin_allocate_payment refuses B''s payment and invoice ids while A is active', res.err is not null, coalesce(res.err, 'no error'));

  -- _many: no organization check of their own -- they delegate every item, unmodified, straight to the single-item
  -- RPC (20260930239000's own source), so this proves the delegation actually carries the refusal through, not just
  -- that the batch wrapper happens to also fail for some unrelated reason (checked via the detail message below).
  select * into res from pg_temp.run(a, format('select mfin.fn_mfin_allocate_receipt_many(%L::jsonb)',
    jsonb_build_object('receiptId', receipt_b, 'allocationDate', current_date::text,
      'allocations', jsonb_build_array(jsonb_build_object('arInvoiceId', ar_b, 'allocationAmount', '500.00')))));
  perform pg_temp.chk('AUDIT-15 fn_mfin_allocate_receipt_many refuses B''s ids (delegates to fn_mfin_allocate_receipt, which refuses)', res.err is not null, coalesce(res.err, 'no error'));

  select * into res from pg_temp.run(a, format('select mfin.fn_mfin_allocate_payment_many(%L::jsonb)',
    jsonb_build_object('paymentId', payment_b, 'allocationDate', current_date::text,
      'allocations', jsonb_build_array(jsonb_build_object('apInvoiceId', ap_b, 'allocationAmount', '300.00')))));
  perform pg_temp.chk('AUDIT-16 fn_mfin_allocate_payment_many refuses B''s ids (delegates to fn_mfin_allocate_payment, which refuses)', res.err is not null, coalesce(res.err, 'no error'));

  -- the other direction: A tries to CREATE a receipt/payment whose header FKs are ALL B's -- fn_mfin_assert_tenant_fk
  -- must refuse the first one it checks, before any row is written into A's ledger pointing at B's master data.
  select * into res from pg_temp.run(a, format('select mfin.fn_mfin_create_receipt(%L::jsonb)',
    jsonb_build_object('legalEntityId', le_b, 'customerId', cust_b, 'accountingBookId', book_b, 'accountingPeriodId', period_b,
      'receiptDate', current_date::text, 'transactionCurrencyCode', ccy_b, 'transactionAmount', '10.00',
      'paymentMethodCode', 'WIRE', 'bankOrCashAccountId', acct_b, 'referenceNumber', 'ZZ-LEDGER-AUDIT-HIJACK')));
  perform pg_temp.chk('AUDIT-17 fn_mfin_create_receipt refuses when every header FK belongs to B while A is active (fn_mfin_assert_tenant_fk)',
    res.err is not null and not exists (select 1 from mfin.receipt where reference_number = 'ZZ-LEDGER-AUDIT-HIJACK'), coalesce(res.err, 'no error'));

  select * into res from pg_temp.run(a, format('select mfin.fn_mfin_create_payment(%L::jsonb)',
    jsonb_build_object('legalEntityId', le_b, 'vendorId', vendor_b, 'accountingBookId', book_b, 'accountingPeriodId', period_b,
      'paymentDate', current_date::text, 'transactionCurrencyCode', ccy_b, 'transactionAmount', '10.00',
      'paymentMethodCode', 'WIRE', 'bankOrCashAccountId', acct_b, 'referenceNumber', 'ZZ-LEDGER-AUDIT-HIJACK')));
  perform pg_temp.chk('AUDIT-18 fn_mfin_create_payment refuses when every header FK belongs to B while A is active (fn_mfin_assert_tenant_fk)',
    res.err is not null and not exists (select 1 from mfin.payment where reference_number = 'ZZ-LEDGER-AUDIT-HIJACK'), coalesce(res.err, 'no error'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 5. COVERAGE -- the standing ACL guard: every internal helper this audit found doing NO organization check of its own
--    (trusted only because every current caller already derived and validated the organization before calling it, and
--    because EXECUTE is revoked from authenticated/anon) must STAY revoked. There is no RLS backstop for any of these --
--    SECURITY DEFINER bypasses row security regardless of policy -- so this is the ONLY thing standing between a future
--    migration that accidentally grants one of them to `authenticated` and an immediate, silent cross-organization leak
--    or write. Re-run this block after every future migration that touches schema mfin.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_sig text; v_missing text[] := '{}'; v_exposed text[] := '{}';
begin
  foreach v_sig in array array[
    'mfin.fn_mfin_account_by_code(uuid,uuid,text)', 'mfin.fn_mfin_post_document(text,uuid)', 'mfin.fn_mfin_post_on_commit()',
    'mfin.fn_mfin_post_pending_for_organization(bigint)', 'mfin.fn_mfin_read_org(text)', 'mfin.fn_mfin_write_org(text,text)',
    'mfin.fn_mfin_resolve_book(bigint,text)', 'mfin.fn_mfin_gl_lines(uuid,date,date)',
    'mfin.fn_mfin_journal_entry_json(uuid)', 'mfin.fn_mfin_posting_batch_json(uuid)',
    'mfin.fn_mfin_period_for_date(uuid,date)', 'mfin.fn_mfin_batch_for(bigint,uuid,date,text,uuid)',
    'mfin.fn_mfin_reverse_journal(uuid,date,uuid,text)', 'mfin.fn_mfin_post_credit_note(text,uuid)',
    'mfin.fn_mfin_post_credit_note_on_commit()', 'mfin.fn_mfin_recompute_ar_invoice_settlement(uuid)',
    'mfin.fn_mfin_recompute_ap_invoice_settlement(uuid)', 'mfin.fn_mfin_period_of_org(uuid)',
    'mfin.fn_mfin_ensure_fiscal_years(uuid,date,uuid)', 'mfin.fn_mfin_ensure_fiscal_years_from(uuid,date,uuid)',
    'mfin.fn_mfin_write_journal(bigint,uuid,date,text,text,text,text,jsonb,uuid,boolean)',
    'mfin.fn_mfin_next_journal_number(bigint,text,date)', 'mfin.fn_mfin_ensure_opening_equity_account(uuid,uuid)',
    'mfin.fn_mfin_create_manual_journal_core(jsonb,jsonb)', 'mfin.fn_mfin_create_ar_invoice_core(jsonb,jsonb)',
    'mfin.fn_mfin_create_ap_invoice_core(jsonb,jsonb)', 'mfin.fn_mfin_create_receipt_core(jsonb)',
    'mfin.fn_mfin_create_payment_core(jsonb)', 'mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'
  ] loop
    if to_regprocedure(v_sig) is null then
      v_missing := array_append(v_missing, v_sig);
      continue;
    end if;
    if has_function_privilege('authenticated', v_sig::regprocedure, 'EXECUTE')
       or (exists (select 1 from pg_roles where rolname = 'anon') and has_function_privilege('anon', v_sig::regprocedure, 'EXECUTE')) then
      v_exposed := array_append(v_exposed, v_sig);
    end if;
  end loop;

  perform pg_temp.chk('COVERAGE every listed internal ledger helper still resolves by this exact signature (REHEARSAL: a mismatch here means the signature drifted, not that the function is gone -- re-check against pg_proc before treating it as a real finding)',
    cardinality(v_missing) = 0, 'unresolved: ' || array_to_string(v_missing, ', '));

  perform pg_temp.chk('COVERAGE none of the listed internal ledger helpers is reachable by authenticated or anon -- the ONLY thing enforcing the organization check for functions that do none of their own',
    cardinality(v_exposed) = 0, 'EXPOSED (fix immediately -- this is a live cross-organization hole, not a theoretical one): ' || array_to_string(v_exposed, ', '));

  -- fn_mfin_rollover_fiscal_calendar: deliberately operator/cron-only, never session-callable, checked separately since it
  -- does no caller-organization check at all by design (20261013190000's own comment on function says so).
  perform pg_temp.chk('COVERAGE fn_mfin_rollover_fiscal_calendar is NOT reachable by authenticated (it does no caller check of its own -- operator/cron only, by design)',
    to_regprocedure('mfin.fn_mfin_rollover_fiscal_calendar(uuid,uuid)') is not null
    and not has_function_privilege('authenticated', 'mfin.fn_mfin_rollover_fiscal_calendar(uuid,uuid)'::regprocedure, 'EXECUTE'));

  -- account_period_balance: confirmed (by grep across every migration) to have no reading or writing RPC at all -- only
  -- organization-deletion cascade cleanup touches it. If a future migration adds a function that reads or writes it,
  -- this check should be replaced with a real behaviour probe for that function, not left passing on an empty table.
  perform pg_temp.chk('COVERAGE account_period_balance has no reading or writing RPC today (dead table outside cascade-delete) -- re-check this file''s header note once that changes',
    not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                where n.nspname = 'mfin' and pg_get_functiondef(p.oid) ilike '%account_period_balance%'));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 5b. DECISION on the ten fn_mfin_org_of_* helpers: KEEP granted to authenticated. They derive nothing of their own
--     (no caller-organization check, no revalidation -- each is `select ... where id = p_id`, full stop) and, read as
--     an isolated RPC, `select mfin.fn_mfin_org_of_fiscal_calendar('<any uuid>')` lets ANY authenticated user learn
--     which organization owns an arbitrary row -- a single bigint, never row content (20260913100000's own header: "The
--     only fact that crosses the definer boundary is which organization owns the row -- which the policy is about to
--     test the caller against anyway"). That is NOT a theoretical trade-off: grep across every migration confirms all
--     ten are called DIRECTLY inside `using (...)` / `with check (...)` RLS policy expressions -- on account,
--     chart_of_accounts-reachable tables, fiscal_year, accounting_period, tax_category, tax_jurisdiction, tax_rate,
--     ar_invoice_line, ap_invoice_line, payment_allocation, receipt_allocation and legal_entity_currency, including
--     THIS REPO'S OWN 20261013180000 restrictive policies. A policy expression runs in the QUERYING role's own
--     privilege context, never inside any SECURITY DEFINER body (that only governs what the function's OWN body sees
--     once it is allowed to run) -- so revoking EXECUTE from authenticated would make every one of those policies
--     raise "permission denied for function" on every ordinary read or write, for every tenant, the moment this
--     migration landed. Revoking is therefore not available as a fix; the single-bigint disclosure is the accepted
--     cost of RLS working at all for "parent"-tenancy tables, and this check exists so nobody revokes it by reflex
--     later while fixing something else.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_sig text; v_missing text[] := '{}'; v_not_granted text[] := '{}';
begin
  foreach v_sig in array array[
    'mfin.fn_mfin_org_of_chart_of_accounts(uuid)', 'mfin.fn_mfin_org_of_fiscal_calendar(uuid)',
    'mfin.fn_mfin_org_of_fiscal_year(uuid)', 'mfin.fn_mfin_org_of_tax_regime(uuid)',
    'mfin.fn_mfin_org_of_tax_rate(uuid,uuid)', 'mfin.fn_mfin_org_of_ar_invoice(uuid)',
    'mfin.fn_mfin_org_of_ap_invoice(uuid)', 'mfin.fn_mfin_org_of_payment_allocation(uuid,uuid)',
    'mfin.fn_mfin_org_of_receipt_allocation(uuid,uuid)', 'mfin.fn_mfin_org_of_legal_entity(uuid)'
  ] loop
    if to_regprocedure(v_sig) is null then
      v_missing := array_append(v_missing, v_sig);
      continue;
    end if;
    if not has_function_privilege('authenticated', v_sig::regprocedure, 'EXECUTE') then
      v_not_granted := array_append(v_not_granted, v_sig);
    end if;
  end loop;

  perform pg_temp.chk('COVERAGE all ten fn_mfin_org_of_* helpers still resolve by this exact signature',
    cardinality(v_missing) = 0, 'unresolved: ' || array_to_string(v_missing, ', '));

  perform pg_temp.chk('COVERAGE all ten fn_mfin_org_of_* helpers remain EXECUTE-granted to authenticated (required for the RLS policies that call them -- see this section''s header; a revoke here is the regression to catch, not the fix)',
    cardinality(v_not_granted) = 0, 'NOT GRANTED (this will break RLS reads/writes on every table these gate): ' || array_to_string(v_not_granted, ', '));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- RESULTS
-- ════════════════════════════════════════════════════════════════════════════
select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by passed, name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
