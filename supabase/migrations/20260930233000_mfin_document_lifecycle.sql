-- ═══════════════════════════════════════════════════════════════════════════════
-- 20260930233000  —  MFIN DOCUMENT LIFECYCLE: void, credit notes, un-allocate, multi-allocate
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- THE GAP
--   Invoices, bills, receipts and payments can only be CREATED. A wrong document
--   cannot be corrected: there is no void, no credit note, no way to take a
--   payment off the wrong invoice, and allocation is one invoice per call.
--
-- THE RULE (decided): a posted document is never edited.
--   · VOID       an invoice/bill with nothing applied to it, or a receipt/payment
--                (its allocations are released first). Posts a REVERSING journal
--                dated the void date; the original entry stays in the ledger.
--   · CREDIT     a credit note (AR) / vendor credit (AP) reduces ONE invoice or
--                bill by up to its outstanding balance. Posts its own journal
--                (AR: Dr revenue + Dr 2120 / Cr receivable; AP: Dr payable /
--                Cr expense + Cr 1300). Voidable the same way.
--   · UN-ALLOCATE  releases one allocation; no ledger effect (allocations never post).
--   · MULTI-ALLOCATE  one call applies a receipt/payment to several invoices/bills,
--                all or nothing, through the existing single-allocation RPC.
--
-- WHAT CHANGES IN EXISTING OBJECTS
--   · ar_invoice / ap_invoice: + credited_txn_amount (default 0), voided_at,
--     voided_by, void_reason, reversal_journal_entry_id.
--     receipt / payment: + voided_at, voided_by, void_reason, reversal_journal_entry_id.
--   · outstanding = total − paid − credited. fn_mfin_recompute_*_settlement are
--     replaced to include credits and to keep a VOID document at zero.
--   · A BEFORE INSERT guard on receipt_allocation / payment_allocation refuses a
--     voided document and any amount above the credit-aware outstanding. The live
--     allocate RPCs are NOT modified.
--   · fn_mfin_oob_document_type_spec gains AR_CREDIT_NOTE (CN) and AP_CREDIT_NOTE
--     (VCN); sequences are added for every existing fiscal year.
--   · fn_mfin_list_expenses excludes voided bills; the dashboard cash-flow chart
--     excludes voided receipts and payments.
--
-- APPLY:    after 20260930232000, as postgres
-- ROLLBACK: supabase/rollbacks/20260930233000_mfin_document_lifecycle_rollback.sql
-- VERIFY:   supabase/probes/mfin_document_lifecycle_verify.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

do $pre$
begin
  if current_user <> 'postgres' then
    raise exception 'PREFLIGHT P0 FAILED: apply as postgres, not %.', current_user;
  end if;
  if to_regprocedure('mfin.fn_mfin_run_report(text,jsonb)') is null
     or to_regprocedure('mfin.fn_mfin_post_document(text,uuid)') is null then
    raise exception 'PREFLIGHT P1 FAILED: apply 20260930230500, 231000 and 232000 first.';
  end if;
  if to_regprocedure('mfin.fn_mfin_allocate_receipt(jsonb)') is null
     or to_regprocedure('mfin.fn_mfin_allocate_payment(jsonb)') is null then
    raise exception 'PREFLIGHT P2 FAILED: the allocation RPCs are missing.';
  end if;
  if to_regclass('mfin.ar_credit_note') is not null or to_regclass('mfin.ap_credit_note') is not null then
    raise notice 'PREFLIGHT NOTE: credit note tables already exist (re-apply).';
  end if;
  raise notice 'PREFLIGHT PASSED.';
end $pre$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 1 — COLUMNS AND TABLES
-- ═══════════════════════════════════════════════════════════════════════════════
alter table mfin.ar_invoice add column if not exists credited_txn_amount numeric not null default 0;
alter table mfin.ap_invoice add column if not exists credited_txn_amount numeric not null default 0;
alter table mfin.ar_invoice add column if not exists voided_at timestamptz;
alter table mfin.ar_invoice add column if not exists voided_by uuid;
alter table mfin.ar_invoice add column if not exists void_reason text;
alter table mfin.ar_invoice add column if not exists reversal_journal_entry_id uuid references mfin.journal_entry(id);
alter table mfin.ap_invoice add column if not exists voided_at timestamptz;
alter table mfin.ap_invoice add column if not exists voided_by uuid;
alter table mfin.ap_invoice add column if not exists void_reason text;
alter table mfin.ap_invoice add column if not exists reversal_journal_entry_id uuid references mfin.journal_entry(id);
alter table mfin.receipt add column if not exists voided_at timestamptz;
alter table mfin.receipt add column if not exists voided_by uuid;
alter table mfin.receipt add column if not exists void_reason text;
alter table mfin.receipt add column if not exists reversal_journal_entry_id uuid references mfin.journal_entry(id);
alter table mfin.payment add column if not exists voided_at timestamptz;
alter table mfin.payment add column if not exists voided_by uuid;
alter table mfin.payment add column if not exists void_reason text;
alter table mfin.payment add column if not exists reversal_journal_entry_id uuid references mfin.journal_entry(id);

create table if not exists mfin.ar_credit_note (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  legal_entity_id uuid not null references mfin.legal_entity(id),
  accounting_book_id uuid not null references mfin.accounting_book(id),
  accounting_period_id uuid not null references mfin.accounting_period(id),
  customer_id uuid not null references mfin.customer(id),
  ar_invoice_id uuid not null references mfin.ar_invoice(id),
  credit_note_number text not null,
  credit_date date not null,
  reason text not null,
  transaction_currency_code character(3) not null references mfin.currency(currency_code),
  functional_currency_code character(3) not null references mfin.currency(currency_code),
  exchange_rate numeric not null default 1 check (exchange_rate > 0),
  subtotal_txn_amount numeric not null default 0,
  tax_txn_amount numeric not null default 0,
  total_txn_amount numeric not null default 0,
  total_func_amount numeric not null default 0,
  status_code text not null,
  posted_journal_entry_id uuid references mfin.journal_entry(id),
  reversal_journal_entry_id uuid references mfin.journal_entry(id),
  voided_at timestamptz, voided_by uuid, void_reason text,
  status text not null default 'ACTIVE',
  created_at timestamptz not null default now(), created_by uuid not null,
  updated_at timestamptz not null default now(), updated_by uuid not null,
  constraint ar_credit_note_entity_number_uq unique (legal_entity_id, credit_note_number)
);
create table if not exists mfin.ar_credit_note_line (
  id uuid primary key default gen_random_uuid(),
  ar_credit_note_id uuid not null references mfin.ar_credit_note(id),
  line_number integer not null,
  description text not null,
  amount numeric not null check (amount >= 0),
  tax_amount numeric not null default 0 check (tax_amount >= 0),
  revenue_account_id uuid not null references mfin.account(id),
  project_id uuid references mfin.project(id),
  status text not null default 'ACTIVE',
  created_at timestamptz not null default now(), created_by uuid not null,
  updated_at timestamptz not null default now(), updated_by uuid not null
);
create table if not exists mfin.ap_credit_note (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  legal_entity_id uuid not null references mfin.legal_entity(id),
  accounting_book_id uuid not null references mfin.accounting_book(id),
  accounting_period_id uuid not null references mfin.accounting_period(id),
  vendor_id uuid not null references mfin.vendor(id),
  ap_invoice_id uuid not null references mfin.ap_invoice(id),
  credit_note_number text not null,
  vendor_credit_reference text,
  credit_date date not null,
  reason text not null,
  transaction_currency_code character(3) not null references mfin.currency(currency_code),
  functional_currency_code character(3) not null references mfin.currency(currency_code),
  exchange_rate numeric not null default 1 check (exchange_rate > 0),
  subtotal_txn_amount numeric not null default 0,
  tax_txn_amount numeric not null default 0,
  total_txn_amount numeric not null default 0,
  total_func_amount numeric not null default 0,
  status_code text not null,
  posted_journal_entry_id uuid references mfin.journal_entry(id),
  reversal_journal_entry_id uuid references mfin.journal_entry(id),
  voided_at timestamptz, voided_by uuid, void_reason text,
  status text not null default 'ACTIVE',
  created_at timestamptz not null default now(), created_by uuid not null,
  updated_at timestamptz not null default now(), updated_by uuid not null,
  constraint ap_credit_note_entity_number_uq unique (legal_entity_id, credit_note_number)
);
create table if not exists mfin.ap_credit_note_line (
  id uuid primary key default gen_random_uuid(),
  ap_credit_note_id uuid not null references mfin.ap_credit_note(id),
  line_number integer not null,
  description text not null,
  amount numeric not null check (amount >= 0),
  tax_amount numeric not null default 0 check (tax_amount >= 0),
  expense_or_asset_account_id uuid not null references mfin.account(id),
  project_id uuid references mfin.project(id),
  status text not null default 'ACTIVE',
  created_at timestamptz not null default now(), created_by uuid not null,
  updated_at timestamptz not null default now(), updated_by uuid not null
);
create index if not exists ar_credit_note_invoice_idx on mfin.ar_credit_note (ar_invoice_id);
create index if not exists ap_credit_note_invoice_idx on mfin.ap_credit_note (ap_invoice_id);
create index if not exists ar_credit_note_line_parent_idx on mfin.ar_credit_note_line (ar_credit_note_id);
create index if not exists ap_credit_note_line_parent_idx on mfin.ap_credit_note_line (ap_credit_note_id);

-- RLS: read under the same grant as the invoice it credits; writes only via RPC.
alter table mfin.ar_credit_note enable row level security;
alter table mfin.ar_credit_note_line enable row level security;
alter table mfin.ap_credit_note enable row level security;
alter table mfin.ap_credit_note_line enable row level security;
drop policy if exists mfin_ar_credit_note_select on mfin.ar_credit_note;
create policy mfin_ar_credit_note_select on mfin.ar_credit_note for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MI_INVOICE'], 'READ'));
drop policy if exists mfin_ar_credit_note_line_select on mfin.ar_credit_note_line;
create policy mfin_ar_credit_note_line_select on mfin.ar_credit_note_line for select to authenticated
  using (exists (select 1 from mfin.ar_credit_note h where h.id = ar_credit_note_id
                 and admin.fn_has_interface_privilege_in_org(h.organization_id, array['MFIN_MI_INVOICE'], 'READ')));
drop policy if exists mfin_ap_credit_note_select on mfin.ap_credit_note;
create policy mfin_ap_credit_note_select on mfin.ap_credit_note for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MO_INVOICE'], 'READ'));
drop policy if exists mfin_ap_credit_note_line_select on mfin.ap_credit_note_line;
create policy mfin_ap_credit_note_line_select on mfin.ap_credit_note_line for select to authenticated
  using (exists (select 1 from mfin.ap_credit_note h where h.id = ap_credit_note_id
                 and admin.fn_has_interface_privilege_in_org(h.organization_id, array['MFIN_MO_INVOICE'], 'READ')));

do $grants$
declare t text;
begin
  foreach t in array array['mfin.ar_credit_note','mfin.ar_credit_note_line','mfin.ap_credit_note','mfin.ap_credit_note_line'] loop
    execute format('revoke all on %s from public', t);
    if exists (select 1 from pg_roles where rolname = 'anon') then execute format('revoke all on %s from anon', t); end if;
    if exists (select 1 from pg_roles where rolname = 'authenticated') then
      execute format('revoke all on %s from authenticated', t);
      execute format('grant select on %s to authenticated', t);
    end if;
    if exists (select 1 from pg_roles where rolname = 'service_role') then execute format('grant all on %s to service_role', t); end if;
  end loop;
end $grants$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 2 — DOCUMENT TYPES AND SEQUENCES
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_oob_document_type_spec()
returns table (document_type_code text, prefix text)
language sql
immutable
as $$
  select * from (values
    ('AR_INVOICE','INV-'), ('AP_INVOICE','BILL-'),
    ('AR_RECEIPT','RCPT-'), ('AP_PAYMENT','PMT-'),
    ('AR_CREDIT_NOTE','CN-'), ('AP_CREDIT_NOTE','VCN-')
  ) as t(document_type_code, prefix)
$$;

-- every fiscal year that already has numbering gets the two new series
insert into mfin.document_sequence (organization_id, legal_entity_id, document_type_code, fiscal_year_id,
                                    prefix, next_number, padding_length, reset_frequency, status, created_by, updated_by)
select distinct on (ds.organization_id, ds.legal_entity_id, ds.fiscal_year_id, s.document_type_code)
       ds.organization_id, ds.legal_entity_id, s.document_type_code, ds.fiscal_year_id,
       rtrim(s.prefix, '-'), 1, 6, 'YEARLY', 'ACTIVE', ds.created_by, ds.created_by
from mfin.document_sequence ds
cross join (select * from mfin.fn_mfin_oob_document_type_spec()
            where document_type_code in ('AR_CREDIT_NOTE','AP_CREDIT_NOTE')) s
where ds.document_type_code = 'AR_INVOICE'
  and not exists (select 1 from mfin.document_sequence x
                  where x.organization_id = ds.organization_id and x.legal_entity_id = ds.legal_entity_id
                    and x.fiscal_year_id = ds.fiscal_year_id and x.document_type_code = s.document_type_code)
order by ds.organization_id, ds.legal_entity_id, ds.fiscal_year_id, s.document_type_code, ds.created_at;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 3 — SHARED HELPERS (internal)
-- ═══════════════════════════════════════════════════════════════════════════════

-- The open period of a book that contains a date.
create or replace function mfin.fn_mfin_period_for_date(p_book uuid, p_date date)
returns uuid
language plpgsql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v uuid; v_code text; v_name text;
begin
  select ap.id, ap.status_code, ap.period_name into v, v_code, v_name
  from mfin.accounting_book ab
  join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
  join mfin.accounting_period ap on ap.fiscal_year_id = fy.id
  where ab.id = p_book and p_date between ap.start_date and ap.end_date and ap.status = 'ACTIVE'
  order by ap.period_number limit 1;
  if v is null then
    raise exception 'No accounting period covers %. Set up the fiscal year for that date first.', p_date
      using errcode = 'no_data_found';
  end if;
  if v_code <> 'OPEN' then
    raise exception 'The accounting period % (%) is %. Choose a date in an open period.', v_name, p_date, lower(v_code)
      using errcode = 'invalid_parameter_value';
  end if;
  return v;
end $$;

-- One posting batch per book, day and module (the same rule the posting engine uses).
create or replace function mfin.fn_mfin_batch_for(p_org bigint, p_book uuid, p_date date, p_module text, p_actor uuid)
returns uuid
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v uuid;
begin
  select pb.id into v from mfin.posting_batch pb
  where pb.organization_id = p_org and pb.accounting_book_id = p_book and pb.batch_date = p_date
    and pb.source_module_code = p_module and pb.status = 'ACTIVE' and pb.status_code = 'POSTED'
  order by pb.created_at limit 1;
  if v is null then
    insert into mfin.posting_batch (organization_id, accounting_book_id, batch_number, batch_date, source_module_code,
                                    status_code, posted_at, posted_by, status, created_by, updated_by)
    values (p_org, p_book, p_module || '-' || to_char(p_date, 'YYYYMMDD'), p_date, p_module,
            'POSTED', now(), p_actor, 'ACTIVE', p_actor, p_actor)
    returning id into v;
  end if;
  return v;
end $$;

-- A reversing entry: every line's debit and credit swapped, dated p_date, linked
-- from the original through reversal_journal_entry_id. Idempotent.
create or replace function mfin.fn_mfin_reverse_journal(p_journal_entry_id uuid, p_date date, p_actor uuid, p_reason text)
returns uuid
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare je mfin.journal_entry%rowtype; v_new uuid; v_period uuid; v_batch uuid;
begin
  select * into je from mfin.journal_entry where id = p_journal_entry_id for update;
  if je.id is null then raise exception 'Internal: journal % not found.', p_journal_entry_id; end if;
  if je.reversal_journal_entry_id is not null then return je.reversal_journal_entry_id; end if;
  if p_date < je.journal_date then
    raise exception 'A reversal cannot be dated % — before the original entry (%).', p_date, je.journal_date
      using errcode = 'invalid_parameter_value';
  end if;
  v_period := mfin.fn_mfin_period_for_date(je.accounting_book_id, p_date);
  v_batch  := mfin.fn_mfin_batch_for(je.organization_id, je.accounting_book_id, p_date, je.source_module_code, p_actor);

  insert into mfin.journal_entry (organization_id, accounting_book_id, accounting_period_id, posting_batch_id,
                                  journal_number, journal_date, source_module_code, source_document_type,
                                  source_document_id, description, transaction_currency_code, functional_currency_code,
                                  exchange_rate, status_code, posted_at, status, created_by, updated_by)
  values (je.organization_id, je.accounting_book_id, v_period, v_batch, je.journal_number || '-REV', p_date,
          je.source_module_code, je.source_document_type, je.source_document_id,
          'Reversal of ' || je.journal_number || coalesce(': ' || nullif(btrim(p_reason), ''), ''),
          je.transaction_currency_code, je.functional_currency_code, je.exchange_rate, 'POSTED', now(), 'ACTIVE',
          p_actor, p_actor)
  returning id into v_new;

  insert into mfin.journal_entry_line (journal_entry_id, line_number, account_id, description, debit_amount, credit_amount,
                                       customer_id, vendor_id, project_id, status, created_by, updated_by)
  select v_new, l.line_number, l.account_id, l.description, l.credit_amount, l.debit_amount,
         l.customer_id, l.vendor_id, l.project_id, 'ACTIVE', p_actor, p_actor
  from mfin.journal_entry_line l where l.journal_entry_id = je.id and l.status = 'ACTIVE';

  update mfin.journal_entry set reversal_journal_entry_id = v_new, updated_at = now(), updated_by = p_actor
  where id = je.id;
  return v_new;
end $$;

-- The caller's organization once it holds p_privilege on ONE interface.
create or replace function mfin.fn_mfin_write_org(p_interface text, p_privilege text)
returns bigint
language plpgsql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_org bigint;
begin
  if auth.uid() is null then raise exception 'Not authenticated.' using errcode = '28000'; end if;
  if not mfin.fn_mfin_is_active_app_user() then
    raise exception 'No active app user for the current session.' using errcode = '42501';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array[p_interface], p_privilege) then
    raise exception 'You do not have permission to do this in the current organization.' using errcode = '42501';
  end if;
  return v_org;
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 4 — SETTLEMENT: credits count, voided documents stay at zero
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_recompute_ar_invoice_settlement(p_ar_invoice_id uuid)
returns void
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_paid numeric; v_credited numeric; v_total numeric; v_code text;
begin
  select coalesce(sum(ra.allocated_txn_amount), 0) into v_paid
  from mfin.receipt_allocation ra
  where ra.ar_invoice_id = p_ar_invoice_id and ra.status = 'ACTIVE';

  select coalesce(sum(cn.total_txn_amount), 0) into v_credited
  from mfin.ar_credit_note cn
  where cn.ar_invoice_id = p_ar_invoice_id and cn.status = 'ACTIVE' and cn.status_code <> 'VOID';

  select i.total_txn_amount, i.status_code into v_total, v_code
  from mfin.ar_invoice i where i.id = p_ar_invoice_id;
  if v_total is null then
    raise exception 'Internal: AR invoice % vanished during recompute.', p_ar_invoice_id;
  end if;
  if v_paid + v_credited > v_total then
    raise exception 'Internal: AR invoice % is over-settled (paid % + credited % > %).', p_ar_invoice_id, v_paid, v_credited, v_total;
  end if;

  update mfin.ar_invoice
     set paid_txn_amount        = v_paid,
         credited_txn_amount    = v_credited,
         outstanding_txn_amount = case when v_code = 'VOID' then 0 else v_total - v_paid - v_credited end,
         updated_at             = now(),
         updated_by             = coalesce(auth.uid(), updated_by)
   where id = p_ar_invoice_id;
end $$;

create or replace function mfin.fn_mfin_recompute_ap_invoice_settlement(p_ap_invoice_id uuid)
returns void
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_paid numeric; v_credited numeric; v_total numeric; v_code text;
begin
  select coalesce(sum(pa.allocated_txn_amount), 0) into v_paid
  from mfin.payment_allocation pa
  where pa.ap_invoice_id = p_ap_invoice_id and pa.status = 'ACTIVE';

  select coalesce(sum(cn.total_txn_amount), 0) into v_credited
  from mfin.ap_credit_note cn
  where cn.ap_invoice_id = p_ap_invoice_id and cn.status = 'ACTIVE' and cn.status_code <> 'VOID';

  select i.total_txn_amount, i.status_code into v_total, v_code
  from mfin.ap_invoice i where i.id = p_ap_invoice_id;
  if v_total is null then
    raise exception 'Internal: AP invoice % vanished during recompute.', p_ap_invoice_id;
  end if;
  if v_paid + v_credited > v_total then
    raise exception 'Internal: AP invoice % is over-settled (paid % + credited % > %).', p_ap_invoice_id, v_paid, v_credited, v_total;
  end if;

  update mfin.ap_invoice
     set paid_txn_amount        = v_paid,
         credited_txn_amount    = v_credited,
         outstanding_txn_amount = case when v_code = 'VOID' then 0 else v_total - v_paid - v_credited end,
         updated_at             = now(),
         updated_by             = coalesce(auth.uid(), updated_by)
   where id = p_ap_invoice_id;
end $$;

-- Guard on every new allocation: no voided document, and never beyond the
-- credit-aware outstanding (the allocate RPCs check paid only).
create or replace function mfin.fn_mfin_guard_allocation()
returns trigger
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_code text; v_doc text; v_total numeric; v_paid numeric; v_credited numeric;
begin
  if new.status <> 'ACTIVE' then return new; end if;
  if tg_table_name = 'receipt_allocation' then
    select status_code into v_doc from mfin.receipt where id = new.receipt_id;
    if v_doc = 'VOID' then raise exception 'That receipt has been voided.' using errcode = 'invalid_parameter_value'; end if;
    select i.status_code, i.total_txn_amount, i.credited_txn_amount into v_code, v_total, v_credited
    from mfin.ar_invoice i where i.id = new.ar_invoice_id;
    select coalesce(sum(allocated_txn_amount), 0) into v_paid from mfin.receipt_allocation
    where ar_invoice_id = new.ar_invoice_id and status = 'ACTIVE' and id <> new.id;
  else
    select status_code into v_doc from mfin.payment where id = new.payment_id;
    if v_doc = 'VOID' then raise exception 'That payment has been voided.' using errcode = 'invalid_parameter_value'; end if;
    select i.status_code, i.total_txn_amount, i.credited_txn_amount into v_code, v_total, v_credited
    from mfin.ap_invoice i where i.id = new.ap_invoice_id;
    select coalesce(sum(allocated_txn_amount), 0) into v_paid from mfin.payment_allocation
    where ap_invoice_id = new.ap_invoice_id and status = 'ACTIVE' and id <> new.id;
  end if;
  if v_code = 'VOID' then
    raise exception 'That invoice has been voided and cannot be paid.' using errcode = 'invalid_parameter_value';
  end if;
  if new.allocated_txn_amount > v_total - v_paid - coalesce(v_credited, 0) then
    raise exception 'That is more than this invoice has outstanding after credits. Total %, paid %, credited %, outstanding %.',
      v_total, v_paid, coalesce(v_credited, 0), v_total - v_paid - coalesce(v_credited, 0)
      using errcode = 'invalid_parameter_value';
  end if;
  return new;
end $$;

drop trigger if exists trg_mfin_guard_receipt_allocation on mfin.receipt_allocation;
create trigger trg_mfin_guard_receipt_allocation before insert or update of status, allocated_txn_amount on mfin.receipt_allocation
  for each row execute function mfin.fn_mfin_guard_allocation();
drop trigger if exists trg_mfin_guard_payment_allocation on mfin.payment_allocation;
create trigger trg_mfin_guard_payment_allocation before insert or update of status, allocated_txn_amount on mfin.payment_allocation
  for each row execute function mfin.fn_mfin_guard_allocation();

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 5 — VOID: invoices and bills
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_void_ar_invoice(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_org bigint; v_id uuid; v_date date; v_reason text; i mfin.ar_invoice%rowtype; v_rev uuid; v_actor uuid := auth.uid();
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['arInvoiceId','voidDate','reason'], 'The void request');
  v_org := mfin.fn_mfin_write_org('MFIN_MI_INVOICE', 'UPDATE');
  v_id := nullif(p_payload->>'arInvoiceId', '')::uuid;
  v_date := coalesce(nullif(p_payload->>'voidDate', '')::date, current_date);
  v_reason := nullif(btrim(coalesce(p_payload->>'reason', '')), '');
  if v_id is null then raise exception 'An invoice is required.' using errcode = 'null_value_not_allowed'; end if;
  if v_reason is null then raise exception 'A reason is required to void an invoice.' using errcode = 'null_value_not_allowed'; end if;

  select * into i from mfin.ar_invoice where id = v_id for update;
  if i.id is null or i.organization_id <> v_org then
    raise exception 'That invoice does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if i.status_code = 'VOID' then raise exception 'Invoice % is already void.', i.invoice_number; end if;
  if exists (select 1 from mfin.receipt_allocation where ar_invoice_id = v_id and status = 'ACTIVE') then
    raise exception 'Invoice % has payments applied. Remove them first (or issue a credit note instead).', i.invoice_number
      using errcode = 'invalid_parameter_value';
  end if;
  if exists (select 1 from mfin.ar_credit_note where ar_invoice_id = v_id and status = 'ACTIVE' and status_code <> 'VOID') then
    raise exception 'Invoice % has credit notes. Void them first.', i.invoice_number using errcode = 'invalid_parameter_value';
  end if;
  if v_date < i.invoice_date then
    raise exception 'The void date % is before the invoice date %.', v_date, i.invoice_date using errcode = 'invalid_parameter_value';
  end if;

  if i.posted_journal_entry_id is null and i.total_txn_amount <> 0 then
    perform mfin.fn_mfin_post_document('AR_INVOICE', v_id);
    select * into i from mfin.ar_invoice where id = v_id;
  end if;
  if i.posted_journal_entry_id is not null then
    v_rev := mfin.fn_mfin_reverse_journal(i.posted_journal_entry_id, v_date, v_actor, v_reason);
  end if;

  update mfin.ar_invoice
     set status_code = 'VOID', voided_at = now(), voided_by = v_actor, void_reason = v_reason,
         reversal_journal_entry_id = v_rev, updated_at = now(), updated_by = v_actor
   where id = v_id;
  perform mfin.fn_mfin_recompute_ar_invoice_settlement(v_id);
  return jsonb_build_object('arInvoiceId', v_id, 'invoiceNumber', i.invoice_number, 'statusCode', 'VOID',
                            'reversalJournalEntryId', v_rev);
end $$;

create or replace function mfin.fn_mfin_void_ap_invoice(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_org bigint; v_id uuid; v_date date; v_reason text; i mfin.ap_invoice%rowtype; v_rev uuid; v_actor uuid := auth.uid();
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['apInvoiceId','voidDate','reason'], 'The void request');
  v_org := mfin.fn_mfin_write_org('MFIN_MO_INVOICE', 'UPDATE');
  v_id := nullif(p_payload->>'apInvoiceId', '')::uuid;
  v_date := coalesce(nullif(p_payload->>'voidDate', '')::date, current_date);
  v_reason := nullif(btrim(coalesce(p_payload->>'reason', '')), '');
  if v_id is null then raise exception 'A bill is required.' using errcode = 'null_value_not_allowed'; end if;
  if v_reason is null then raise exception 'A reason is required to void a bill.' using errcode = 'null_value_not_allowed'; end if;

  select * into i from mfin.ap_invoice where id = v_id for update;
  if i.id is null or i.organization_id <> v_org then
    raise exception 'That bill does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if i.status_code = 'VOID' then raise exception 'Bill % is already void.', i.internal_document_number; end if;
  if exists (select 1 from mfin.payment_allocation where ap_invoice_id = v_id and status = 'ACTIVE') then
    raise exception 'Bill % has payments applied. Remove them first (or record a vendor credit instead).', i.internal_document_number
      using errcode = 'invalid_parameter_value';
  end if;
  if exists (select 1 from mfin.ap_credit_note where ap_invoice_id = v_id and status = 'ACTIVE' and status_code <> 'VOID') then
    raise exception 'Bill % has vendor credits. Void them first.', i.internal_document_number using errcode = 'invalid_parameter_value';
  end if;
  if v_date < i.invoice_date then
    raise exception 'The void date % is before the bill date %.', v_date, i.invoice_date using errcode = 'invalid_parameter_value';
  end if;

  if i.posted_journal_entry_id is null and i.total_txn_amount <> 0 then
    perform mfin.fn_mfin_post_document('AP_INVOICE', v_id);
    select * into i from mfin.ap_invoice where id = v_id;
  end if;
  if i.posted_journal_entry_id is not null then
    v_rev := mfin.fn_mfin_reverse_journal(i.posted_journal_entry_id, v_date, v_actor, v_reason);
  end if;

  update mfin.ap_invoice
     set status_code = 'VOID', voided_at = now(), voided_by = v_actor, void_reason = v_reason,
         reversal_journal_entry_id = v_rev, updated_at = now(), updated_by = v_actor
   where id = v_id;
  perform mfin.fn_mfin_recompute_ap_invoice_settlement(v_id);
  return jsonb_build_object('apInvoiceId', v_id, 'documentNumber', i.internal_document_number, 'statusCode', 'VOID',
                            'reversalJournalEntryId', v_rev);
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 6 — VOID: receipts and payments (allocations released first)
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_void_receipt(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_org bigint; v_id uuid; v_date date; v_reason text; r mfin.receipt%rowtype; v_rev uuid;
        v_actor uuid := auth.uid(); v_inv uuid; v_n int := 0;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['receiptId','voidDate','reason'], 'The void request');
  v_org := mfin.fn_mfin_write_org('MFIN_MI_PAYMENT', 'UPDATE');
  v_id := nullif(p_payload->>'receiptId', '')::uuid;
  v_date := coalesce(nullif(p_payload->>'voidDate', '')::date, current_date);
  v_reason := nullif(btrim(coalesce(p_payload->>'reason', '')), '');
  if v_id is null then raise exception 'A receipt is required.' using errcode = 'null_value_not_allowed'; end if;
  if v_reason is null then raise exception 'A reason is required to void a receipt.' using errcode = 'null_value_not_allowed'; end if;

  select * into r from mfin.receipt where id = v_id for update;
  if r.id is null or r.organization_id <> v_org then
    raise exception 'That receipt does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if r.status_code = 'VOID' then raise exception 'Receipt % is already void.', r.receipt_number; end if;
  if v_date < r.receipt_date then
    raise exception 'The void date % is before the receipt date %.', v_date, r.receipt_date using errcode = 'invalid_parameter_value';
  end if;

  for v_inv in
    update mfin.receipt_allocation set status = 'VOID', updated_at = now(), updated_by = v_actor
    where receipt_id = v_id and status = 'ACTIVE' returning ar_invoice_id
  loop
    v_n := v_n + 1;
    perform mfin.fn_mfin_recompute_ar_invoice_settlement(v_inv);
  end loop;

  if r.posted_journal_entry_id is null then
    perform mfin.fn_mfin_post_document('AR_RECEIPT', v_id);
    select * into r from mfin.receipt where id = v_id;
  end if;
  if r.posted_journal_entry_id is not null then
    v_rev := mfin.fn_mfin_reverse_journal(r.posted_journal_entry_id, v_date, v_actor, v_reason);
  end if;

  update mfin.receipt
     set status_code = 'VOID', voided_at = now(), voided_by = v_actor, void_reason = v_reason,
         reversal_journal_entry_id = v_rev, updated_at = now(), updated_by = v_actor
   where id = v_id;
  return jsonb_build_object('receiptId', v_id, 'receiptNumber', r.receipt_number, 'statusCode', 'VOID',
                            'allocationsReleased', v_n, 'reversalJournalEntryId', v_rev);
end $$;

create or replace function mfin.fn_mfin_void_payment(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_org bigint; v_id uuid; v_date date; v_reason text; p mfin.payment%rowtype; v_rev uuid;
        v_actor uuid := auth.uid(); v_inv uuid; v_n int := 0;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['paymentId','voidDate','reason'], 'The void request');
  v_org := mfin.fn_mfin_write_org('MFIN_MO_PAYMENT', 'UPDATE');
  v_id := nullif(p_payload->>'paymentId', '')::uuid;
  v_date := coalesce(nullif(p_payload->>'voidDate', '')::date, current_date);
  v_reason := nullif(btrim(coalesce(p_payload->>'reason', '')), '');
  if v_id is null then raise exception 'A payment is required.' using errcode = 'null_value_not_allowed'; end if;
  if v_reason is null then raise exception 'A reason is required to void a payment.' using errcode = 'null_value_not_allowed'; end if;

  select * into p from mfin.payment where id = v_id for update;
  if p.id is null or p.organization_id <> v_org then
    raise exception 'That payment does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if p.status_code = 'VOID' then raise exception 'Payment % is already void.', p.payment_number; end if;
  if v_date < p.payment_date then
    raise exception 'The void date % is before the payment date %.', v_date, p.payment_date using errcode = 'invalid_parameter_value';
  end if;

  for v_inv in
    update mfin.payment_allocation set status = 'VOID', updated_at = now(), updated_by = v_actor
    where payment_id = v_id and status = 'ACTIVE' returning ap_invoice_id
  loop
    v_n := v_n + 1;
    perform mfin.fn_mfin_recompute_ap_invoice_settlement(v_inv);
  end loop;

  if p.posted_journal_entry_id is null then
    perform mfin.fn_mfin_post_document('AP_PAYMENT', v_id);
    select * into p from mfin.payment where id = v_id;
  end if;
  if p.posted_journal_entry_id is not null then
    v_rev := mfin.fn_mfin_reverse_journal(p.posted_journal_entry_id, v_date, v_actor, v_reason);
  end if;

  update mfin.payment
     set status_code = 'VOID', voided_at = now(), voided_by = v_actor, void_reason = v_reason,
         reversal_journal_entry_id = v_rev, updated_at = now(), updated_by = v_actor
   where id = v_id;
  return jsonb_build_object('paymentId', v_id, 'paymentNumber', p.payment_number, 'statusCode', 'VOID',
                            'allocationsReleased', v_n, 'reversalJournalEntryId', v_rev);
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 7 — UN-ALLOCATE and MULTI-ALLOCATE
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_unallocate_receipt(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_org bigint; v_id uuid; a record; v_actor uuid := auth.uid();
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['allocationId'], 'The request');
  v_org := mfin.fn_mfin_write_org('MFIN_MI_PAYMENT', 'UPDATE');
  v_id := nullif(p_payload->>'allocationId', '')::uuid;
  if v_id is null then raise exception 'An allocation is required.' using errcode = 'null_value_not_allowed'; end if;
  select ra.id, ra.ar_invoice_id, ra.status, r.organization_id into a
  from mfin.receipt_allocation ra join mfin.receipt r on r.id = ra.receipt_id
  where ra.id = v_id for update of ra;
  if a.id is null or a.organization_id <> v_org then
    raise exception 'That allocation does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if a.status <> 'ACTIVE' then raise exception 'That allocation has already been removed.'; end if;
  update mfin.receipt_allocation set status = 'VOID', updated_at = now(), updated_by = v_actor where id = v_id;
  perform mfin.fn_mfin_recompute_ar_invoice_settlement(a.ar_invoice_id);
  return jsonb_build_object('allocationId', v_id, 'arInvoiceId', a.ar_invoice_id, 'status', 'VOID');
end $$;

create or replace function mfin.fn_mfin_unallocate_payment(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_org bigint; v_id uuid; a record; v_actor uuid := auth.uid();
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['allocationId'], 'The request');
  v_org := mfin.fn_mfin_write_org('MFIN_MO_PAYMENT', 'UPDATE');
  v_id := nullif(p_payload->>'allocationId', '')::uuid;
  if v_id is null then raise exception 'An allocation is required.' using errcode = 'null_value_not_allowed'; end if;
  select pa.id, pa.ap_invoice_id, pa.status, p.organization_id into a
  from mfin.payment_allocation pa join mfin.payment p on p.id = pa.payment_id
  where pa.id = v_id for update of pa;
  if a.id is null or a.organization_id <> v_org then
    raise exception 'That allocation does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if a.status <> 'ACTIVE' then raise exception 'That allocation has already been removed.'; end if;
  update mfin.payment_allocation set status = 'VOID', updated_at = now(), updated_by = v_actor where id = v_id;
  perform mfin.fn_mfin_recompute_ap_invoice_settlement(a.ap_invoice_id);
  return jsonb_build_object('allocationId', v_id, 'apInvoiceId', a.ap_invoice_id, 'status', 'VOID');
end $$;

-- All or nothing: each item goes through the reviewed single-allocation RPC.
create or replace function mfin.fn_mfin_allocate_receipt_many(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_item jsonb; v_out jsonb := '[]'::jsonb;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['receiptId','allocationDate','allocations'], 'The allocation batch');
  if jsonb_typeof(p_payload->'allocations') <> 'array' or jsonb_array_length(p_payload->'allocations') = 0 then
    raise exception 'At least one allocation is required.' using errcode = 'invalid_parameter_value';
  end if;
  for v_item in select * from jsonb_array_elements(p_payload->'allocations') loop
    perform mfin.fn_mfin_assert_payload_keys(v_item, array['arInvoiceId','allocationAmount'], 'An allocation');
    v_out := v_out || jsonb_build_array(mfin.fn_mfin_allocate_receipt(jsonb_build_object(
      'receiptId', p_payload->>'receiptId', 'arInvoiceId', v_item->>'arInvoiceId',
      'allocationAmount', v_item->>'allocationAmount', 'allocationDate', p_payload->>'allocationDate')));
  end loop;
  return jsonb_build_object('allocations', v_out);
end $$;

create or replace function mfin.fn_mfin_allocate_payment_many(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_item jsonb; v_out jsonb := '[]'::jsonb;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['paymentId','allocationDate','allocations'], 'The allocation batch');
  if jsonb_typeof(p_payload->'allocations') <> 'array' or jsonb_array_length(p_payload->'allocations') = 0 then
    raise exception 'At least one allocation is required.' using errcode = 'invalid_parameter_value';
  end if;
  for v_item in select * from jsonb_array_elements(p_payload->'allocations') loop
    perform mfin.fn_mfin_assert_payload_keys(v_item, array['apInvoiceId','allocationAmount'], 'An allocation');
    v_out := v_out || jsonb_build_array(mfin.fn_mfin_allocate_payment(jsonb_build_object(
      'paymentId', p_payload->>'paymentId', 'apInvoiceId', v_item->>'apInvoiceId',
      'allocationAmount', v_item->>'allocationAmount', 'allocationDate', p_payload->>'allocationDate')));
  end loop;
  return jsonb_build_object('allocations', v_out);
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 8 — CREDIT NOTES
-- ═══════════════════════════════════════════════════════════════════════════════

-- Posts one credit note (internal). AR: Dr revenue lines, Dr 2120 tax, Cr receivable.
-- AP: Dr payable, Cr expense lines, Cr 1300 tax. Idempotent.
create or replace function mfin.fn_mfin_post_credit_note(p_kind text, p_id uuid)
returns uuid
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  h record; v_ctrl uuid; v_party text; v_lines jsonb; v_tax numeric; v_tax_acct uuid; v_sample uuid;
  v_total numeric; v_je uuid; v_batch uuid; v_desc text; v_module text; v_dr numeric; v_cr numeric;
begin
  if p_kind = 'AR_CREDIT_NOTE' then
    select cn.*, c.receivable_account_id ctrl, c.customer_name party into h
    from mfin.ar_credit_note cn join mfin.customer c on c.id = cn.customer_id where cn.id = p_id for update of cn;
  elsif p_kind = 'AP_CREDIT_NOTE' then
    select cn.*, v.payable_account_id ctrl, v.vendor_name party into h
    from mfin.ap_credit_note cn join mfin.vendor v on v.id = cn.vendor_id where cn.id = p_id for update of cn;
  else
    raise exception 'Internal: unknown credit note kind %.', p_kind;
  end if;
  if h.id is null then return null; end if;
  if h.posted_journal_entry_id is not null then return h.posted_journal_entry_id; end if;
  if h.status <> 'ACTIVE' or h.status_code = 'VOID' then return null; end if;

  v_module := case when p_kind = 'AR_CREDIT_NOTE' then 'AR' else 'AP' end;
  v_desc := case when p_kind = 'AR_CREDIT_NOTE' then 'Credit note ' else 'Vendor credit ' end
            || h.credit_note_number || ' — ' || h.party;

  if p_kind = 'AR_CREDIT_NOTE' then
    select coalesce(jsonb_agg(jsonb_build_object('n', 100 + l.line_number, 'a', l.revenue_account_id, 'd', l.description,
             'dr', round(l.amount * h.exchange_rate, 2), 'cr', 0, 'c', h.customer_id, 'v', null, 'p', l.project_id)
             order by l.line_number), '[]'::jsonb),
           coalesce(sum(round(l.tax_amount * h.exchange_rate, 2)), 0), min(l.revenue_account_id::text)::uuid
      into v_lines, v_tax, v_sample
    from mfin.ar_credit_note_line l where l.ar_credit_note_id = p_id and l.status = 'ACTIVE' and (l.amount <> 0 or l.tax_amount <> 0);
    if v_tax <> 0 then
      v_tax_acct := mfin.fn_mfin_account_by_code(h.legal_entity_id, v_sample, '2120');
      if v_tax_acct is null then raise exception 'Cannot post credit note %: no Sales Tax Payable account (2120).', h.credit_note_number; end if;
      v_lines := v_lines || jsonb_build_array(jsonb_build_object('n', 900, 'a', v_tax_acct, 'd', 'Sales tax on ' || h.credit_note_number,
                   'dr', v_tax, 'cr', 0, 'c', h.customer_id, 'v', null, 'p', null));
    end if;
    select coalesce(sum((x->>'dr')::numeric), 0) into v_total from jsonb_array_elements(v_lines) x;
    v_lines := jsonb_build_array(jsonb_build_object('n', 1, 'a', h.ctrl, 'd', v_desc, 'dr', 0, 'cr', v_total,
                 'c', h.customer_id, 'v', null, 'p', null)) || v_lines;
  else
    select coalesce(jsonb_agg(jsonb_build_object('n', 100 + l.line_number, 'a', l.expense_or_asset_account_id, 'd', l.description,
             'dr', 0, 'cr', round(l.amount * h.exchange_rate, 2), 'c', null, 'v', h.vendor_id, 'p', l.project_id)
             order by l.line_number), '[]'::jsonb),
           coalesce(sum(round(l.tax_amount * h.exchange_rate, 2)), 0), min(l.expense_or_asset_account_id::text)::uuid
      into v_lines, v_tax, v_sample
    from mfin.ap_credit_note_line l where l.ap_credit_note_id = p_id and l.status = 'ACTIVE' and (l.amount <> 0 or l.tax_amount <> 0);
    if v_tax <> 0 then
      v_tax_acct := mfin.fn_mfin_account_by_code(h.legal_entity_id, v_sample, '1300');
      if v_tax_acct is null then raise exception 'Cannot post vendor credit %: no Input Tax Recoverable account (1300).', h.credit_note_number; end if;
      v_lines := v_lines || jsonb_build_array(jsonb_build_object('n', 900, 'a', v_tax_acct, 'd', 'Input tax on ' || h.credit_note_number,
                   'dr', 0, 'cr', v_tax, 'c', null, 'v', h.vendor_id, 'p', null));
    end if;
    select coalesce(sum((x->>'cr')::numeric), 0) into v_total from jsonb_array_elements(v_lines) x;
    v_lines := jsonb_build_array(jsonb_build_object('n', 1, 'a', h.ctrl, 'd', v_desc, 'dr', v_total, 'cr', 0,
                 'c', null, 'v', h.vendor_id, 'p', null)) || v_lines;
  end if;

  select coalesce(jsonb_agg(x order by (x->>'n')::int), '[]'::jsonb) into v_lines
  from jsonb_array_elements(v_lines) x where (x->>'dr')::numeric <> 0 or (x->>'cr')::numeric <> 0;
  if jsonb_array_length(v_lines) = 0 then return null; end if;
  select sum((x->>'dr')::numeric), sum((x->>'cr')::numeric) into v_dr, v_cr from jsonb_array_elements(v_lines) x;
  if v_dr <> v_cr then raise exception 'Internal: credit note % does not balance (Dr % / Cr %).', h.credit_note_number, v_dr, v_cr; end if;

  v_batch := mfin.fn_mfin_batch_for(h.organization_id, h.accounting_book_id, h.credit_date, v_module, h.created_by);
  insert into mfin.journal_entry (organization_id, accounting_book_id, accounting_period_id, posting_batch_id,
                                  journal_number, journal_date, source_module_code, source_document_type,
                                  source_document_id, description, transaction_currency_code, functional_currency_code,
                                  exchange_rate, status_code, posted_at, status, created_by, updated_by)
  values (h.organization_id, h.accounting_book_id, h.accounting_period_id, v_batch, 'JE-' || h.credit_note_number,
          h.credit_date, v_module, p_kind, p_id, v_desc, h.transaction_currency_code, h.functional_currency_code,
          h.exchange_rate, 'POSTED', now(), 'ACTIVE', h.created_by, h.created_by)
  returning id into v_je;
  insert into mfin.journal_entry_line (journal_entry_id, line_number, account_id, description, debit_amount, credit_amount,
                                       customer_id, vendor_id, project_id, status, created_by, updated_by)
  select v_je, row_number() over (order by (x->>'n')::int), (x->>'a')::uuid, coalesce(nullif(x->>'d', ''), v_desc),
         (x->>'dr')::numeric, (x->>'cr')::numeric, (x->>'c')::uuid, (x->>'v')::uuid, (x->>'p')::uuid,
         'ACTIVE', h.created_by, h.created_by
  from jsonb_array_elements(v_lines) x;

  if p_kind = 'AR_CREDIT_NOTE' then
    update mfin.ar_credit_note set posted_journal_entry_id = v_je, status_code = 'POSTED', updated_at = now() where id = p_id;
  else
    update mfin.ap_credit_note set posted_journal_entry_id = v_je, status_code = 'POSTED', updated_at = now() where id = p_id;
  end if;
  return v_je;
end $$;

create or replace function mfin.fn_mfin_post_credit_note_on_commit()
returns trigger
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
begin
  perform mfin.fn_mfin_post_credit_note(tg_argv[0], new.id);
  return null;
end $$;

drop trigger if exists trg_mfin_post_ar_credit_note on mfin.ar_credit_note;
create constraint trigger trg_mfin_post_ar_credit_note after insert on mfin.ar_credit_note
  deferrable initially deferred for each row execute function mfin.fn_mfin_post_credit_note_on_commit('AR_CREDIT_NOTE');
drop trigger if exists trg_mfin_post_ap_credit_note on mfin.ap_credit_note;
create constraint trigger trg_mfin_post_ap_credit_note after insert on mfin.ap_credit_note
  deferrable initially deferred for each row execute function mfin.fn_mfin_post_credit_note_on_commit('AP_CREDIT_NOTE');

-- AR credit note against ONE invoice, up to its outstanding balance.
-- Lines: {description, amount, taxAmount?, revenueAccountId?, projectId?}; account and
-- project default to the invoice's first line.
create or replace function mfin.fn_mfin_create_ar_credit_note(p_header jsonb, p_lines jsonb)
returns uuid
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_actor uuid := auth.uid(); i mfin.ar_invoice%rowtype; v_date date; v_reason text;
  v_period uuid; v_fy uuid; v_number text; v_id uuid; v_line jsonb; v_n int := 0;
  v_amount numeric; v_tax numeric; v_acct uuid; v_proj uuid; v_desc text; v_sub numeric; v_tax_total numeric;
  v_def_acct uuid; v_def_proj uuid; v_outstanding numeric;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_header, array['arInvoiceId','creditDate','reason'], 'The credit note');
  v_org := mfin.fn_mfin_write_org('MFIN_MI_INVOICE', 'CREATE');
  v_date := coalesce(nullif(p_header->>'creditDate', '')::date, current_date);
  v_reason := nullif(btrim(coalesce(p_header->>'reason', '')), '');
  if v_reason is null then raise exception 'A reason is required for a credit note.' using errcode = 'null_value_not_allowed'; end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'A credit note needs at least one line.' using errcode = 'invalid_parameter_value';
  end if;

  select * into i from mfin.ar_invoice where id = nullif(p_header->>'arInvoiceId', '')::uuid for update;
  if i.id is null or i.organization_id <> v_org then
    raise exception 'That invoice does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if i.status_code = 'VOID' or i.status <> 'ACTIVE' then
    raise exception 'Invoice % is void; it cannot be credited.', i.invoice_number using errcode = 'invalid_parameter_value';
  end if;
  if v_date < i.invoice_date then
    raise exception 'The credit date % is before the invoice date %.', v_date, i.invoice_date using errcode = 'invalid_parameter_value';
  end if;
  select l.revenue_account_id, l.project_id into v_def_acct, v_def_proj
  from mfin.ar_invoice_line l where l.ar_invoice_id = i.id order by l.line_number limit 1;

  v_period := mfin.fn_mfin_period_for_date(i.accounting_book_id, v_date);
  select ap.fiscal_year_id into v_fy from mfin.accounting_period ap where ap.id = v_period;
  v_number := mfin.fn_mfin_issue_document_number(v_org, i.legal_entity_id, 'AR_CREDIT_NOTE', v_fy);

  insert into mfin.ar_credit_note (organization_id, legal_entity_id, accounting_book_id, accounting_period_id, customer_id,
                                   ar_invoice_id, credit_note_number, credit_date, reason, transaction_currency_code,
                                   functional_currency_code, exchange_rate, status_code, status, created_by, updated_by)
  values (v_org, i.legal_entity_id, i.accounting_book_id, v_period, i.customer_id, i.id, v_number, v_date, v_reason,
          i.transaction_currency_code, i.functional_currency_code, i.exchange_rate, 'DRAFT', 'ACTIVE', v_actor, v_actor)
  returning id into v_id;

  for v_line in select * from jsonb_array_elements(p_lines) loop
    perform mfin.fn_mfin_assert_payload_keys(v_line, array['description','amount','taxAmount','revenueAccountId','projectId'], 'A credit note line');
    v_n := v_n + 1;
    v_desc := nullif(btrim(coalesce(v_line->>'description', '')), '');
    v_amount := coalesce(nullif(v_line->>'amount', '')::numeric, 0);
    v_tax := coalesce(nullif(v_line->>'taxAmount', '')::numeric, 0);
    v_acct := coalesce(nullif(v_line->>'revenueAccountId', '')::uuid, v_def_acct);
    v_proj := coalesce(nullif(v_line->>'projectId', '')::uuid, v_def_proj);
    if v_desc is null then raise exception 'Line % needs a description.', v_n; end if;
    if v_amount < 0 or v_tax < 0 or (v_amount = 0 and v_tax = 0) then
      raise exception 'Line % needs a positive amount.', v_n using errcode = 'invalid_parameter_value';
    end if;
    perform mfin.fn_mfin_assert_tenant_fk(v_org, 'account', v_acct);
    if v_proj is not null then perform mfin.fn_mfin_assert_tenant_fk(v_org, 'project', v_proj); end if;
    insert into mfin.ar_credit_note_line (ar_credit_note_id, line_number, description, amount, tax_amount,
                                          revenue_account_id, project_id, status, created_by, updated_by)
    values (v_id, v_n, v_desc, v_amount, v_tax, v_acct, v_proj, 'ACTIVE', v_actor, v_actor);
  end loop;

  select coalesce(sum(amount), 0), coalesce(sum(tax_amount), 0) into v_sub, v_tax_total
  from mfin.ar_credit_note_line where ar_credit_note_id = v_id;
  v_outstanding := i.total_txn_amount - i.paid_txn_amount - i.credited_txn_amount;
  if v_sub + v_tax_total > v_outstanding then
    raise exception 'The credit (%) is more than invoice % has outstanding (%). Remove payments applied to it first, or credit less.',
      v_sub + v_tax_total, i.invoice_number, v_outstanding using errcode = 'invalid_parameter_value';
  end if;
  update mfin.ar_credit_note
     set subtotal_txn_amount = v_sub, tax_txn_amount = v_tax_total, total_txn_amount = v_sub + v_tax_total,
         total_func_amount = round((v_sub + v_tax_total) * exchange_rate, 2)
   where id = v_id;
  perform mfin.fn_mfin_recompute_ar_invoice_settlement(i.id);
  return v_id;
end $$;

create or replace function mfin.fn_mfin_create_ap_credit_note(p_header jsonb, p_lines jsonb)
returns uuid
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_actor uuid := auth.uid(); i mfin.ap_invoice%rowtype; v_date date; v_reason text;
  v_period uuid; v_fy uuid; v_number text; v_id uuid; v_line jsonb; v_n int := 0;
  v_amount numeric; v_tax numeric; v_acct uuid; v_proj uuid; v_desc text; v_sub numeric; v_tax_total numeric;
  v_def_acct uuid; v_def_proj uuid; v_outstanding numeric;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_header, array['apInvoiceId','creditDate','reason','vendorCreditReference'], 'The vendor credit');
  v_org := mfin.fn_mfin_write_org('MFIN_MO_INVOICE', 'CREATE');
  v_date := coalesce(nullif(p_header->>'creditDate', '')::date, current_date);
  v_reason := nullif(btrim(coalesce(p_header->>'reason', '')), '');
  if v_reason is null then raise exception 'A reason is required for a vendor credit.' using errcode = 'null_value_not_allowed'; end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'A vendor credit needs at least one line.' using errcode = 'invalid_parameter_value';
  end if;

  select * into i from mfin.ap_invoice where id = nullif(p_header->>'apInvoiceId', '')::uuid for update;
  if i.id is null or i.organization_id <> v_org then
    raise exception 'That bill does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if i.status_code = 'VOID' or i.status <> 'ACTIVE' then
    raise exception 'Bill % is void; it cannot be credited.', i.internal_document_number using errcode = 'invalid_parameter_value';
  end if;
  if v_date < i.invoice_date then
    raise exception 'The credit date % is before the bill date %.', v_date, i.invoice_date using errcode = 'invalid_parameter_value';
  end if;
  select l.expense_or_asset_account_id, l.project_id into v_def_acct, v_def_proj
  from mfin.ap_invoice_line l where l.ap_invoice_id = i.id order by l.line_number limit 1;

  v_period := mfin.fn_mfin_period_for_date(i.accounting_book_id, v_date);
  select ap.fiscal_year_id into v_fy from mfin.accounting_period ap where ap.id = v_period;
  v_number := mfin.fn_mfin_issue_document_number(v_org, i.legal_entity_id, 'AP_CREDIT_NOTE', v_fy);

  insert into mfin.ap_credit_note (organization_id, legal_entity_id, accounting_book_id, accounting_period_id, vendor_id,
                                   ap_invoice_id, credit_note_number, vendor_credit_reference, credit_date, reason,
                                   transaction_currency_code, functional_currency_code, exchange_rate, status_code, status,
                                   created_by, updated_by)
  values (v_org, i.legal_entity_id, i.accounting_book_id, v_period, i.vendor_id, i.id, v_number,
          nullif(btrim(coalesce(p_header->>'vendorCreditReference', '')), ''), v_date, v_reason,
          i.transaction_currency_code, i.functional_currency_code, i.exchange_rate, 'DRAFT', 'ACTIVE', v_actor, v_actor)
  returning id into v_id;

  for v_line in select * from jsonb_array_elements(p_lines) loop
    perform mfin.fn_mfin_assert_payload_keys(v_line, array['description','amount','taxAmount','expenseOrAssetAccountId','projectId'], 'A vendor credit line');
    v_n := v_n + 1;
    v_desc := nullif(btrim(coalesce(v_line->>'description', '')), '');
    v_amount := coalesce(nullif(v_line->>'amount', '')::numeric, 0);
    v_tax := coalesce(nullif(v_line->>'taxAmount', '')::numeric, 0);
    v_acct := coalesce(nullif(v_line->>'expenseOrAssetAccountId', '')::uuid, v_def_acct);
    v_proj := coalesce(nullif(v_line->>'projectId', '')::uuid, v_def_proj);
    if v_desc is null then raise exception 'Line % needs a description.', v_n; end if;
    if v_amount < 0 or v_tax < 0 or (v_amount = 0 and v_tax = 0) then
      raise exception 'Line % needs a positive amount.', v_n using errcode = 'invalid_parameter_value';
    end if;
    perform mfin.fn_mfin_assert_tenant_fk(v_org, 'account', v_acct);
    if v_proj is not null then perform mfin.fn_mfin_assert_tenant_fk(v_org, 'project', v_proj); end if;
    insert into mfin.ap_credit_note_line (ap_credit_note_id, line_number, description, amount, tax_amount,
                                          expense_or_asset_account_id, project_id, status, created_by, updated_by)
    values (v_id, v_n, v_desc, v_amount, v_tax, v_acct, v_proj, 'ACTIVE', v_actor, v_actor);
  end loop;

  select coalesce(sum(amount), 0), coalesce(sum(tax_amount), 0) into v_sub, v_tax_total
  from mfin.ap_credit_note_line where ap_credit_note_id = v_id;
  v_outstanding := i.total_txn_amount - i.paid_txn_amount - i.credited_txn_amount;
  if v_sub + v_tax_total > v_outstanding then
    raise exception 'The credit (%) is more than bill % has outstanding (%). Remove payments applied to it first, or credit less.',
      v_sub + v_tax_total, i.internal_document_number, v_outstanding using errcode = 'invalid_parameter_value';
  end if;
  update mfin.ap_credit_note
     set subtotal_txn_amount = v_sub, tax_txn_amount = v_tax_total, total_txn_amount = v_sub + v_tax_total,
         total_func_amount = round((v_sub + v_tax_total) * exchange_rate, 2)
   where id = v_id;
  perform mfin.fn_mfin_recompute_ap_invoice_settlement(i.id);
  return v_id;
end $$;

create or replace function mfin.fn_mfin_void_credit_note(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_kind text; v_id uuid; v_date date; v_reason text; v_org bigint; h record; v_rev uuid; v_actor uuid := auth.uid();
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['kind','creditNoteId','voidDate','reason'], 'The void request');
  v_kind := upper(coalesce(p_payload->>'kind', ''));
  if v_kind not in ('AR','AP') then raise exception 'kind must be AR or AP.' using errcode = 'invalid_parameter_value'; end if;
  v_org := mfin.fn_mfin_write_org(case when v_kind = 'AR' then 'MFIN_MI_INVOICE' else 'MFIN_MO_INVOICE' end, 'UPDATE');
  v_id := nullif(p_payload->>'creditNoteId', '')::uuid;
  v_date := coalesce(nullif(p_payload->>'voidDate', '')::date, current_date);
  v_reason := nullif(btrim(coalesce(p_payload->>'reason', '')), '');
  if v_reason is null then raise exception 'A reason is required.' using errcode = 'null_value_not_allowed'; end if;

  if v_kind = 'AR' then
    select id, organization_id, status_code, credit_date, posted_journal_entry_id, ar_invoice_id inv, credit_note_number into h
    from mfin.ar_credit_note where id = v_id for update;
  else
    select id, organization_id, status_code, credit_date, posted_journal_entry_id, ap_invoice_id inv, credit_note_number into h
    from mfin.ap_credit_note where id = v_id for update;
  end if;
  if h.id is null or h.organization_id <> v_org then
    raise exception 'That credit note does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if h.status_code = 'VOID' then raise exception 'Credit note % is already void.', h.credit_note_number; end if;
  if v_date < h.credit_date then raise exception 'The void date is before the credit date.' using errcode = 'invalid_parameter_value'; end if;

  if h.posted_journal_entry_id is null then
    perform mfin.fn_mfin_post_credit_note(v_kind || '_CREDIT_NOTE', v_id);
    if v_kind = 'AR' then select posted_journal_entry_id into h.posted_journal_entry_id from mfin.ar_credit_note where id = v_id;
    else select posted_journal_entry_id into h.posted_journal_entry_id from mfin.ap_credit_note where id = v_id; end if;
  end if;
  if h.posted_journal_entry_id is not null then
    v_rev := mfin.fn_mfin_reverse_journal(h.posted_journal_entry_id, v_date, v_actor, v_reason);
  end if;

  if v_kind = 'AR' then
    update mfin.ar_credit_note set status_code = 'VOID', voided_at = now(), voided_by = v_actor, void_reason = v_reason,
           reversal_journal_entry_id = v_rev, updated_at = now(), updated_by = v_actor where id = v_id;
    perform mfin.fn_mfin_recompute_ar_invoice_settlement(h.inv);
  else
    update mfin.ap_credit_note set status_code = 'VOID', voided_at = now(), voided_by = v_actor, void_reason = v_reason,
           reversal_journal_entry_id = v_rev, updated_at = now(), updated_by = v_actor where id = v_id;
    perform mfin.fn_mfin_recompute_ap_invoice_settlement(h.inv);
  end if;
  return jsonb_build_object('creditNoteId', v_id, 'statusCode', 'VOID', 'reversalJournalEntryId', v_rev);
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 9 — READ ADJUSTMENTS: expenses exclude voided bills
-- ═══════════════════════════════════════════════════════════════════════════════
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
    where i.organization_id = v_org and i.status = 'ACTIVE' and i.status_code <> 'VOID'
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

-- fn_mfin_dashboard_summary as in 20260930232000, with voided receipts/payments left out of the cash-flow chart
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
                               where r.organization_id = v_org and r.accounting_book_id = v_book and r.status = 'ACTIVE' and r.status_code <> 'VOID'
                                 and date_trunc('month', r.receipt_date) = m.m), 0),
           'outflow', coalesce((select sum(p.functional_amount) from mfin.payment p
                                where p.organization_id = v_org and p.accounting_book_id = v_book and p.status = 'ACTIVE' and p.status_code <> 'VOID'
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

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 10 — ACLs AND POST-CONDITIONS
-- ═══════════════════════════════════════════════════════════════════════════════
do $acl$
declare v_sig text; v_role text;
begin
  foreach v_sig in array array['mfin.fn_mfin_period_for_date(uuid,date)', 'mfin.fn_mfin_batch_for(bigint,uuid,date,text,uuid)',
      'mfin.fn_mfin_reverse_journal(uuid,date,uuid,text)', 'mfin.fn_mfin_write_org(text,text)',
      'mfin.fn_mfin_guard_allocation()', 'mfin.fn_mfin_post_credit_note(text,uuid)', 'mfin.fn_mfin_post_credit_note_on_commit()',
      'mfin.fn_mfin_recompute_ar_invoice_settlement(uuid)', 'mfin.fn_mfin_recompute_ap_invoice_settlement(uuid)'] loop
    execute format('revoke all on function %s from public', v_sig);
    foreach v_role in array array['anon','authenticated'] loop
      if exists (select 1 from pg_roles where rolname = v_role) then execute format('revoke all on function %s from %I', v_sig, v_role); end if;
    end loop;
    if exists (select 1 from pg_roles where rolname = 'service_role') then execute format('grant execute on function %s to service_role', v_sig); end if;
  end loop;
  foreach v_sig in array array['mfin.fn_mfin_void_ar_invoice(jsonb)', 'mfin.fn_mfin_void_ap_invoice(jsonb)',
      'mfin.fn_mfin_void_receipt(jsonb)', 'mfin.fn_mfin_void_payment(jsonb)', 'mfin.fn_mfin_unallocate_receipt(jsonb)',
      'mfin.fn_mfin_unallocate_payment(jsonb)', 'mfin.fn_mfin_allocate_receipt_many(jsonb)', 'mfin.fn_mfin_allocate_payment_many(jsonb)',
      'mfin.fn_mfin_create_ar_credit_note(jsonb,jsonb)', 'mfin.fn_mfin_create_ap_credit_note(jsonb,jsonb)',
      'mfin.fn_mfin_void_credit_note(jsonb)', 'mfin.fn_mfin_list_expenses(jsonb)'] loop
    execute format('revoke all on function %s from public', v_sig);
    if exists (select 1 from pg_roles where rolname = 'anon') then execute format('revoke all on function %s from anon', v_sig); end if;
    foreach v_role in array array['authenticated','service_role'] loop
      if exists (select 1 from pg_roles where rolname = v_role) then execute format('grant execute on function %s to %I', v_sig, v_role); end if;
    end loop;
  end loop;
  execute 'revoke all on function mfin.fn_mfin_oob_document_type_spec() from public';
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant execute on function mfin.fn_mfin_oob_document_type_spec() to authenticated';
  end if;
end $acl$;

do $post$
declare v_bad text;
begin
  select string_agg(s, ', ') into v_bad from (values
    ('mfin.fn_mfin_void_ar_invoice(jsonb)'),('mfin.fn_mfin_void_ap_invoice(jsonb)'),('mfin.fn_mfin_void_receipt(jsonb)'),
    ('mfin.fn_mfin_void_payment(jsonb)'),('mfin.fn_mfin_unallocate_receipt(jsonb)'),('mfin.fn_mfin_unallocate_payment(jsonb)'),
    ('mfin.fn_mfin_allocate_receipt_many(jsonb)'),('mfin.fn_mfin_allocate_payment_many(jsonb)'),
    ('mfin.fn_mfin_create_ar_credit_note(jsonb,jsonb)'),('mfin.fn_mfin_create_ap_credit_note(jsonb,jsonb)'),
    ('mfin.fn_mfin_void_credit_note(jsonb)'),('mfin.fn_mfin_reverse_journal(uuid,date,uuid,text)')) v(s)
  where to_regprocedure(s) is null;
  if v_bad is not null then raise exception 'POST Q1 FAILED: missing %', v_bad; end if;

  if (select count(*) from pg_trigger where tgname in ('trg_mfin_post_ar_credit_note','trg_mfin_post_ap_credit_note')
        and tgdeferrable and tginitdeferred and tgenabled = 'O') <> 2 then
    raise exception 'POST Q2 FAILED: credit note posting triggers missing.';
  end if;
  if (select count(*) from pg_trigger where tgname in ('trg_mfin_guard_receipt_allocation','trg_mfin_guard_payment_allocation')
        and tgenabled = 'O') <> 2 then
    raise exception 'POST Q3 FAILED: allocation guards missing.';
  end if;
  if exists (select 1 from mfin.document_sequence ds where ds.document_type_code = 'AR_INVOICE'
             and not exists (select 1 from mfin.document_sequence x where x.fiscal_year_id = ds.fiscal_year_id
                             and x.legal_entity_id = ds.legal_entity_id and x.document_type_code = 'AR_CREDIT_NOTE')) then
    raise exception 'POST Q4 FAILED: a fiscal year has invoice numbering but no credit note numbering.';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated')
     and (has_function_privilege('authenticated', 'mfin.fn_mfin_reverse_journal(uuid,date,uuid,text)', 'EXECUTE')
          or has_function_privilege('authenticated', 'mfin.fn_mfin_post_credit_note(text,uuid)', 'EXECUTE')
          or has_table_privilege('authenticated', 'mfin.ar_credit_note', 'INSERT')) then
    raise exception 'POST Q5 FAILED: internals or tables writable by authenticated.';
  end if;
  -- invoices already recorded keep their figures: outstanding = total − paid − credited
  if exists (select 1 from mfin.ar_invoice where status_code <> 'VOID'
             and outstanding_txn_amount <> total_txn_amount - paid_txn_amount - credited_txn_amount) then
    raise exception 'POST Q6 FAILED: an AR invoice outstanding does not reconcile.';
  end if;
  raise notice 'POST-CONDITIONS PASSED.';
end $post$;

commit;
