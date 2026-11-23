CREATE OR REPLACE FUNCTION mfin.fn_mfin_post_document(p_kind text, p_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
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
    select i.organization_id, i.legal_entity_id, i.accounting_book_id, i.accounting_period_id, i.posting_date,
           i.invoice_number, i.created_by, i.transaction_currency_code, i.functional_currency_code,
           coalesce(i.exchange_rate, 1), i.status, i.posted_journal_entry_id, i.customer_id, i.project_id,
           c.receivable_account_id, c.customer_name
      into v_org, v_le, v_book, v_period, v_date, v_number, v_actor, v_txn_ccy, v_func_ccy, v_rate, v_status,
           v_posted, v_cust, v_proj, v_ctrl, v_party
    from mfin.ar_invoice i join mfin.customer c on c.id = i.customer_id
    where i.id = p_id for update of i;
    v_module := 'AR'; v_desc := 'Customer invoice ' || v_number || ' — ' || v_party;
  elsif p_kind = 'AP_INVOICE' then
    select i.organization_id, i.legal_entity_id, i.accounting_book_id, i.accounting_period_id, i.posting_date,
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
end $function$
