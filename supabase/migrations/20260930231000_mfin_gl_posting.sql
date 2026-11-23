-- ═══════════════════════════════════════════════════════════════════════════════
-- 20260930231000  —  MFIN GENERAL-LEDGER POSTING (invoices, receipts, payments)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- THE DEFECT
--   The four finance write RPCs store documents with status_code 'DRAFT' and
--   posted_journal_entry_id NULL, and nothing ever posts them. journal_entry,
--   journal_entry_line and posting_batch stay empty, so the ledger, the journal
--   screens and every GL-based report have nothing to show, however much
--   business a tenant records.
--
-- WHAT THIS MIGRATION DOES
--   mfin.fn_mfin_post_document(kind, id) builds one balanced journal entry per
--   document and links it back (posted_journal_entry_id, status_code 'POSTED'):
--
--     AR_INVOICE  Dr customer.receivable_account_id   (total)
--                 Cr each line's revenue account       (line amount, project, customer)
--                 Cr sales tax payable (2120)          (tax, when any)
--     AP_INVOICE  Dr each line's expense/asset account (line amount, project, vendor)
--                 Dr input tax recoverable (1300)      (tax, when any)
--                 Cr vendor.payable_account_id         (total)
--     AR_RECEIPT  Dr bank_or_cash_account_id / Cr customer.receivable_account_id
--     AP_PAYMENT  Dr vendor.payable_account_id / Cr bank_or_cash_account_id
--
--   Functional amounts = transaction amount × exchange_rate, rounded to cents;
--   the control-account side is the SUM of the other side, so every entry
--   balances by construction (and is asserted to before it is written).
--   Entries are grouped into one posting batch per book, day and module.
--
--   Posting is AUTOMATIC: a DEFERRABLE INITIALLY DEFERRED constraint trigger on
--   each document table posts the row at COMMIT, after the RPC has written the
--   lines and totals. The write RPCs themselves are NOT modified. A posting
--   failure fails the transaction — a document is never stored without its
--   entry. Allocations do not post (the receipt/payment already moved the
--   control account).
--
--   mfin.fn_mfin_post_pending_documents() posts anything left unposted in the
--   caller's organization (repair); the migration runs the same for every
--   organization (live has no documents today).
--
-- ⚠️ STATUS VOCABULARY. status_code moves DRAFT → POSTED when the entry exists.
--    The frontend derives Paid / Partially paid / Outstanding / Overdue from the
--    amounts first and shows 'draft' only for status_code = 'DRAFT', so a posted
--    unpaid invoice now reads Outstanding (or Overdue), which is what it is.
--
-- APPLY:    after 20260930230500, as postgres
-- ROLLBACK: supabase/rollbacks/20260930231000_mfin_gl_posting_rollback.sql
-- VERIFY:   supabase/probes/mfin_gl_posting_verify.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

do $pre$
declare v_bad text;
begin
  if current_user <> 'postgres' then
    raise exception 'PREFLIGHT P0 FAILED: apply as postgres, not %.', current_user;
  end if;
  if to_regprocedure('mfin.fn_mfin_provision_organization_defaults(bigint,uuid)') is null then
    raise exception 'PREFLIGHT P1 FAILED: 20260930230500_mfin_tenant_default_data has not been applied.';
  end if;

  select string_agg(c.t || '.' || c.c, ', ' order by c.t, c.c) into v_bad
  from (values
    ('journal_entry','organization_id'),('journal_entry','accounting_book_id'),('journal_entry','accounting_period_id'),
    ('journal_entry','posting_batch_id'),('journal_entry','journal_number'),('journal_entry','journal_date'),
    ('journal_entry','source_module_code'),('journal_entry','source_document_type'),('journal_entry','source_document_id'),
    ('journal_entry','description'),('journal_entry','transaction_currency_code'),('journal_entry','functional_currency_code'),
    ('journal_entry','exchange_rate'),('journal_entry','status_code'),('journal_entry','posted_at'),
    ('journal_entry_line','journal_entry_id'),('journal_entry_line','line_number'),('journal_entry_line','account_id'),
    ('journal_entry_line','description'),('journal_entry_line','debit_amount'),('journal_entry_line','credit_amount'),
    ('journal_entry_line','customer_id'),('journal_entry_line','vendor_id'),('journal_entry_line','project_id'),
    ('posting_batch','organization_id'),('posting_batch','accounting_book_id'),('posting_batch','batch_number'),
    ('posting_batch','batch_date'),('posting_batch','source_module_code'),('posting_batch','status_code'),
    ('posting_batch','posted_at'),('posting_batch','posted_by'),
    ('ar_invoice','posted_journal_entry_id'),('ap_invoice','posted_journal_entry_id'),
    ('receipt','posted_journal_entry_id'),('payment','posted_journal_entry_id'),
    ('ap_invoice','internal_document_number'),('ap_invoice_line','expense_or_asset_account_id'),
    ('ar_invoice_line','revenue_account_id'),('customer','receivable_account_id'),('vendor','payable_account_id'),
    ('receipt','bank_or_cash_account_id'),('payment','bank_or_cash_account_id'),
    ('receipt','accounting_book_id'),('payment','accounting_book_id')) as c(t, c)
  where not exists (select 1 from information_schema.columns ic
                    where ic.table_schema = 'mfin' and ic.table_name = c.t and ic.column_name = c.c);
  if v_bad is not null then
    raise exception 'PREFLIGHT P2 FAILED: column(s) missing in mfin: %', v_bad;
  end if;

  select string_agg(t.tgname, ', ') into v_bad
  from pg_trigger t where not t.tgisinternal
    and t.tgrelid in ('mfin.ar_invoice'::regclass, 'mfin.ap_invoice'::regclass, 'mfin.receipt'::regclass, 'mfin.payment'::regclass)
    and t.tgname not like 'trg_mfin_post_%';
  if v_bad is not null then
    raise notice 'PREFLIGHT NOTE: other triggers exist on the document tables: % (left as they are).', v_bad;
  end if;
  raise notice 'PREFLIGHT PASSED.';
end $pre$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 1 — THE POSTING ENGINE
-- ═══════════════════════════════════════════════════════════════════════════════

-- The account with a given code in the chart that owns p_sample_account_id;
-- otherwise any active account with that code in the legal entity's charts.
create or replace function mfin.fn_mfin_account_by_code(p_legal_entity_id uuid, p_sample_account_id uuid, p_code text)
returns uuid
language sql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
  select a.id
  from mfin.account a
  join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id
  where c.legal_entity_id = p_legal_entity_id and a.account_code = p_code and a.status = 'ACTIVE'
  order by (a.chart_of_accounts_id = (select s.chart_of_accounts_id from mfin.account s where s.id = p_sample_account_id)) desc,
           a.created_at, a.id
  limit 1
$$;

create or replace function mfin.fn_mfin_post_document(p_kind text, p_id uuid)
returns uuid
language plpgsql
volatile
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_le uuid; v_book uuid; v_period uuid; v_date date; v_number text; v_actor uuid;
  v_txn_ccy text; v_func_ccy text; v_rate numeric; v_status text; v_posted uuid; v_party text;
  v_module text; v_desc text; v_batch uuid; v_je uuid; v_ctrl uuid; v_bank uuid; v_tax_acct uuid;
  v_cust uuid; v_vend uuid; v_proj uuid; v_amount numeric; v_tax numeric; v_dr numeric; v_cr numeric;
  v_sample uuid; v_n int; v_lines jsonb;
begin
  if p_kind not in ('AR_INVOICE','AP_INVOICE','AR_RECEIPT','AP_PAYMENT') then
    raise exception 'Internal: unknown document kind %.', p_kind;
  end if;

  -- ── Load and lock the document ────────────────────────────────────────────
  if p_kind = 'AR_INVOICE' then
    select i.organization_id, i.legal_entity_id, i.accounting_book_id, i.accounting_period_id, i.invoice_date,
           i.invoice_number, i.created_by, i.transaction_currency_code, i.functional_currency_code,
           coalesce(i.exchange_rate, 1), i.status, i.posted_journal_entry_id, i.customer_id, i.project_id,
           c.receivable_account_id, c.customer_name
      into v_org, v_le, v_book, v_period, v_date, v_number, v_actor, v_txn_ccy, v_func_ccy, v_rate, v_status,
           v_posted, v_cust, v_proj, v_ctrl, v_party
    from mfin.ar_invoice i join mfin.customer c on c.id = i.customer_id
    where i.id = p_id for update of i;
    v_module := 'AR'; v_desc := 'Customer invoice ' || v_number || ' — ' || v_party;
  elsif p_kind = 'AP_INVOICE' then
    select i.organization_id, i.legal_entity_id, i.accounting_book_id, i.accounting_period_id, i.invoice_date,
           i.internal_document_number, i.created_by, i.transaction_currency_code, i.functional_currency_code,
           coalesce(i.exchange_rate, 1), i.status, i.posted_journal_entry_id, i.vendor_id, i.project_id,
           v.payable_account_id, v.vendor_name
      into v_org, v_le, v_book, v_period, v_date, v_number, v_actor, v_txn_ccy, v_func_ccy, v_rate, v_status,
           v_posted, v_vend, v_proj, v_ctrl, v_party
    from mfin.ap_invoice i join mfin.vendor v on v.id = i.vendor_id
    where i.id = p_id for update of i;
    v_module := 'AP'; v_desc := 'Vendor bill ' || v_number || ' — ' || v_party;
  elsif p_kind = 'AR_RECEIPT' then
    select r.organization_id, r.legal_entity_id, r.accounting_book_id, r.accounting_period_id, r.receipt_date,
           r.receipt_number, r.created_by, r.transaction_currency_code, r.functional_currency_code,
           coalesce(r.exchange_rate, 1), r.status, r.posted_journal_entry_id, r.customer_id,
           c.receivable_account_id, c.customer_name, r.bank_or_cash_account_id, r.functional_amount
      into v_org, v_le, v_book, v_period, v_date, v_number, v_actor, v_txn_ccy, v_func_ccy, v_rate, v_status,
           v_posted, v_cust, v_ctrl, v_party, v_bank, v_amount
    from mfin.receipt r join mfin.customer c on c.id = r.customer_id
    where r.id = p_id for update of r;
    v_module := 'AR'; v_desc := 'Customer receipt ' || v_number || ' — ' || v_party;
  else
    select p.organization_id, p.legal_entity_id, p.accounting_book_id, p.accounting_period_id, p.payment_date,
           p.payment_number, p.created_by, p.transaction_currency_code, p.functional_currency_code,
           coalesce(p.exchange_rate, 1), p.status, p.posted_journal_entry_id, p.vendor_id,
           v.payable_account_id, v.vendor_name, p.bank_or_cash_account_id, p.functional_amount
      into v_org, v_le, v_book, v_period, v_date, v_number, v_actor, v_txn_ccy, v_func_ccy, v_rate, v_status,
           v_posted, v_vend, v_ctrl, v_party, v_bank, v_amount
    from mfin.payment p join mfin.vendor v on v.id = p.vendor_id
    where p.id = p_id for update of p;
    v_module := 'AP'; v_desc := 'Vendor payment ' || v_number || ' — ' || v_party;
  end if;

  if v_org is null then return null; end if;                      -- vanished (rolled back sibling)
  if v_posted is not null then return v_posted; end if;           -- already posted: idempotent
  if coalesce(v_status, '') <> 'ACTIVE' then return null; end if; -- voided / inactive: never posted
  if v_ctrl is null then
    raise exception 'Cannot post % %: the % has no control account.', p_kind, v_number,
      case when v_cust is not null then 'customer' else 'vendor' end;
  end if;

  -- ── Build the lines (jsonb: no temp table, safe inside a commit-time trigger) ─
  -- each element: {n, a (account), d (description), dr, cr, c (customer), v (vendor), p (project)}
  if p_kind = 'AR_INVOICE' then
    select coalesce(jsonb_agg(jsonb_build_object('n', 100 + l.line_number, 'a', l.revenue_account_id, 'd', l.description,
                     'dr', 0, 'cr', round(l.line_amount * v_rate, 2), 'c', v_cust, 'v', null, 'p', l.project_id)
                     order by l.line_number), '[]'::jsonb)
      into v_lines
    from mfin.ar_invoice_line l where l.ar_invoice_id = p_id and l.status = 'ACTIVE' and l.line_amount <> 0;
    select coalesce(sum(round(l.tax_amount * v_rate, 2)), 0), min(l.revenue_account_id::text)::uuid into v_tax, v_sample
    from mfin.ar_invoice_line l where l.ar_invoice_id = p_id and l.status = 'ACTIVE';
    if v_tax <> 0 then
      v_tax_acct := mfin.fn_mfin_account_by_code(v_le, v_sample, '2120');
      if v_tax_acct is null then
        raise exception 'Cannot post customer invoice %: it carries tax but the chart has no Sales Tax Payable account (2120).', v_number;
      end if;
      v_lines := v_lines || jsonb_build_array(jsonb_build_object('n', 900, 'a', v_tax_acct, 'd', 'Sales tax on ' || v_number,
                   'dr', 0, 'cr', v_tax, 'c', v_cust, 'v', null, 'p', v_proj));
    end if;
    select coalesce(sum((x->>'cr')::numeric - (x->>'dr')::numeric), 0) into v_amount from jsonb_array_elements(v_lines) x;
    v_lines := jsonb_build_array(jsonb_build_object('n', 1, 'a', v_ctrl, 'd', v_desc, 'dr', greatest(v_amount, 0),
                 'cr', greatest(-v_amount, 0), 'c', v_cust, 'v', null, 'p', v_proj)) || v_lines;

  elsif p_kind = 'AP_INVOICE' then
    select coalesce(jsonb_agg(jsonb_build_object('n', 100 + l.line_number, 'a', l.expense_or_asset_account_id, 'd', l.description,
                     'dr', round(l.line_amount * v_rate, 2), 'cr', 0, 'c', null, 'v', v_vend, 'p', l.project_id)
                     order by l.line_number), '[]'::jsonb)
      into v_lines
    from mfin.ap_invoice_line l where l.ap_invoice_id = p_id and l.status = 'ACTIVE' and l.line_amount <> 0;
    select coalesce(sum(round(l.tax_amount * v_rate, 2)), 0), min(l.expense_or_asset_account_id::text)::uuid into v_tax, v_sample
    from mfin.ap_invoice_line l where l.ap_invoice_id = p_id and l.status = 'ACTIVE';
    if v_tax <> 0 then
      v_tax_acct := mfin.fn_mfin_account_by_code(v_le, v_sample, '1300');
      if v_tax_acct is null then
        raise exception 'Cannot post vendor bill %: it carries tax but the chart has no Input Tax Recoverable account (1300).', v_number;
      end if;
      v_lines := v_lines || jsonb_build_array(jsonb_build_object('n', 900, 'a', v_tax_acct, 'd', 'Input tax on ' || v_number,
                   'dr', v_tax, 'cr', 0, 'c', null, 'v', v_vend, 'p', v_proj));
    end if;
    select coalesce(sum((x->>'dr')::numeric - (x->>'cr')::numeric), 0) into v_amount from jsonb_array_elements(v_lines) x;
    v_lines := jsonb_build_array(jsonb_build_object('n', 1, 'a', v_ctrl, 'd', v_desc, 'dr', greatest(-v_amount, 0),
                 'cr', greatest(v_amount, 0), 'c', null, 'v', v_vend, 'p', v_proj)) || v_lines;

  elsif p_kind = 'AR_RECEIPT' then
    v_lines := jsonb_build_array(
      jsonb_build_object('n', 1, 'a', v_bank, 'd', v_desc, 'dr', round(v_amount, 2), 'cr', 0, 'c', v_cust, 'v', null, 'p', null),
      jsonb_build_object('n', 2, 'a', v_ctrl, 'd', v_desc, 'dr', 0, 'cr', round(v_amount, 2), 'c', v_cust, 'v', null, 'p', null));
  else
    v_lines := jsonb_build_array(
      jsonb_build_object('n', 1, 'a', v_ctrl, 'd', v_desc, 'dr', round(v_amount, 2), 'cr', 0, 'c', null, 'v', v_vend, 'p', null),
      jsonb_build_object('n', 2, 'a', v_bank, 'd', v_desc, 'dr', 0, 'cr', round(v_amount, 2), 'c', null, 'v', v_vend, 'p', null));
  end if;

  select coalesce(jsonb_agg(x order by (x->>'n')::int), '[]'::jsonb) into v_lines
  from jsonb_array_elements(v_lines) x
  where coalesce((x->>'dr')::numeric, 0) <> 0 or coalesce((x->>'cr')::numeric, 0) <> 0;
  select count(*), coalesce(sum((x->>'dr')::numeric), 0), coalesce(sum((x->>'cr')::numeric), 0)
    into v_n, v_dr, v_cr from jsonb_array_elements(v_lines) x;
  if v_n = 0 then
    return null;                                                  -- a zero document has nothing to post
  end if;
  if v_dr <> v_cr then
    raise exception 'Internal: journal for % % does not balance (Dr % / Cr %).', p_kind, v_number, v_dr, v_cr;
  end if;
  if exists (select 1 from jsonb_array_elements(v_lines) x where x->>'a' is null) then
    raise exception 'Cannot post % %: a line has no account.', p_kind, v_number;
  end if;

  -- ── Batch: one per book, day and module ───────────────────────────────────
  select pb.id into v_batch from mfin.posting_batch pb
  where pb.organization_id = v_org and pb.accounting_book_id = v_book and pb.batch_date = v_date
    and pb.source_module_code = v_module and pb.status = 'ACTIVE' and pb.status_code = 'POSTED'
  order by pb.created_at limit 1;
  if v_batch is null then
    insert into mfin.posting_batch (organization_id, accounting_book_id, batch_number, batch_date, source_module_code,
                                    status_code, posted_at, posted_by, status, created_by, updated_by)
    values (v_org, v_book, v_module || '-' || to_char(v_date, 'YYYYMMDD'), v_date, v_module,
            'POSTED', now(), v_actor, 'ACTIVE', v_actor, v_actor)
    returning id into v_batch;
  end if;

  -- ── The entry ─────────────────────────────────────────────────────────────
  insert into mfin.journal_entry (organization_id, accounting_book_id, accounting_period_id, posting_batch_id,
                                  journal_number, journal_date, source_module_code, source_document_type,
                                  source_document_id, description, transaction_currency_code, functional_currency_code,
                                  exchange_rate, status_code, posted_at, status, created_by, updated_by)
  values (v_org, v_book, v_period, v_batch, 'JE-' || v_number, v_date, v_module, p_kind, p_id, v_desc,
          v_txn_ccy, v_func_ccy, v_rate, 'POSTED', now(), 'ACTIVE', v_actor, v_actor)
  returning id into v_je;

  insert into mfin.journal_entry_line (journal_entry_id, line_number, account_id, description, debit_amount, credit_amount,
                                       customer_id, vendor_id, project_id, status, created_by, updated_by)
  select v_je, row_number() over (order by (x->>'n')::int), (x->>'a')::uuid, coalesce(nullif(x->>'d', ''), v_desc),
         coalesce((x->>'dr')::numeric, 0), coalesce((x->>'cr')::numeric, 0),
         (x->>'c')::uuid, (x->>'v')::uuid, (x->>'p')::uuid, 'ACTIVE', v_actor, v_actor
  from jsonb_array_elements(v_lines) x;

  -- ── Link the document ─────────────────────────────────────────────────────
  if p_kind = 'AR_INVOICE' then
    update mfin.ar_invoice set posted_journal_entry_id = v_je, status_code = 'POSTED', updated_at = now() where id = p_id;
  elsif p_kind = 'AP_INVOICE' then
    update mfin.ap_invoice set posted_journal_entry_id = v_je, status_code = 'POSTED', updated_at = now() where id = p_id;
  elsif p_kind = 'AR_RECEIPT' then
    update mfin.receipt set posted_journal_entry_id = v_je, status_code = 'POSTED', updated_at = now() where id = p_id;
  else
    update mfin.payment set posted_journal_entry_id = v_je, status_code = 'POSTED', updated_at = now() where id = p_id;
  end if;

  return v_je;
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 2 — AUTOMATIC POSTING AT COMMIT
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_post_on_commit()
returns trigger
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
begin
  -- ⚠️ NEW is the row as INSERTED. The RPC updates totals afterwards, so the
  --    engine re-reads the committed-to-be row by id instead of trusting NEW.
  perform mfin.fn_mfin_post_document(tg_argv[0], new.id);
  return null;
end $$;

drop trigger if exists trg_mfin_post_ar_invoice on mfin.ar_invoice;
create constraint trigger trg_mfin_post_ar_invoice after insert on mfin.ar_invoice
  deferrable initially deferred for each row execute function mfin.fn_mfin_post_on_commit('AR_INVOICE');
drop trigger if exists trg_mfin_post_ap_invoice on mfin.ap_invoice;
create constraint trigger trg_mfin_post_ap_invoice after insert on mfin.ap_invoice
  deferrable initially deferred for each row execute function mfin.fn_mfin_post_on_commit('AP_INVOICE');
drop trigger if exists trg_mfin_post_receipt on mfin.receipt;
create constraint trigger trg_mfin_post_receipt after insert on mfin.receipt
  deferrable initially deferred for each row execute function mfin.fn_mfin_post_on_commit('AR_RECEIPT');
drop trigger if exists trg_mfin_post_payment on mfin.payment;
create constraint trigger trg_mfin_post_payment after insert on mfin.payment
  deferrable initially deferred for each row execute function mfin.fn_mfin_post_on_commit('AP_PAYMENT');

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 3 — REPAIR: post whatever is unposted
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_post_pending_for_organization(p_organization_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare r record; v_n int := 0;
begin
  for r in
    select 'AR_INVOICE' k, id, invoice_date d, created_at from mfin.ar_invoice
      where organization_id = p_organization_id and posted_journal_entry_id is null and status = 'ACTIVE'
    union all
    select 'AP_INVOICE', id, invoice_date, created_at from mfin.ap_invoice
      where organization_id = p_organization_id and posted_journal_entry_id is null and status = 'ACTIVE'
    union all
    select 'AR_RECEIPT', id, receipt_date, created_at from mfin.receipt
      where organization_id = p_organization_id and posted_journal_entry_id is null and status = 'ACTIVE'
    union all
    select 'AP_PAYMENT', id, payment_date, created_at from mfin.payment
      where organization_id = p_organization_id and posted_journal_entry_id is null and status = 'ACTIVE'
    order by 3, 4
  loop
    if mfin.fn_mfin_post_document(r.k, r.id) is not null then v_n := v_n + 1; end if;
  end loop;
  return jsonb_build_object('organization_id', p_organization_id, 'documents_posted', v_n);
end $$;

create or replace function mfin.fn_mfin_post_pending_documents()
returns jsonb
language plpgsql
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
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_ACC_BATCH'], 'CREATE') then
    raise exception 'You do not have permission to post documents in this organization.' using errcode = '42501';
  end if;
  return mfin.fn_mfin_post_pending_for_organization(v_org);
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 4 — ACLs, BACKLOG, POST-CONDITIONS
-- ═══════════════════════════════════════════════════════════════════════════════
do $acl$
declare v_sig text; v_role text;
begin
  foreach v_sig in array array['mfin.fn_mfin_account_by_code(uuid,uuid,text)', 'mfin.fn_mfin_post_document(text,uuid)',
                               'mfin.fn_mfin_post_on_commit()', 'mfin.fn_mfin_post_pending_for_organization(bigint)'] loop
    execute format('revoke all on function %s from public', v_sig);
    foreach v_role in array array['anon','authenticated'] loop
      if exists (select 1 from pg_roles where rolname = v_role) then
        execute format('revoke all on function %s from %I', v_sig, v_role);
      end if;
    end loop;
    if exists (select 1 from pg_roles where rolname = 'service_role') then
      execute format('grant execute on function %s to service_role', v_sig);
    end if;
  end loop;
  execute 'revoke all on function mfin.fn_mfin_post_pending_documents() from public';
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function mfin.fn_mfin_post_pending_documents() from anon';
  end if;
  foreach v_role in array array['authenticated','service_role'] loop
    if exists (select 1 from pg_roles where rolname = v_role) then
      execute format('grant execute on function mfin.fn_mfin_post_pending_documents() to %I', v_role);
    end if;
  end loop;
end $acl$;

do $backlog$
declare v_org bigint; v_res jsonb; v_total int := 0;
begin
  for v_org in
    select organization_id from (
      select organization_id from mfin.ar_invoice where posted_journal_entry_id is null and status = 'ACTIVE'
      union select organization_id from mfin.ap_invoice where posted_journal_entry_id is null and status = 'ACTIVE'
      union select organization_id from mfin.receipt where posted_journal_entry_id is null and status = 'ACTIVE'
      union select organization_id from mfin.payment where posted_journal_entry_id is null and status = 'ACTIVE') x
    order by 1
  loop
    v_res := mfin.fn_mfin_post_pending_for_organization(v_org);
    v_total := v_total + (v_res->>'documents_posted')::int;
  end loop;
  raise notice 'BACKLOG: % document(s) posted.', v_total;
end $backlog$;

do $post$
declare v_bad text;
begin
  select string_agg(x.t, ', ') into v_bad
  from (values ('mfin.ar_invoice','trg_mfin_post_ar_invoice'),('mfin.ap_invoice','trg_mfin_post_ap_invoice'),
               ('mfin.receipt','trg_mfin_post_receipt'),('mfin.payment','trg_mfin_post_payment')) as x(t, g)
  where not exists (select 1 from pg_trigger tr where tr.tgrelid = x.t::regclass and tr.tgname = x.g
                      and tr.tgenabled = 'O' and tr.tgdeferrable and tr.tginitdeferred);
  if v_bad is not null then raise exception 'POST Q1 FAILED: deferred posting trigger missing on %', v_bad; end if;

  select string_agg(je.journal_number, ', ') into v_bad
  from mfin.journal_entry je
  where (select coalesce(sum(debit_amount), 0) - coalesce(sum(credit_amount), 0)
         from mfin.journal_entry_line l where l.journal_entry_id = je.id) <> 0;
  if v_bad is not null then raise exception 'POST Q2 FAILED: unbalanced journal(s): %', v_bad; end if;

  if exists (select 1 from pg_roles where rolname = 'authenticated')
     and has_function_privilege('authenticated', 'mfin.fn_mfin_post_document(text,uuid)', 'EXECUTE') then
    raise exception 'POST Q3 FAILED: authenticated can call the internal posting engine.';
  end if;
  raise notice 'POST-CONDITIONS PASSED.';
end $post$;

commit;
