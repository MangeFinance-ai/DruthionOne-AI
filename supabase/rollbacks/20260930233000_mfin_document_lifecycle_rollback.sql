-- ═══════════════════════════════════════════════════════════════════════════════
-- ROLLBACK of 20260930233000_mfin_document_lifecycle
-- ═══════════════════════════════════════════════════════════════════════════════
-- Restores the settlement functions, document type spec, expenses list and
-- dashboard exactly as they were, drops the lifecycle RPCs, guards, credit note
-- tables, the unused CN/VCN number series and the added columns.
--
-- REFUSES (changes nothing) when the lifecycle has been USED: any credit note,
-- any voided document, or any released allocation. Those corrections are in the
-- ledger; rolling back the code would leave invoice balances that the old
-- settlement rule cannot explain. Journals are never deleted.
-- ═══════════════════════════════════════════════════════════════════════════════
begin;
do $r239$ begin
  -- 20260930239000 renames the create RPCs and wraps them; undo it first.
  if to_regprocedure('mfin.fn_mfin_create_ar_invoice_core(jsonb,jsonb)') is not null then
    raise exception 'ROLLBACK REFUSED: roll back 20260930239000 first.';
  end if;
end $r239$;

do $pre$
declare v_cn bigint; v_void bigint; v_rel bigint; v_seq bigint;
begin
  if current_user <> 'postgres' then raise exception 'ROLLBACK R0 REFUSED: run as postgres, not %.', current_user; end if;
  if to_regclass('mfin.ar_credit_note') is null then
    raise notice 'ROLLBACK NOTE: 20260930233000 does not look applied (no credit note table); restoring functions only.';
    return;
  end if;
  select (select count(*) from mfin.ar_credit_note) + (select count(*) from mfin.ap_credit_note) into v_cn;
  select (select count(*) from mfin.ar_invoice where status_code = 'VOID' or voided_at is not null)
       + (select count(*) from mfin.ap_invoice where status_code = 'VOID' or voided_at is not null)
       + (select count(*) from mfin.receipt where status_code = 'VOID' or voided_at is not null)
       + (select count(*) from mfin.payment where status_code = 'VOID' or voided_at is not null) into v_void;
  select (select count(*) from mfin.receipt_allocation where status <> 'ACTIVE')
       + (select count(*) from mfin.payment_allocation where status <> 'ACTIVE') into v_rel;
  select count(*) into v_seq from mfin.document_sequence
  where document_type_code in ('AR_CREDIT_NOTE','AP_CREDIT_NOTE') and next_number > 1;
  if v_cn + v_void + v_rel + v_seq > 0 then
    raise exception 'ROLLBACK R1 REFUSED: the lifecycle is in use — % credit note(s), % voided document(s), % released allocation(s), % used CN/VCN series. Nothing was changed.',
      v_cn, v_void, v_rel, v_seq;
  end if;
  raise notice 'ROLLBACK PREFLIGHT PASSED.';
end $pre$;

-- guards and posting triggers
drop trigger if exists trg_mfin_guard_receipt_allocation on mfin.receipt_allocation;
drop trigger if exists trg_mfin_guard_payment_allocation on mfin.payment_allocation;
do $t$ begin
  if to_regclass('mfin.ar_credit_note') is not null then execute 'drop trigger if exists trg_mfin_post_ar_credit_note on mfin.ar_credit_note'; end if;
  if to_regclass('mfin.ap_credit_note') is not null then execute 'drop trigger if exists trg_mfin_post_ap_credit_note on mfin.ap_credit_note'; end if;
end $t$;

-- lifecycle routines
drop function if exists mfin.fn_mfin_void_ar_invoice(jsonb);
drop function if exists mfin.fn_mfin_void_ap_invoice(jsonb);
drop function if exists mfin.fn_mfin_void_receipt(jsonb);
drop function if exists mfin.fn_mfin_void_payment(jsonb);
drop function if exists mfin.fn_mfin_unallocate_receipt(jsonb);
drop function if exists mfin.fn_mfin_unallocate_payment(jsonb);
drop function if exists mfin.fn_mfin_allocate_receipt_many(jsonb);
drop function if exists mfin.fn_mfin_allocate_payment_many(jsonb);
drop function if exists mfin.fn_mfin_create_ar_credit_note(jsonb, jsonb);
drop function if exists mfin.fn_mfin_create_ap_credit_note(jsonb, jsonb);
drop function if exists mfin.fn_mfin_void_credit_note(jsonb);
drop function if exists mfin.fn_mfin_post_credit_note_on_commit();
drop function if exists mfin.fn_mfin_post_credit_note(text, uuid);
drop function if exists mfin.fn_mfin_guard_allocation();
drop function if exists mfin.fn_mfin_reverse_journal(uuid, date, uuid, text);
drop function if exists mfin.fn_mfin_batch_for(bigint, uuid, date, text, uuid);
drop function if exists mfin.fn_mfin_period_for_date(uuid, date);
drop function if exists mfin.fn_mfin_write_org(text, text);

-- settlement functions as captured live before this change
CREATE OR REPLACE FUNCTION mfin.fn_mfin_recompute_ap_invoice_settlement(p_ap_invoice_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
declare v_paid numeric; v_total numeric;
begin
  select coalesce(sum(pa.allocated_txn_amount), 0) into v_paid
  from mfin.payment_allocation pa
  where pa.ap_invoice_id = p_ap_invoice_id and pa.status = 'ACTIVE';

  select i.total_txn_amount into v_total
  from mfin.ap_invoice i where i.id = p_ap_invoice_id;
  if v_total is null then
    raise exception 'Internal: AP invoice % vanished during recompute.', p_ap_invoice_id;
  end if;
  if v_paid > v_total then
    raise exception 'Internal: AP invoice % is over-allocated (% > %).', p_ap_invoice_id, v_paid, v_total;
  end if;

  update mfin.ap_invoice
     set paid_txn_amount        = v_paid,
         outstanding_txn_amount = v_total - v_paid,
         updated_at             = now(),
         updated_by             = auth.uid()
   where id = p_ap_invoice_id;
end $function$
;

CREATE OR REPLACE FUNCTION mfin.fn_mfin_recompute_ar_invoice_settlement(p_ar_invoice_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
declare v_paid numeric; v_total numeric;
begin
  select coalesce(sum(ra.allocated_txn_amount), 0) into v_paid
  from mfin.receipt_allocation ra
  where ra.ar_invoice_id = p_ar_invoice_id and ra.status = 'ACTIVE';

  select i.total_txn_amount into v_total
  from mfin.ar_invoice i where i.id = p_ar_invoice_id;
  if v_total is null then
    raise exception 'Internal: AR invoice % vanished during recompute.', p_ar_invoice_id;
  end if;

  -- The invariant this function is responsible for. If it ever fails, an
  -- allocation was written by something that did not validate first.
  if v_paid > v_total then
    raise exception 'Internal: AR invoice % is over-allocated (% > %).', p_ar_invoice_id, v_paid, v_total;
  end if;

  update mfin.ar_invoice
     set paid_txn_amount        = v_paid,
         outstanding_txn_amount = v_total - v_paid,
         updated_at             = now(),
         updated_by             = auth.uid()
   where id = p_ar_invoice_id;
end $function$
;

revoke all on function mfin.fn_mfin_recompute_ap_invoice_settlement(uuid) from public;
revoke all on function mfin.fn_mfin_recompute_ar_invoice_settlement(uuid) from public;
do $acl$ declare r text; begin
  foreach r in array array['anon','authenticated'] loop
    if exists (select 1 from pg_roles where rolname = r) then
      execute format('revoke all on function mfin.fn_mfin_recompute_ap_invoice_settlement(uuid) from %I', r);
      execute format('revoke all on function mfin.fn_mfin_recompute_ar_invoice_settlement(uuid) from %I', r);
    end if;
  end loop;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function mfin.fn_mfin_recompute_ap_invoice_settlement(uuid) to service_role';
    execute 'grant execute on function mfin.fn_mfin_recompute_ar_invoice_settlement(uuid) to service_role';
  end if;
end $acl$;

-- document types (4) as in 20260930230000; unused CN/VCN series removed
create or replace function mfin.fn_mfin_oob_document_type_spec()
returns table (document_type_code text, prefix text)
language sql
immutable
as $$
  select * from (values
    ('AR_INVOICE','INV-'), ('AP_INVOICE','BILL-'),
    ('AR_RECEIPT','RCPT-'), ('AP_PAYMENT','PMT-')
  ) as t(document_type_code, prefix)
$$;
delete from mfin.document_sequence where document_type_code in ('AR_CREDIT_NOTE','AP_CREDIT_NOTE') and next_number = 1;

-- expenses list and dashboard as in 20260930232000 (ACLs are kept by CREATE OR REPLACE)
create or replace function mfin.fn_mfin_list_expenses(p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_q jsonb := coalesce(p_query, '{}'::jsonb); v_ccy text;
  v_page int := greatest(1, coalesce(nullif(v_q->>'page', '')::int, 1));
  v_size int := least(200, greatest(1, coalesce(nullif(v_q->>'pageSize', '')::int, 20)));
  v_search text := nullif(btrim(coalesce(v_q->>'search', '')), '');
  v_party text := nullif(btrim(coalesce(v_q->>'partyId', '')), '');
  v_from date := mfin.fn_mfin_query_date(v_q, 'dateFrom'); v_to date := mfin.fn_mfin_query_date(v_q, 'dateTo');
  v_total int; v_rows jsonb;
begin
  v_org := mfin.fn_mfin_read_org('MFIN_MO_EXPENSE');
  select ab.functional_currency_code into v_ccy from mfin.accounting_book ab where ab.id = mfin.fn_mfin_resolve_book(v_org, null);
  v_party := case when v_party ~* '^[a-z]+:' then regexp_replace(v_party, '^[a-z]+:', '', 'i') else v_party end;

  with e as (
    select l.id, i.internal_document_number, i.vendor_invoice_number, i.invoice_date, a.account_type_code,
           l.description, l.line_amount + l.tax_amount amount, a.account_code, a.account_name,
           i.vendor_id, v.vendor_name, i.outstanding_txn_amount, i.total_txn_amount, i.status_code, l.line_number
    from mfin.ap_invoice i
    join mfin.ap_invoice_line l on l.ap_invoice_id = i.id and l.status = 'ACTIVE'
    join mfin.account a on a.id = l.expense_or_asset_account_id
    join mfin.vendor v on v.id = i.vendor_id
    where i.organization_id = v_org and i.status = 'ACTIVE'
      and (v_party is null or i.vendor_id::text = v_party)
      and (v_from is null or i.invoice_date >= v_from) and (v_to is null or i.invoice_date <= v_to)
      and (v_search is null or l.description ilike '%' || v_search || '%' or v.vendor_name ilike '%' || v_search || '%'
           or i.internal_document_number ilike '%' || v_search || '%' or a.account_name ilike '%' || v_search || '%'))
  select (select count(*) from e),
         coalesce((select jsonb_agg(jsonb_build_object('id', x.id,
                     'reference', x.internal_document_number || coalesce(' / ' || x.vendor_invoice_number, ''),
                     'expenseDate', x.invoice_date, 'category', initcap(replace(lower(coalesce(x.account_type_code, '')), '_', ' ')),
                     'description', x.description, 'amount', x.amount, 'accountCode', x.account_code, 'accountName', x.account_name,
                     'vendorKey', x.vendor_id, 'vendorName', x.vendor_name,
                     'status', case when x.outstanding_txn_amount <= 0 then 'paid'
                                    when x.outstanding_txn_amount < x.total_txn_amount then 'partially_paid'
                                    else lower(x.status_code) end)
                     order by x.invoice_date desc, x.internal_document_number desc, x.line_number)
                   from (select * from e order by invoice_date desc, internal_document_number desc, line_number
                         offset (v_page - 1) * v_size limit v_size) x), '[]'::jsonb)
    into v_total, v_rows;
  return jsonb_build_object('rows', v_rows, 'total', v_total, 'page', v_page, 'pageSize', v_size, 'currency', v_ccy);
end $$;

create or replace function mfin.fn_mfin_dashboard_summary(p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_book uuid; v_ccy text; v_le uuid; v_as_of date;
  v_ar numeric; v_ar_over numeric; v_ap numeric; v_ap_over numeric; v_cash numeric;
  v_rev numeric; v_exp numeric; v_flow jsonb; v_age jsonb; v_counts jsonb; v_ar_n int; v_ap_n int;
begin
  v_org := mfin.fn_mfin_read_org('MFIN_DASHBOARD');
  v_as_of := coalesce(mfin.fn_mfin_query_date(p_query, 'asOf'), current_date);
  v_book := mfin.fn_mfin_resolve_book(v_org, p_query->>'bookCode');
  if v_book is null then
    return jsonb_build_object('connected', true, 'setUp', false, 'currency', null, 'asOf', v_as_of);
  end if;
  select ab.functional_currency_code, ab.legal_entity_id into v_ccy, v_le from mfin.accounting_book ab where ab.id = v_book;

  select coalesce(sum(i.outstanding_txn_amount * coalesce(i.exchange_rate, 1)), 0),
         coalesce(sum(case when i.due_date < v_as_of then i.outstanding_txn_amount * coalesce(i.exchange_rate, 1) else 0 end), 0),
         count(*) filter (where i.outstanding_txn_amount > 0)
    into v_ar, v_ar_over, v_ar_n
  from mfin.ar_invoice i where i.organization_id = v_org and i.accounting_book_id = v_book and i.status = 'ACTIVE';

  select coalesce(sum(i.outstanding_txn_amount * coalesce(i.exchange_rate, 1)), 0),
         coalesce(sum(case when i.due_date < v_as_of then i.outstanding_txn_amount * coalesce(i.exchange_rate, 1) else 0 end), 0),
         count(*) filter (where i.outstanding_txn_amount > 0)
    into v_ap, v_ap_over, v_ap_n
  from mfin.ap_invoice i where i.organization_id = v_org and i.accounting_book_id = v_book and i.status = 'ACTIVE';

  -- Cash position: GL balance of the bank and cash accounts — the subtree under
  -- account 1000 plus any account a receipt or payment has used as bank/cash.
  with recursive cash(id) as (
    select a.id from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id
    where c.legal_entity_id = v_le and a.account_code = '1000'
    union
    select a.id from mfin.account a join cash on a.parent_account_id = cash.id),
  used as (
    select bank_or_cash_account_id id from mfin.receipt where organization_id = v_org and accounting_book_id = v_book
    union select bank_or_cash_account_id from mfin.payment where organization_id = v_org and accounting_book_id = v_book)
  select coalesce(sum(g.debit - g.credit), 0) into v_cash
  from mfin.fn_mfin_gl_lines(v_book, null, v_as_of) g
  where g.account_id in (select id from cash union select id from used);

  select coalesce(sum(case when g.account_class = 'REVENUE' then g.credit - g.debit else 0 end), 0),
         coalesce(sum(case when g.account_class in ('COST','EXPENSE') then g.debit - g.credit else 0 end), 0)
    into v_rev, v_exp
  from mfin.fn_mfin_gl_lines(v_book, date_trunc('month', v_as_of)::date, v_as_of) g;

  -- Six calendar months of cash in (receipts) and out (payments), oldest first.
  select jsonb_agg(jsonb_build_object('month', to_char(m.m, 'YYYY-MM'), 'label', to_char(m.m, 'Mon YYYY'),
           'inflow', coalesce((select sum(r.functional_amount) from mfin.receipt r
                               where r.organization_id = v_org and r.accounting_book_id = v_book and r.status = 'ACTIVE'
                                 and date_trunc('month', r.receipt_date) = m.m), 0),
           'outflow', coalesce((select sum(p.functional_amount) from mfin.payment p
                                where p.organization_id = v_org and p.accounting_book_id = v_book and p.status = 'ACTIVE'
                                  and date_trunc('month', p.payment_date) = m.m), 0)) order by m.m)
    into v_flow
  from generate_series(date_trunc('month', v_as_of) - interval '5 months', date_trunc('month', v_as_of), interval '1 month') as m(m);

  select jsonb_agg(jsonb_build_object('key', b.key, 'label', b.label,
           'amount', coalesce((select round(sum(i.outstanding_txn_amount * coalesce(i.exchange_rate, 1)), 2)
                               from mfin.ar_invoice i
                               where i.organization_id = v_org and i.accounting_book_id = v_book and i.status = 'ACTIVE'
                                 and i.outstanding_txn_amount > 0 and (v_as_of - i.due_date) between b.lo and b.hi), 0),
           'count', (select count(*) from mfin.ar_invoice i
                     where i.organization_id = v_org and i.accounting_book_id = v_book and i.status = 'ACTIVE'
                       and i.outstanding_txn_amount > 0 and (v_as_of - i.due_date) between b.lo and b.hi)) order by b.ord)
    into v_age
  from (values (1,'current','Current',-100000,0),(2,'1-30','1–30 days',1,30),(3,'31-60','31–60 days',31,60),
               (4,'61-90','61–90 days',61,90),(5,'90+','90+ days',91,100000)) as b(ord, key, label, lo, hi);

  select jsonb_build_object(
    'customers', (select count(*) from mfin.customer where organization_id = v_org and status = 'ACTIVE'),
    'vendors', (select count(*) from mfin.vendor where organization_id = v_org and status = 'ACTIVE'),
    'openInvoices', v_ar_n, 'openBills', v_ap_n,
    'documents', (select count(*) from mfin.ar_invoice where organization_id = v_org and accounting_book_id = v_book)
               + (select count(*) from mfin.ap_invoice where organization_id = v_org and accounting_book_id = v_book)
               + (select count(*) from mfin.receipt where organization_id = v_org and accounting_book_id = v_book)
               + (select count(*) from mfin.payment where organization_id = v_org and accounting_book_id = v_book))
    into v_counts;

  return jsonb_build_object(
    'connected', true, 'setUp', true, 'currency', v_ccy, 'asOf', v_as_of,
    'totalReceivables', round(v_ar, 2), 'overdueReceivables', round(v_ar_over, 2),
    'totalPayables', round(v_ap, 2), 'overduePayables', round(v_ap_over, 2),
    'netOperatingPosition', round(v_ar - v_ap, 2), 'cashPosition', round(v_cash, 2),
    'revenueThisMonth', round(v_rev, 2), 'expensesThisMonth', round(v_exp, 2),
    'cashFlow', coalesce(v_flow, '[]'::jsonb), 'receivablesAgeing', coalesce(v_age, '[]'::jsonb), 'counts', v_counts);
end $$;

-- credit note tables (empty — checked above) and added columns (all unset — checked above)
drop table if exists mfin.ar_credit_note_line;
drop table if exists mfin.ar_credit_note;
drop table if exists mfin.ap_credit_note_line;
drop table if exists mfin.ap_credit_note;
alter table mfin.ar_invoice drop column if exists reversal_journal_entry_id, drop column if exists void_reason,
  drop column if exists voided_by, drop column if exists voided_at, drop column if exists credited_txn_amount;
alter table mfin.ap_invoice drop column if exists reversal_journal_entry_id, drop column if exists void_reason,
  drop column if exists voided_by, drop column if exists voided_at, drop column if exists credited_txn_amount;
alter table mfin.receipt drop column if exists reversal_journal_entry_id, drop column if exists void_reason,
  drop column if exists voided_by, drop column if exists voided_at;
alter table mfin.payment drop column if exists reversal_journal_entry_id, drop column if exists void_reason,
  drop column if exists voided_by, drop column if exists voided_at;

do $post$ begin
  if to_regprocedure('mfin.fn_mfin_void_ar_invoice(jsonb)') is not null or to_regclass('mfin.ar_credit_note') is not null then
    raise exception 'ROLLBACK POST FAILED: lifecycle objects remain.';
  end if;
  if (select count(*) from mfin.fn_mfin_oob_document_type_spec()) <> 4 then raise exception 'ROLLBACK POST FAILED: document type spec.'; end if;
  raise notice 'ROLLBACK COMPLETE.';
end $post$;

commit;
