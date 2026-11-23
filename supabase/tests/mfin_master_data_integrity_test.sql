\set ON_ERROR_STOP on
-- 20260930239000 behaviour: master-data uniqueness / canonical text / hierarchy,
-- service items, legal-entity currencies, document guards, server due dates,
-- idempotent creates, import exemptions.
select set_config('i.auth', 'cccccccc-0000-4000-8000-000000000003', false) \g /dev/null
insert into auth.users(id) values (current_setting('i.auth')::uuid);
insert into admin.app_user (email, display_name, status, auth_user_id, user_code, organization_id)
values ('integrity.admin@fixture.test', 'Integrity Admin', true, current_setting('i.auth')::uuid, 'INTG0001', null);
select set_config('i.auth2', 'cccccccc-0000-4000-8000-000000000004', false) \g /dev/null
insert into auth.users(id) values (current_setting('i.auth2')::uuid);
\set G 'begin; set local role authenticated; set local request.jwt.claim.sub = ''cccccccc-0000-4000-8000-000000000003'';'

create or replace function pg_temp.chk(p_label text, p_got text, p_want text) returns void language plpgsql as $$
begin
  if p_got is distinct from p_want then raise exception '% FAILED: got [%], want [%]', p_label, p_got, p_want; end if;
  raise notice 'INT % ok', p_label;
end $$;
create or replace function pg_temp.refused(p_label text, p_sql text, p_state text, p_msg text default null) returns void language plpgsql as $$
begin
  begin execute p_sql;
  exception when others then
    if sqlstate = p_state and (p_msg is null or sqlerrm ilike '%' || p_msg || '%') then raise notice 'INT % ok (refused: %)', p_label, sqlerrm; return; end if;
    raise exception '% FAILED: wrong error % %', p_label, sqlstate, sqlerrm;
  end;
  raise exception '% FAILED: was allowed', p_label;
end $$;
grant execute on function pg_temp.chk(text, text, text) to authenticated;
grant execute on function pg_temp.refused(text, text, text, text) to authenticated;

:G
select admin.fn_complete_organization_onboarding('INTG', 'Integrity Test Pvt Ltd', 'OPERATING_ENTITY', 1,
  (select state_id from admin.state where country_id = 1 limit 1), (select city_id from admin.city c join admin.state s using(state_id) where s.country_id = 1 limit 1),
  'Asia/Kolkata', 'INR', '₹', array[4]::bigint[]) \g /dev/null
commit;
select organization_id as org from admin.organization where organization_code = 'INTG' \gset
select set_config('i.org', :'org', false) \g /dev/null
select le.id le, ab.id book, ap.id period, c.id chart,
       (select id from mfin.payment_term where organization_id = :org and term_code = 'NET30') term,
       (select id from mfin.payment_term where organization_id = :org and term_code = 'NET15') term15,
       (select id from mfin.project where organization_id = :org and project_code = 'GENERAL') proj,
       (select a.id from mfin.account a where a.chart_of_accounts_id = c.id and a.account_code = '4010') rev,
       (select a.id from mfin.account a where a.chart_of_accounts_id = c.id and a.account_code = '5030') cost,
       (select a.id from mfin.account a where a.chart_of_accounts_id = c.id and a.account_code = '1010') bank,
       (select a.id from mfin.account a where a.chart_of_accounts_id = c.id and a.account_code = '1100') ar,
       (select a.id from mfin.account a where a.chart_of_accounts_id = c.id and a.account_code = '2000') ap
from mfin.legal_entity le join mfin.accounting_book ab on ab.legal_entity_id = le.id
join mfin.chart_of_accounts c on c.legal_entity_id = le.id
join mfin.fiscal_calendar fc on fc.legal_entity_id = le.id join mfin.fiscal_year fy on fy.fiscal_calendar_id = fc.id
join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and current_date between ap.start_date and ap.end_date
where le.organization_id = :org \gset
select pg_temp.chk('00 W9_STATUS provisioned for the new organization',
  (select count(*)::text from admin.code_value v join admin.code_list l on l.id = v.code_list_id where l.list_code = 'W9_STATUS' and v.organization_id = :org), '4');

-- ── customers / vendors: canonical text, required names, unique codes ─────────
:G
insert into mfin.customer (organization_id, legal_entity_id, customer_code, customer_name, legal_name, default_currency_code,
                           payment_term_id, receivable_account_id, created_by, updated_by)
values (:org, :'le', '  C-100 ', '  Acme    Consulting   Ltd ', ' Acme  Consulting  Private   Limited', 'INR', :'term', :'ar', auth.uid(), auth.uid());
select pg_temp.chk('01 name trimmed and collapsed', (select customer_name || '|' || legal_name || '|' || customer_code from mfin.customer where organization_id = :org),
  'Acme Consulting Ltd|Acme Consulting Private Limited|C-100');
select pg_temp.refused('02 duplicate code, other case and spaces',
  format($q$insert into mfin.customer (organization_id, legal_entity_id, customer_code, customer_name, default_currency_code, payment_term_id, receivable_account_id, created_by, updated_by)
         values (%s, %L, ' c-100', 'Other', 'INR', %L, %L, auth.uid(), auth.uid())$q$, :org, :'le', :'term', :'ar'), '23505');
select pg_temp.refused('03 whitespace-only name',
  format($q$insert into mfin.customer (organization_id, legal_entity_id, customer_code, customer_name, default_currency_code, payment_term_id, receivable_account_id, created_by, updated_by)
         values (%s, %L, 'C-101', '    ', 'INR', %L, %L, auth.uid(), auth.uid())$q$, :org, :'le', :'term', :'ar'), '23514', 'name is required');
insert into mfin.vendor (organization_id, legal_entity_id, vendor_code, vendor_name, default_currency_code, payment_term_id, payable_account_id,
                         w9_status, created_by, updated_by)
values (:org, :'le', 'V-100', ' Cloud   Co ', 'INR', :'term', :'ap', ' received ', auth.uid(), auth.uid());
select pg_temp.chk('04 vendor name + W-9 normalized', (select vendor_name || '|' || w9_status from mfin.vendor where organization_id = :org), 'Cloud Co|RECEIVED');
commit;

-- ── accounts: hierarchy ──────────────────────────────────────────────────────
:G
insert into mfin.account (chart_of_accounts_id, account_code, account_name, account_type_code, normal_balance_code, allow_posting, allow_manual_posting, status, created_by, updated_by)
values (:'chart', 'X1', ' Parent   group ', 'EXPENSE_GROUP', 'DEBIT', false, false, 'ACTIVE', auth.uid(), auth.uid()),
       (:'chart', 'X2', 'Child', 'EXPENSE', 'DEBIT', true, true, 'ACTIVE', auth.uid(), auth.uid());
update mfin.account set parent_account_id = (select id from mfin.account where chart_of_accounts_id = :'chart' and account_code = 'X1')
where chart_of_accounts_id = :'chart' and account_code = 'X2';
select pg_temp.chk('05 account name collapsed', (select account_name from mfin.account where chart_of_accounts_id = :'chart' and account_code = 'X1'), 'Parent group');
select pg_temp.refused('06 cycle X1 -> X2 -> X1',
  format($q$update mfin.account set parent_account_id = (select id from mfin.account where chart_of_accounts_id = %L and account_code = 'X2')
         where chart_of_accounts_id = %L and account_code = 'X1'$q$, :'chart', :'chart'), '23514', 'loop');
select pg_temp.refused('07 self parent',
  format($q$update mfin.account set parent_account_id = id where chart_of_accounts_id = %L and account_code = 'X1'$q$, :'chart'), '23514', 'own parent');
select pg_temp.refused('08 duplicate account code in the chart',
  format($q$insert into mfin.account (chart_of_accounts_id, account_code, account_name, account_type_code, normal_balance_code, allow_posting, allow_manual_posting, status, created_by, updated_by)
         values (%L, 'x2 ', 'Dup', 'EXPENSE', 'DEBIT', true, true, 'ACTIVE', auth.uid(), auth.uid())$q$, :'chart'), '23505');
commit;

-- ── projects ─────────────────────────────────────────────────────────────────
:G
select pg_temp.refused('09 project ends before it starts',
  format($q$insert into mfin.project (organization_id, legal_entity_id, project_code, project_name, payment_term_id, billing_currency_code, start_date, end_date, created_by, updated_by)
         values (%s, %L, 'P-1', 'P', %L, 'INR', '2026-10-01', '2026-09-01', auth.uid(), auth.uid())$q$, :org, :'le', :'term'), '23514');
select pg_temp.refused('10 negative budget',
  format($q$insert into mfin.project (organization_id, legal_entity_id, project_code, project_name, payment_term_id, billing_currency_code, budget_amount, created_by, updated_by)
         values (%s, %L, 'P-2', 'P', %L, 'INR', -5, auth.uid(), auth.uid())$q$, :org, :'le', :'term'), '23514');
select pg_temp.refused('11 duplicate project code (GENERAL)',
  format($q$insert into mfin.project (organization_id, legal_entity_id, project_code, project_name, payment_term_id, billing_currency_code, created_by, updated_by)
         values (%s, %L, 'general', 'Again', %L, 'INR', auth.uid(), auth.uid())$q$, :org, :'le', :'term'), '23505');
commit;

-- ── service items (policies now allow the chart's administrators) ────────────
:G
select pg_temp.chk('12 provisioned items are readable', (select (count(*) > 0)::text from mfin.service_item where chart_of_accounts_id = :'chart'), 'true');
insert into mfin.service_item (chart_of_accounts_id, item_code, item_name, unit_code, billing_model_code, default_revenue_account_id, project_required, status, created_by, updated_by)
values (:'chart', 'SVC-9', '  Cloud   migration ', 'hour', 'tm', :'rev', false, 'ACTIVE', auth.uid(), auth.uid());
select pg_temp.chk('13 item normalized', (select item_name || '|' || unit_code || '|' || billing_model_code from mfin.service_item where chart_of_accounts_id = :'chart' and item_code = 'SVC-9'),
  'Cloud migration|HOUR|TM');
select pg_temp.refused('14 control account as item default',
  format($q$insert into mfin.service_item (chart_of_accounts_id, item_code, item_name, unit_code, billing_model_code, default_revenue_account_id, project_required, status, created_by, updated_by)
         values (%L, 'SVC-10', 'Bad', 'HOUR', 'TM', %L, false, 'ACTIVE', auth.uid(), auth.uid())$q$, :'chart', :'ar'), '23514', 'control');
select pg_temp.refused('15 duplicate item code',
  format($q$insert into mfin.service_item (chart_of_accounts_id, item_code, item_name, unit_code, billing_model_code, project_required, status, created_by, updated_by)
         values (%L, 'svc-9', 'Dup', 'HOUR', 'TM', false, 'ACTIVE', auth.uid(), auth.uid())$q$, :'chart'), '23505');
update mfin.service_item set status = 'INACTIVE' where chart_of_accounts_id = :'chart' and item_code = 'SVC-9';
select pg_temp.chk('16 deactivate item', (select status from mfin.service_item where chart_of_accounts_id = :'chart' and item_code = 'SVC-9'), 'INACTIVE');
commit;

-- ── legal-entity currencies ──────────────────────────────────────────────────
:G
select pg_temp.chk('17 functional currency row readable', (select string_agg(currency_code || ':' || is_functional, ',') from mfin.legal_entity_currency where legal_entity_id = :'le'), 'INR:true');
insert into mfin.legal_entity_currency (legal_entity_id, currency_code, is_functional, status, created_by, updated_by)
values (:'le', 'USD', true, 'ACTIVE', auth.uid(), auth.uid());
select pg_temp.chk('18 activate USD (is_functional forced false)', (select is_functional::text from mfin.legal_entity_currency where legal_entity_id = :'le' and currency_code = 'USD'), 'false');
select pg_temp.refused('19 duplicate activation',
  format($q$insert into mfin.legal_entity_currency (legal_entity_id, currency_code, is_functional, status, created_by, updated_by) values (%L, 'USD', false, 'ACTIVE', auth.uid(), auth.uid())$q$, :'le'), '23505');
select pg_temp.refused('20 deactivate the functional currency',
  format($q$update mfin.legal_entity_currency set status = 'INACTIVE' where legal_entity_id = %L and currency_code = 'INR'$q$, :'le'), '23514', 'functional');
update mfin.customer set default_currency_code = 'USD' where organization_id = :org;
select pg_temp.refused('21 deactivate a currency an active customer uses',
  format($q$update mfin.legal_entity_currency set status = 'INACTIVE' where legal_entity_id = %L and currency_code = 'USD'$q$, :'le'), '23514', 'still the default');
update mfin.customer set default_currency_code = 'INR' where organization_id = :org;
update mfin.legal_entity_currency set status = 'INACTIVE' where legal_entity_id = :'le' and currency_code = 'USD';
select pg_temp.chk('22 deactivate an unused currency', (select status from mfin.legal_entity_currency where legal_entity_id = :'le' and currency_code = 'USD'), 'INACTIVE');
commit;

-- ── invoices: server due date, guards, idempotency ───────────────────────────
select (select id from mfin.customer where organization_id = :org) cust, (select id from mfin.vendor where organization_id = :org) vend \gset
:G
select mfin.fn_mfin_create_ar_invoice(
  jsonb_build_object('legalEntityId', :'le', 'customerId', :'cust', 'accountingBookId', :'book', 'accountingPeriodId', :'period',
    'paymentTermId', :'term15', 'invoiceDate', current_date, 'dueDate', current_date + 99, 'requestId', 'a0000000-0000-4000-8000-000000000001'),
  jsonb_build_array(jsonb_build_object('description', '  Consulting    hours ', 'quantity', 2, 'unitPrice', 100, 'projectId', :'proj', 'revenueAccountId', :'rev'))) as inv1 \gset
select pg_temp.chk('23 due date = invoice date + term days (client value ignored)', (select (due_date - invoice_date)::text from mfin.ar_invoice where id = :'inv1'), '15');
select pg_temp.chk('24 line description collapsed', (select description from mfin.ar_invoice_line where ar_invoice_id = :'inv1'), 'Consulting hours');
select pg_temp.chk('25 same requestId returns the same invoice',
  mfin.fn_mfin_create_ar_invoice(
    jsonb_build_object('legalEntityId', :'le', 'customerId', :'cust', 'accountingBookId', :'book', 'accountingPeriodId', :'period',
      'paymentTermId', :'term15', 'invoiceDate', current_date, 'dueDate', current_date, 'requestId', 'a0000000-0000-4000-8000-000000000001'),
    jsonb_build_array(jsonb_build_object('description', 'x', 'quantity', 1, 'unitPrice', 1, 'projectId', :'proj', 'revenueAccountId', :'rev')))::text, :'inv1');
select pg_temp.chk('26 ... and books it once', (select count(*)::text from mfin.ar_invoice where organization_id = :org), '1');
select pg_temp.refused('27 malformed requestId',
  format($q$select mfin.fn_mfin_create_ar_invoice(jsonb_build_object('legalEntityId', %L, 'customerId', %L, 'accountingBookId', %L, 'accountingPeriodId', %L,
      'paymentTermId', %L, 'invoiceDate', current_date, 'dueDate', current_date, 'requestId', 'nope'),
      jsonb_build_array(jsonb_build_object('description', 'x', 'quantity', 1, 'unitPrice', 1, 'projectId', %L, 'revenueAccountId', %L)))$q$,
    :'le', :'cust', :'book', :'period', :'term', :'proj', :'rev'), '22023', 'requestId');
select pg_temp.refused('28 control account on a line',
  format($q$select mfin.fn_mfin_create_ar_invoice(jsonb_build_object('legalEntityId', %L, 'customerId', %L, 'accountingBookId', %L, 'accountingPeriodId', %L,
      'paymentTermId', %L, 'invoiceDate', current_date, 'dueDate', current_date),
      jsonb_build_array(jsonb_build_object('description', 'x', 'quantity', 1, 'unitPrice', 1, 'projectId', %L, 'revenueAccountId', %L)))$q$,
    :'le', :'cust', :'book', :'period', :'term', :'proj', :'ar'), '23514', 'control account');
select pg_temp.refused('29 expense account on a customer invoice',
  format($q$select mfin.fn_mfin_create_ar_invoice(jsonb_build_object('legalEntityId', %L, 'customerId', %L, 'accountingBookId', %L, 'accountingPeriodId', %L,
      'paymentTermId', %L, 'invoiceDate', current_date, 'dueDate', current_date),
      jsonb_build_array(jsonb_build_object('description', 'x', 'quantity', 1, 'unitPrice', 1, 'projectId', %L, 'revenueAccountId', %L)))$q$,
    :'le', :'cust', :'book', :'period', :'term', :'proj', :'cost'), '23514', 'not a revenue');
select pg_temp.refused('30 negative quantity',
  format($q$select mfin.fn_mfin_create_ar_invoice(jsonb_build_object('legalEntityId', %L, 'customerId', %L, 'accountingBookId', %L, 'accountingPeriodId', %L,
      'paymentTermId', %L, 'invoiceDate', current_date, 'dueDate', current_date),
      jsonb_build_array(jsonb_build_object('description', 'x', 'quantity', -1, 'unitPrice', 1, 'projectId', %L, 'revenueAccountId', %L)))$q$,
    :'le', :'cust', :'book', :'period', :'term', :'proj', :'rev'), '23514', 'quantity');
commit;
:G
update mfin.customer set status = 'INACTIVE' where organization_id = :org;
select pg_temp.refused('31 inactive customer',
  format($q$select mfin.fn_mfin_create_ar_invoice(jsonb_build_object('legalEntityId', %L, 'customerId', %L, 'accountingBookId', %L, 'accountingPeriodId', %L,
      'paymentTermId', %L, 'invoiceDate', current_date, 'dueDate', current_date),
      jsonb_build_array(jsonb_build_object('description', 'x', 'quantity', 1, 'unitPrice', 1, 'projectId', %L, 'revenueAccountId', %L)))$q$,
    :'le', :'cust', :'book', :'period', :'term', :'proj', :'rev'), '23514', 'inactive');
update mfin.customer set status = 'ACTIVE' where organization_id = :org;
commit;
:G
update mfin.payment_term set status = 'INACTIVE' where id = :'term15';
select pg_temp.refused('32 inactive payment term',
  format($q$select mfin.fn_mfin_create_ar_invoice(jsonb_build_object('legalEntityId', %L, 'customerId', %L, 'accountingBookId', %L, 'accountingPeriodId', %L,
      'paymentTermId', %L, 'invoiceDate', current_date, 'dueDate', current_date),
      jsonb_build_array(jsonb_build_object('description', 'x', 'quantity', 1, 'unitPrice', 1, 'projectId', %L, 'revenueAccountId', %L)))$q$,
    :'le', :'cust', :'book', :'period', :'term15', :'proj', :'rev'), '23514', 'inactive');
update mfin.payment_term set status = 'ACTIVE' where id = :'term15';
commit;

-- ── bills ────────────────────────────────────────────────────────────────────
:G
select mfin.fn_mfin_create_ap_invoice(
  jsonb_build_object('legalEntityId', :'le', 'vendorId', :'vend', 'accountingBookId', :'book', 'accountingPeriodId', :'period',
    'paymentTermId', :'term', 'vendorInvoiceNumber', ' INV-77 ', 'invoiceDate', current_date, 'dueDate', current_date),
  jsonb_build_array(jsonb_build_object('description', 'Hours', 'quantity', 1, 'unitPrice', 50, 'projectId', :'proj', 'expenseOrAssetAccountId', :'cost'))) as bill1 \gset
select pg_temp.chk('33 bill due date from term, reference trimmed', (select (due_date - invoice_date) || '|' || vendor_invoice_number from mfin.ap_invoice where id = :'bill1'), '30|INV-77');
commit;
:G
select pg_temp.refused('34 same vendor reference, other case',
  format($q$select mfin.fn_mfin_create_ap_invoice(jsonb_build_object('legalEntityId', %L, 'vendorId', %L, 'accountingBookId', %L, 'accountingPeriodId', %L,
      'paymentTermId', %L, 'vendorInvoiceNumber', 'inv-77', 'invoiceDate', current_date, 'dueDate', current_date),
      jsonb_build_array(jsonb_build_object('description', 'x', 'quantity', 1, 'unitPrice', 1, 'projectId', %L, 'expenseOrAssetAccountId', %L)))$q$,
    :'le', :'vend', :'book', :'period', :'term', :'proj', :'cost'), '23505');
select pg_temp.refused('35 AP control account on a bill line',
  format($q$select mfin.fn_mfin_create_ap_invoice(jsonb_build_object('legalEntityId', %L, 'vendorId', %L, 'accountingBookId', %L, 'accountingPeriodId', %L,
      'paymentTermId', %L, 'vendorInvoiceNumber', 'INV-78', 'invoiceDate', current_date, 'dueDate', current_date),
      jsonb_build_array(jsonb_build_object('description', 'x', 'quantity', 1, 'unitPrice', 1, 'projectId', %L, 'expenseOrAssetAccountId', %L)))$q$,
    :'le', :'vend', :'book', :'period', :'term', :'proj', :'ar'), '23514', 'control account');
commit;

-- ── receipts / payments ──────────────────────────────────────────────────────
:G
select pg_temp.refused('36 unknown payment method',
  format($q$select mfin.fn_mfin_create_receipt(jsonb_build_object('legalEntityId', %L, 'customerId', %L, 'accountingBookId', %L,
    'accountingPeriodId', %L, 'receiptDate', current_date, 'transactionAmount', '10', 'paymentMethodCode', 'BITCOIN', 'bankOrCashAccountId', %L))$q$,
    :'le', :'cust', :'book', :'period', :'bank'), '23514', 'payment method');
select pg_temp.refused('37 revenue account as the bank',
  format($q$select mfin.fn_mfin_create_receipt(jsonb_build_object('legalEntityId', %L, 'customerId', %L, 'accountingBookId', %L,
    'accountingPeriodId', %L, 'receiptDate', current_date, 'transactionAmount', '10', 'paymentMethodCode', 'NEFT', 'bankOrCashAccountId', %L))$q$,
    :'le', :'cust', :'book', :'period', :'rev'), '23514', 'bank or cash');
select mfin.fn_mfin_create_receipt(jsonb_build_object('legalEntityId', :'le', 'customerId', :'cust', 'accountingBookId', :'book',
  'accountingPeriodId', :'period', 'receiptDate', current_date, 'transactionAmount', '150', 'paymentMethodCode', 'neft',
  'bankOrCashAccountId', :'bank', 'referenceNumber', '  UTR   9 ', 'requestId', 'a0000000-0000-4000-8000-000000000002')) as rcpt \gset
select pg_temp.chk('38 receipt method + reference normalized', (select payment_method_code || '|' || reference_number from mfin.receipt where id = :'rcpt'), 'NEFT|UTR 9');
select pg_temp.chk('39 receipt retried with the same key',
  mfin.fn_mfin_create_receipt(jsonb_build_object('legalEntityId', :'le', 'customerId', :'cust', 'accountingBookId', :'book',
    'accountingPeriodId', :'period', 'receiptDate', current_date, 'transactionAmount', '150', 'paymentMethodCode', 'NEFT',
    'bankOrCashAccountId', :'bank', 'requestId', 'a0000000-0000-4000-8000-000000000002'))::text, :'rcpt');
select pg_temp.chk('40 batch allocation goes through', jsonb_array_length(mfin.fn_mfin_allocate_receipt_many(jsonb_build_object('receiptId', :'rcpt',
  'allocationDate', current_date, 'allocations', jsonb_build_array(jsonb_build_object('arInvoiceId', :'inv1', 'allocationAmount', '150'))))->'allocations')::text, '1');
commit;

-- ── manual journal idempotency ───────────────────────────────────────────────
:G
select mfin.fn_mfin_create_manual_journal('{"description":"Accrual","requestId":"a0000000-0000-4000-8000-000000000003"}',
  '[{"accountCode":"6000","debit":"25"},{"accountCode":"2200","credit":"25"}]')->>'journalNumber' as mj \gset
select pg_temp.chk('41 manual journal retried with the same key',
  mfin.fn_mfin_create_manual_journal('{"description":"Accrual","requestId":"a0000000-0000-4000-8000-000000000003"}',
    '[{"accountCode":"6000","debit":"25"},{"accountCode":"2200","credit":"25"}]')->>'journalNumber', :'mj');
commit;
select pg_temp.chk('42 ... one manual journal', (select count(*)::text from mfin.journal_entry where organization_id = :org and source_document_type = 'MANUAL_JOURNAL'), '1');

-- another user cannot replay someone else's key (same org)
insert into admin.app_user (email, display_name, status, auth_user_id, user_code, organization_id)
values ('integrity.clerk@fixture.test', 'Integrity Clerk', true, current_setting('i.auth2')::uuid, 'INTG0002', null);
insert into admin.user_organization (user_id, organization_id, status, is_primary)
select user_id, :org, true, false from admin.app_user where auth_user_id = current_setting('i.auth2')::uuid;
insert into admin.user_context (user_id, active_organization_id)
select user_id, :org from admin.app_user where auth_user_id = current_setting('i.auth2')::uuid;
insert into admin.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
select (select user_id from admin.app_user where auth_user_id = current_setting('i.auth2')::uuid), ur.role_id, ur.organization_id, ur.application_id, ur.module_id, ur.interface_id, true
from admin.user_role ur join admin.app_user au on au.user_id = ur.user_id
where au.auth_user_id = current_setting('i.auth')::uuid and ur.organization_id = :org and ur.status;
begin; set local role authenticated; set local request.jwt.claim.sub = 'cccccccc-0000-4000-8000-000000000004';
select pg_temp.refused('43 another user''s request id',
  format($q$select mfin.fn_mfin_create_ar_invoice(jsonb_build_object('legalEntityId', %L, 'customerId', %L, 'accountingBookId', %L, 'accountingPeriodId', %L,
      'paymentTermId', %L, 'invoiceDate', current_date, 'dueDate', current_date, 'requestId', 'a0000000-0000-4000-8000-000000000001'),
      jsonb_build_array(jsonb_build_object('description', 'x', 'quantity', 1, 'unitPrice', 1, 'projectId', %L, 'revenueAccountId', %L)))$q$,
    :'le', :'cust', :'book', :'period', :'term', :'proj', :'rev'), '42501', 'another user');
commit;

-- ── clients still cannot see the claims ──────────────────────────────────────
:G
select pg_temp.refused('44 document_request is not client-readable', 'select count(*) from mfin.document_request', '42501');
select pg_temp.refused('45 the core RPC is not client-callable',
  $q$select mfin.fn_mfin_create_receipt_core('{}')$q$, '42501');
commit;
