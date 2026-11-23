\set ON_ERROR_STOP on
-- MFin v2 Sprint 2 behaviour: the AR invoice number PEEK (20261108100000), the persisted SERVICE PERIOD (20261108110000),
-- ROW VERSION / VERSION_CONFLICT (20261108120000), cross-organization refusals, golden totals and idempotent replay.
--
-- ⚠️ UNVERIFIED. Written in the repository only: no local Supabase stack or scratch database existed when this was written
--    (Docker not running, no psql), so NOT ONE of these checks has ever been executed (docs/mfin-v2/GAPS.md G1). Run it, and
--    fix what it finds, before trusting any line of it.
--
-- Run AFTER every migration in supabase/migrations/ INCLUDING the three 2026110812* ones, in the Supabase SQL editor or psql
-- against a SCRATCH project (supabase/scratch/). It creates two throwaway organizations (SP2A, SP2B) and two users and
-- COMMITS them (the onboarding function needs committed state): never run it against production.
-- The 50-parallel-creates check needs real concurrent sessions and lives in
-- supabase/local-rls-concurrency-tests/04_parallel_ar_invoice_numbers.mjs.
--
-- Style and helpers follow supabase/tests/mfin_master_data_integrity_test.sql.

select set_config('s.authA', 'dddddddd-0000-4000-8000-000000000001', false) \g /dev/null
select set_config('s.authB', 'dddddddd-0000-4000-8000-000000000002', false) \g /dev/null
insert into auth.users(id) values (current_setting('s.authA')::uuid), (current_setting('s.authB')::uuid);
insert into admin.app_user (email, display_name, status, auth_user_id, user_code, organization_id)
values ('sprint2.a@fixture.test', 'Sprint2 A', true, current_setting('s.authA')::uuid, 'SPR20001', null),
       ('sprint2.b@fixture.test', 'Sprint2 B', true, current_setting('s.authB')::uuid, 'SPR20002', null);
\set GA 'begin; set local role authenticated; set local request.jwt.claim.sub = ''dddddddd-0000-4000-8000-000000000001'';'
\set GB 'begin; set local role authenticated; set local request.jwt.claim.sub = ''dddddddd-0000-4000-8000-000000000002'';'

create or replace function pg_temp.chk(p_label text, p_got text, p_want text) returns void language plpgsql as $$
begin
  if p_got is distinct from p_want then raise exception '% FAILED: got [%], want [%]', p_label, p_got, p_want; end if;
  raise notice 'SP2 % ok', p_label;
end $$;
create or replace function pg_temp.refused(p_label text, p_sql text, p_state text, p_msg text default null) returns void language plpgsql as $$
begin
  begin execute p_sql;
  exception when others then
    if sqlstate = p_state and (p_msg is null or sqlerrm ilike '%' || p_msg || '%') then raise notice 'SP2 % ok (refused: %)', p_label, sqlerrm; return; end if;
    raise exception '% FAILED: wrong error % %', p_label, sqlstate, sqlerrm;
  end;
  raise exception '% FAILED: was allowed', p_label;
end $$;
grant execute on function pg_temp.chk(text, text, text) to authenticated;
grant execute on function pg_temp.refused(text, text, text, text) to authenticated;

-- ── two organizations, each onboarded by its own user ────────────────────────
:GA
select admin.fn_complete_organization_onboarding('SP2A', 'Sprint2 A Pvt Ltd', 'OPERATING_ENTITY', 1,
  (select state_id from admin.state where country_id = 1 limit 1), (select city_id from admin.city c join admin.state s using(state_id) where s.country_id = 1 limit 1),
  'Asia/Kolkata', 'INR', '₹', array[4]::bigint[]) \g /dev/null
commit;
:GB
select admin.fn_complete_organization_onboarding('SP2B', 'Sprint2 B Pvt Ltd', 'OPERATING_ENTITY', 1,
  (select state_id from admin.state where country_id = 1 limit 1), (select city_id from admin.city c join admin.state s using(state_id) where s.country_id = 1 limit 1),
  'Asia/Kolkata', 'INR', '₹', array[4]::bigint[]) \g /dev/null
commit;

select organization_id as orga from admin.organization where organization_code = 'SP2A' \gset
select organization_id as orgb from admin.organization where organization_code = 'SP2B' \gset
-- The ids each side needs, read as the table owner.
select le.id le, ab.id book, ap.id period, ap.fiscal_year_id fy,
       (select id from mfin.payment_term where organization_id = :orga and term_code = 'NET30') term,
       (select due_days::text from mfin.payment_term where organization_id = :orga and term_code = 'NET30') termdays,
       (select id from mfin.project where organization_id = :orga and project_code = 'GENERAL') proj,
       (select a.id from mfin.account a where a.chart_of_accounts_id = c.id and a.account_code = '4010') rev,
       (select a.id from mfin.account a where a.chart_of_accounts_id = c.id and a.account_code = '1100') ar
from mfin.legal_entity le join mfin.accounting_book ab on ab.legal_entity_id = le.id
join mfin.chart_of_accounts c on c.legal_entity_id = le.id
join mfin.fiscal_calendar fc on fc.legal_entity_id = le.id join mfin.fiscal_year fy on fy.fiscal_calendar_id = fc.id
join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and current_date between ap.start_date and ap.end_date
where le.organization_id = :orga \gset
select le.id leb, ap.id periodb,
       (select id from mfin.project where organization_id = :orgb and project_code = 'GENERAL') projb
from mfin.legal_entity le join mfin.fiscal_calendar fc on fc.legal_entity_id = le.id join mfin.fiscal_year fy on fy.fiscal_calendar_id = fc.id
join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and current_date between ap.start_date and ap.end_date
where le.organization_id = :orgb \gset
-- one customer per organization (committed as the owner; the customer screen is not under test here)
insert into mfin.customer (organization_id, legal_entity_id, customer_code, customer_name, default_currency_code, payment_term_id, receivable_account_id, created_by, updated_by)
select :orga, :'le', 'SP2-CUST', 'Sprint2 Customer', 'INR', :'term', :'ar', null, null
returning id as cust \gset
insert into mfin.customer (organization_id, legal_entity_id, customer_code, customer_name, default_currency_code, payment_term_id, receivable_account_id, created_by, updated_by)
select :orgb, :'leb', 'SP2-CUSTB', 'Other Org Customer', 'INR',
       (select id from mfin.payment_term where organization_id = :orgb and term_code = 'NET30'),
       (select a.id from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id where c.legal_entity_id = :'leb' and a.account_code = '1100'), null, null
returning id as custb \gset
select (select next_number from mfin.document_sequence where organization_id = :orga and legal_entity_id = :'le' and document_type_code = 'AR_INVOICE' and fiscal_year_id = :'fy') as seq0 \gset

-- ── STEP 1: the peek ─────────────────────────────────────────────────────────
:GA
select (mfin.fn_mfin_peek_ar_invoice_number(:'le', :'period'))->>'number' as peek1 \gset
select pg_temp.chk('01 the peek returns a number and no problem', (mfin.fn_mfin_peek_ar_invoice_number(:'le', :'period'))->>'problem', null);
select pg_temp.chk('02 the same peek twice gives the same number', (mfin.fn_mfin_peek_ar_invoice_number(:'le', :'period'))->>'number', :'peek1');
commit;
select pg_temp.chk('03 the peek did NOT advance the counter',
  (select next_number::text from mfin.document_sequence where organization_id = :orga and legal_entity_id = :'le' and document_type_code = 'AR_INVOICE' and fiscal_year_id = :'fy'), :'seq0'::text);

:GA
select mfin.fn_mfin_create_ar_invoice(
  jsonb_build_object('legalEntityId', :'le', 'customerId', :'cust', 'accountingBookId', :'book', 'accountingPeriodId', :'period',
    'paymentTermId', :'term', 'invoiceDate', current_date, 'dueDate', current_date, 'requestId', 'd0000000-0000-4000-8000-000000000001'),
  jsonb_build_array(jsonb_build_object('description', 'Consulting', 'quantity', 176, 'unitPrice', 62.00, 'projectId', :'proj', 'revenueAccountId', :'rev'))) as inv1 \gset
select pg_temp.chk('04 the number issued on create IS the number the peek predicted',
  (select invoice_number from mfin.ar_invoice where id = :'inv1'), :'peek1');
select pg_temp.chk('05 after the create the peek moves on', ((mfin.fn_mfin_peek_ar_invoice_number(:'le', :'period'))->>'number' = :'peek1')::text, 'false');
select pg_temp.chk('06 golden: 176 x 62.00 = 10,912.00', (select total_txn_amount::numeric::text from mfin.ar_invoice where id = :'inv1'), '10912.0000');
commit;

:GA
select pg_temp.refused('07 a legal entity of ANOTHER organization is refused by the peek',
  format($q$select mfin.fn_mfin_peek_ar_invoice_number(%L, %L)$q$, :'leb', :'period'), '42501', 'different organization');
select pg_temp.refused('08 an accounting period of ANOTHER organization is refused by the peek',
  format($q$select mfin.fn_mfin_peek_ar_invoice_number(%L, %L)$q$, :'le', :'periodb'), '42501', 'different organization');
commit;

-- ── cross-organization creates ───────────────────────────────────────────────
:GA
select pg_temp.refused('09 a customer of another organization is rejected on create',
  format($q$select mfin.fn_mfin_create_ar_invoice(jsonb_build_object('legalEntityId', %L, 'customerId', %L, 'accountingBookId', %L, 'accountingPeriodId', %L,
      'paymentTermId', %L, 'invoiceDate', current_date, 'dueDate', current_date),
      jsonb_build_array(jsonb_build_object('description', 'x', 'quantity', 1, 'unitPrice', 1, 'projectId', %L, 'revenueAccountId', %L)))$q$,
    :'le', :'custb', :'book', :'period', :'term', :'proj', :'rev'), '42501', 'customer');
select pg_temp.refused('10 a project of another organization is rejected on create',
  format($q$select mfin.fn_mfin_create_ar_invoice(jsonb_build_object('legalEntityId', %L, 'customerId', %L, 'accountingBookId', %L, 'accountingPeriodId', %L,
      'paymentTermId', %L, 'invoiceDate', current_date, 'dueDate', current_date),
      jsonb_build_array(jsonb_build_object('description', 'x', 'quantity', 1, 'unitPrice', 1, 'projectId', %L, 'revenueAccountId', %L)))$q$,
    :'le', :'cust', :'book', :'period', :'term', :'projb', :'rev'), '42501', 'project');
commit;
select pg_temp.chk('11 neither refusal consumed a number', (select next_number::text from mfin.document_sequence where organization_id = :orga and legal_entity_id = :'le' and document_type_code = 'AR_INVOICE' and fiscal_year_id = :'fy'), (:'seq0'::int + 1)::text);

-- ── golden totals, idempotent replay ─────────────────────────────────────────
:GA
select mfin.fn_mfin_create_ar_invoice(
  jsonb_build_object('legalEntityId', :'le', 'customerId', :'cust', 'accountingBookId', :'book', 'accountingPeriodId', :'period',
    'paymentTermId', :'term', 'invoiceDate', current_date, 'dueDate', current_date, 'requestId', 'd0000000-0000-4000-8000-000000000002'),
  jsonb_build_array(jsonb_build_object('description', 'JadeSNOW hours', 'quantity', 100, 'unitPrice', 45, 'projectId', :'proj', 'revenueAccountId', :'rev'))) as inv2 \gset
select pg_temp.chk('12 golden: 100 x 45 = 4,500.00', (select total_txn_amount::numeric::text from mfin.ar_invoice where id = :'inv2'), '4500.0000');
select pg_temp.chk('13 a repeat of the same requestId returns the FIRST invoice',
  mfin.fn_mfin_create_ar_invoice(
    jsonb_build_object('legalEntityId', :'le', 'customerId', :'cust', 'accountingBookId', :'book', 'accountingPeriodId', :'period',
      'paymentTermId', :'term', 'invoiceDate', current_date, 'dueDate', current_date, 'requestId', 'd0000000-0000-4000-8000-000000000002'),
    jsonb_build_array(jsonb_build_object('description', 'different', 'quantity', 1, 'unitPrice', 1, 'projectId', :'proj', 'revenueAccountId', :'rev')))::text, :'inv2');
commit;
select pg_temp.chk('14 ... and booked it once', (select count(*)::text from mfin.ar_invoice where organization_id = :orga and id = :'inv2'), '1');
select pg_temp.chk('15 ... and the replay consumed no number', (select next_number::text from mfin.document_sequence where organization_id = :orga and legal_entity_id = :'le' and document_type_code = 'AR_INVOICE' and fiscal_year_id = :'fy'), (:'seq0'::int + 2)::text);

-- ── STEP 2: the service period ───────────────────────────────────────────────
:GA
select mfin.fn_mfin_create_ar_invoice(
  jsonb_build_object('legalEntityId', :'le', 'customerId', :'cust', 'accountingBookId', :'book', 'accountingPeriodId', :'period',
    'paymentTermId', :'term', 'invoiceDate', current_date, 'dueDate', current_date, 'requestId', 'd0000000-0000-4000-8000-000000000003',
    'servicePeriodStart', '2026-10-01', 'servicePeriodEnd', '2026-10-31'),
  jsonb_build_array(jsonb_build_object('description', 'October work', 'quantity', 1, 'unitPrice', 1, 'projectId', :'proj', 'revenueAccountId', :'rev'))) as inv3 \gset
select pg_temp.chk('16 the service period is stored', (select service_period_start || '..' || service_period_end from mfin.ar_invoice where id = :'inv3'), '2026-10-01..2026-10-31');
select pg_temp.chk('17 it is not the invoice date or the accounting period',
  (select (service_period_start <> invoice_date)::text from mfin.ar_invoice where id = :'inv3'), 'true');
select pg_temp.chk('18 an invoice without one has NULLs', (select (service_period_start is null and service_period_end is null)::text from mfin.ar_invoice where id = :'inv1'), 'true');
select pg_temp.refused('19 a start without an end is refused',
  format($q$select mfin.fn_mfin_create_ar_invoice(jsonb_build_object('legalEntityId', %L, 'customerId', %L, 'accountingBookId', %L, 'accountingPeriodId', %L,
      'paymentTermId', %L, 'invoiceDate', current_date, 'dueDate', current_date, 'servicePeriodStart', '2026-10-01'),
      jsonb_build_array(jsonb_build_object('description', 'x', 'quantity', 1, 'unitPrice', 1, 'projectId', %L, 'revenueAccountId', %L)))$q$,
    :'le', :'cust', :'book', :'period', :'term', :'proj', :'rev'), '22023', 'both a start and an end');
select pg_temp.refused('20 an end before its start is refused',
  format($q$select mfin.fn_mfin_create_ar_invoice(jsonb_build_object('legalEntityId', %L, 'customerId', %L, 'accountingBookId', %L, 'accountingPeriodId', %L,
      'paymentTermId', %L, 'invoiceDate', current_date, 'dueDate', current_date, 'servicePeriodStart', '2026-10-31', 'servicePeriodEnd', '2026-10-01'),
      jsonb_build_array(jsonb_build_object('description', 'x', 'quantity', 1, 'unitPrice', 1, 'projectId', %L, 'revenueAccountId', %L)))$q$,
    :'le', :'cust', :'book', :'period', :'term', :'proj', :'rev'), '22023', 'ends before it starts');
select pg_temp.chk('21 a REPLAY with a different period changes nothing',
  (mfin.fn_mfin_create_ar_invoice(
    jsonb_build_object('legalEntityId', :'le', 'customerId', :'cust', 'accountingBookId', :'book', 'accountingPeriodId', :'period',
      'paymentTermId', :'term', 'invoiceDate', current_date, 'dueDate', current_date, 'requestId', 'd0000000-0000-4000-8000-000000000003',
      'servicePeriodStart', '2026-01-01', 'servicePeriodEnd', '2026-01-31'),
    jsonb_build_array(jsonb_build_object('description', 'x', 'quantity', 1, 'unitPrice', 1, 'projectId', :'proj', 'revenueAccountId', :'rev')))::text), :'inv3');
commit;
select pg_temp.chk('22 ... the stored period is still October', (select service_period_start::text from mfin.ar_invoice where id = :'inv3'), '2026-10-01');

-- ── STEP 3: row version ──────────────────────────────────────────────────────
select pg_temp.chk('23 a new invoice starts at row_version 1', (select row_version::text from mfin.ar_invoice where id = :'inv1'), '1');
:GA
select mfin.fn_mfin_update_ar_invoice(:'inv1', jsonb_build_object('dueDate', current_date + 5, 'expectedVersion', 1)) \g /dev/null
select pg_temp.chk('24 an update with the right expectedVersion succeeds and bumps the version', (select row_version::text from mfin.ar_invoice where id = :'inv1'), '2');
select pg_temp.refused('25 a stale expectedVersion is VERSION_CONFLICT and writes nothing',
  format($q$select mfin.fn_mfin_update_ar_invoice(%L, jsonb_build_object('dueDate', current_date + 9, 'expectedVersion', 1))$q$, :'inv1'), '40001', 'VERSION_CONFLICT');
select pg_temp.chk('25b ... and wrote nothing: the version is still 2', (select row_version::text from mfin.ar_invoice where id = :'inv1'), '2');
select mfin.fn_mfin_update_ar_invoice(:'inv1', jsonb_build_object('dueDate', current_date + 7)) \g /dev/null
commit;
select pg_temp.chk('26 an update WITHOUT expectedVersion still works (optional) and bumps the version', (select row_version::text from mfin.ar_invoice where id = :'inv1'), '3');
-- The refused update wrote nothing: the version is still 2 until the next successful update (26 then shows 3).
-- ⚠️ NOT "the due date is 7 days": trg_mfin_ar_invoice_header_guard (20260930239000) recalculates due_date = invoice date + the term's due days on every
--    update of due_date / payment_term_id, so a typed due date is never what is stored. The stored one is the server's: NET30 here, 30 days.
select pg_temp.chk('27 the due date is the server''s (invoice date + the term''s due days), not the date the update sent', (select (due_date - invoice_date)::text from mfin.ar_invoice where id = :'inv1'), :'termdays');
