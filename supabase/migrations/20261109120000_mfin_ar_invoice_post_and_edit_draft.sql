-- Druthion One / MFin v2 Sprint 7.5, migration C — the routine that posts a held invoice, and the functions to post and edit one.
-- Forward-only. Rollback: supabase/rollbacks/20261109120000_mfin_ar_invoice_post_and_edit_draft_rollback.sql
--
-- ⚠️ NOT APPLIED ANYWHERE. Written in the repository only. Needs A (posting_hold). APPLY ORDER IS A, C, D, B, then E (B is the
--    switch that makes invoices held; see its header). Four NEW functions. Nothing that exists is replaced.
--
-- OWNER RULE (final): an invoice created in the builder stays editable until its FIRST PAYMENT is recorded; recording the payment
-- posts it to the ledger and locks it (migration D). After that the only corrections are a credit note or a void.
--
-- fn_mfin_open_period_for(p_book uuid, p_date date) -> uuid. INTERNAL (no client role). The accounting period of the book's own fiscal
--   calendar that contains the date, REFUSED unless its status_code is OPEN, with a plain sentence. It is a DIRECT LOOKUP on purpose: this
--   sprint's functions must not depend on which name the live period resolver has (the repository calls it fn_mfin_period_for_date, the
--   owner's read-only check found fn_mfin_rip_period_for_date and no fn_mfin_period_for_date: GAPS G61). Same rule as the resolver: the
--   period must belong to the book's calendar, cover the date and be an ACTIVE row; OPEN passes, everything else (SOFT_CLOSED, FUTURE_OPEN,
--   CLOSED, LOCKED) is refused. Used here by the edit and by migration B's held create.
--
-- fn_mfin_post_held_invoice(p_invoice_id uuid) -> uuid (the journal entry). INTERNAL: not executable by any client role (the same
--   ACL as the posting engine, so probe G02 stays true). The ONE routine that posts a held invoice: it locks the invoice, refuses
--   a VOID or an already posted one, clears posting_hold and posts through fn_mfin_post_document (the same engine the on-commit
--   trigger, Void and the repair function use). Posting errors (no control account, no 2120 tax account, closed period) are NOT
--   caught: they propagate with their own words and roll back the hold clearing, so a failed post leaves the invoice held.
--   Callers: fn_mfin_post_ar_invoice (below) and migration D's allocation trigger.
--
-- fn_mfin_post_ar_invoice(p_payload jsonb) -> jsonb. Payload keys: arInvoiceId, requestId (optional). The explicit, client-callable
--   entry to the routine above (no screen calls it any more: the owner removed Post now; a payment posts the invoice).
--   · Authority: the caller's organization and UPDATE on MFIN_MI_INVOICE (the AR invoice interface), via fn_mfin_write_org; the
--     invoice must belong to that organization.
--   · A new requestId on a posted invoice is refused; the SAME requestId returns the stored result (a retry is harmless).
--
-- fn_mfin_update_ar_invoice_draft(p_payload jsonb) -> jsonb. Payload keys: arInvoiceId, expectedVersion, lines, invoiceDate,
--   paymentTermId, servicePeriodStart, servicePeriodEnd. THERE IS NO dueDate KEY: the due date is CALCULATED by the server
--   (invoice date + the payment term's due days; trigger trg_mfin_ar_invoice_header_guard, 20260930239000: "the client value is
--   a preview only") on every update of invoice_date or payment_term_id, so a typed date would be silently thrown away. An
--   unknown key is REFUSED, not ignored (fn_mfin_assert_payload_keys): a client that sends dueDate is told so. To change the due
--   date, change the payment term or the invoice date.
--   · Requires UPDATE on MFIN_MI_INVOICE, a held invoice (posting_hold = true) with no journal entry, status DRAFT. A VOID invoice
--     (a held invoice that was voided is posted and reversed by the existing void, so it carries a journal entry): "Invoice % is
--     void and cannot be edited." A posted one: "This invoice has been posted and can no longer be edited." An unheld one: "This
--     invoice was not saved as a draft, so it cannot be edited here."
--   · Customer, legal entity, accounting book, currency and invoice number are NEVER changed: they are not payload keys.
--   · invoiceDate (optional): when it differs from the stored date the accounting period is DERIVED here from the invoice's own
--     book and the new date (fn_mfin_open_period_for: it refuses a date with no period, or a period whose status_code is not OPEN, in
--     plain words), and accounting_period_id moves to it IN THE SAME UPDATE as invoice_date (the live posting-period trigger refuses a
--     period that does not cover the posting date, so the two can never be written apart). posting_date is NOT written here: the live
--     posting_date trigger makes it follow invoice_date while the invoice is unposted, and the dry-run checks that it did. exchange_rate_date
--     follows. The client never sends a period. The number is NOT reissued: a date moved into another fiscal year keeps the number it
--     was given (GAPS G47).
--   · An edit that keeps the date is also refused while the invoice's own period is no longer OPEN (closed or soft-closed since it was
--     saved): the payment would be refused too. The remedy is the same as before: change the invoice date into an open period.
--   · Lines are replaced as a set (delete and re-insert, numbered 1..n), validated exactly as the create validates them. A held
--     invoice has never been posted, so no journal line or allocation refers to its lines. Totals are recomputed.
--   · expectedVersion (optional) is compared with row_version when that column exists (20261108120000). Service period keys are
--     written when those columns exist (20261108110000). Neither migration is required: the function reads the row as json and
--     uses dynamic SQL for those two columns, so it is valid with or without them. Sending a service period to a database that
--     has no such columns is refused in words, not ignored.

begin;

do $pre$
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'ar_invoice' and column_name = 'posting_hold') then
    raise exception 'Migration A (mfin.ar_invoice.posting_hold) must be applied first.';
  end if;
  if to_regprocedure('mfin.fn_mfin_post_document(text,uuid)') is null or to_regprocedure('mfin.fn_mfin_write_org(text,text)') is null then
    raise exception 'The posting engine / write-org helpers from 20260930231000 and 20260930233000 are not applied.';
  end if;
  -- The period lookup below reads these columns directly; refuse to install a helper that would fail at its first call.
  if (select count(*) from information_schema.columns where table_schema = 'mfin' and (table_name, column_name) in (
        ('accounting_period','id'),('accounting_period','fiscal_year_id'),('accounting_period','period_number'),('accounting_period','period_name'),
        ('accounting_period','start_date'),('accounting_period','end_date'),('accounting_period','status'),('accounting_period','status_code'),
        ('fiscal_year','id'),('fiscal_year','fiscal_calendar_id'),('accounting_book','id'),('accounting_book','fiscal_calendar_id'))) <> 12 then
    raise exception 'mfin.accounting_period / fiscal_year / accounting_book do not have the columns the period lookup reads (run supabase/probes/mfin_held_invoice_preflight.sql, P60).';
  end if;
end $pre$;

-- The period lookup: INTERNAL, no client role (see the ACL at the end).
create or replace function mfin.fn_mfin_open_period_for(p_book uuid, p_date date)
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
    raise exception 'No accounting period covers %. Choose a date in an open period.', p_date using errcode = 'no_data_found';
  end if;
  if v_code is distinct from 'OPEN' then
    raise exception 'The accounting period % is %. Choose a date in an open period.', v_name,
      case v_code when 'FUTURE_OPEN' then 'not open yet' when 'SOFT_CLOSED' then 'soft closed' else lower(replace(coalesce(v_code, 'not open'), '_', ' ')) end
      using errcode = 'invalid_parameter_value';
  end if;
  return v;
end $$;

-- The ONE routine that posts a held invoice. Internal: no client role may execute it (see the ACL at the end).
create or replace function mfin.fn_mfin_post_held_invoice(p_invoice_id uuid)
returns uuid
language plpgsql
volatile
security definer
set search_path = mfin, admin, pg_temp
as $$
declare i mfin.ar_invoice%rowtype; v_je uuid;
begin
  select * into i from mfin.ar_invoice where id = p_invoice_id for update;
  if i.id is null then
    raise exception 'That invoice does not exist.' using errcode = 'foreign_key_violation';
  end if;
  if i.status_code = 'VOID' then
    raise exception 'Invoice % is void and cannot be posted.', i.invoice_number using errcode = 'object_not_in_prerequisite_state';
  end if;
  if i.posted_journal_entry_id is not null then
    raise exception 'Invoice % is already posted.', i.invoice_number using errcode = 'object_not_in_prerequisite_state';
  end if;
  update mfin.ar_invoice set posting_hold = false, updated_at = now(), updated_by = coalesce(auth.uid(), updated_by) where id = p_invoice_id;
  v_je := mfin.fn_mfin_post_document('AR_INVOICE', p_invoice_id);
  if v_je is null then
    raise exception 'Invoice % has nothing to post (its total is zero or it is not active).', i.invoice_number
      using errcode = 'object_not_in_prerequisite_state';
  end if;
  return v_je;
end $$;

create or replace function mfin.fn_mfin_post_ar_invoice(p_payload jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_id uuid; v_key uuid; v_prev jsonb; v_je uuid; v_out jsonb; v_inv_org bigint; v_number text;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['arInvoiceId','requestId'], 'The post request');
  v_org := mfin.fn_mfin_write_org('MFIN_MI_INVOICE', 'UPDATE');
  v_id := nullif(p_payload->>'arInvoiceId', '')::uuid;
  if v_id is null then raise exception 'An invoice is required.' using errcode = 'null_value_not_allowed'; end if;

  v_key := mfin.fn_mfin_request_key(p_payload);
  if v_key is not null then
    v_prev := mfin.fn_mfin_request_claim('AR_INVOICE_POST', v_key);
    if v_prev is not null then return v_prev; end if;
  end if;

  select i.organization_id, i.invoice_number into v_inv_org, v_number from mfin.ar_invoice i where i.id = v_id;
  if v_inv_org is null or v_inv_org <> v_org then
    raise exception 'That invoice does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;

  v_je := mfin.fn_mfin_post_held_invoice(v_id);

  v_out := jsonb_build_object('arInvoiceId', v_id, 'invoiceNumber', v_number, 'statusCode', 'POSTED', 'journalEntryId', v_je);
  if v_key is not null then perform mfin.fn_mfin_request_complete('AR_INVOICE_POST', v_key, v_out); end if;
  return v_out;
end $$;

create or replace function mfin.fn_mfin_update_ar_invoice_draft(p_payload jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_actor uuid := auth.uid(); v_id uuid; i mfin.ar_invoice%rowtype; j jsonb;
  v_expected integer; v_version integer; v_term uuid; v_start date; v_end date; v_date date; v_new_date date; v_new_period uuid; v_pname text; v_pcode text; v_term_code text; v_term_status text;
  v_line jsonb; v_n int := 0; v_qty numeric; v_price numeric; v_tax numeric; v_desc text; v_proj uuid; v_acct uuid;
  v_sub numeric; v_tax_total numeric; v_total numeric; v_has_version boolean; v_has_period boolean;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload,
    array['arInvoiceId','expectedVersion','lines','invoiceDate','paymentTermId','servicePeriodStart','servicePeriodEnd'], 'The invoice edit');
  v_org := mfin.fn_mfin_write_org('MFIN_MI_INVOICE', 'UPDATE');
  v_id := nullif(p_payload->>'arInvoiceId', '')::uuid;
  if v_id is null then raise exception 'An invoice is required.' using errcode = 'null_value_not_allowed'; end if;

  select * into i from mfin.ar_invoice where id = v_id for update;
  if i.id is null or i.organization_id <> v_org then
    raise exception 'That invoice does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  -- VOID first: the existing void posts a never-posted invoice before it reverses it, so a voided held invoice carries a journal
  -- entry too, and "posted" would be the wrong word for it.
  if i.status_code = 'VOID' then
    raise exception 'Invoice % is void and cannot be edited.', i.invoice_number using errcode = 'object_not_in_prerequisite_state';
  end if;
  if i.posted_journal_entry_id is not null or i.status_code = 'POSTED' then
    raise exception 'This invoice has been posted and can no longer be edited.' using errcode = 'object_not_in_prerequisite_state';
  end if;
  if i.posting_hold is not true or i.status_code <> 'DRAFT' then
    raise exception 'This invoice was not saved as a draft, so it cannot be edited here.' using errcode = 'object_not_in_prerequisite_state';
  end if;
  if exists (select 1 from mfin.receipt_allocation a where a.ar_invoice_id = v_id and a.status = 'ACTIVE') then
    raise exception 'Invoice % has payments applied and cannot be edited.', i.invoice_number using errcode = 'object_not_in_prerequisite_state';
  end if;

  j := to_jsonb(i);
  v_has_version := j ? 'row_version';
  v_has_period  := j ? 'service_period_start' and j ? 'service_period_end';
  if v_has_version and p_payload ? 'expectedVersion' then
    v_expected := nullif(p_payload->>'expectedVersion', '')::integer;
    v_version  := (j->>'row_version')::integer;
    if v_expected is distinct from v_version then
      raise exception 'VERSION_CONFLICT: this invoice was changed by someone else (you had version %, it is now %). Reload it and try again.',
        coalesce(v_expected::text, 'none'), v_version using errcode = '40001';
    end if;
  end if;

  if p_payload ? 'paymentTermId' then
    v_term := nullif(p_payload->>'paymentTermId', '')::uuid;
    perform mfin.fn_mfin_assert_tenant_fk(v_org, 'payment term', v_term);
    if v_term is not null and v_term is distinct from i.payment_term_id then
      -- The header guard checks "ACTIVE" on INSERT only; a CHANGED term is checked here, as the create checks it. Keeping the
      -- invoice's own term (even one that has since been deactivated) is not a change and is not refused.
      select t.term_code, t.status into v_term_code, v_term_status from mfin.payment_term t where t.id = v_term;
      if v_term_status is distinct from 'ACTIVE' then
        raise exception 'Payment term % is inactive.', coalesce(v_term_code, '') using errcode = 'check_violation';
      end if;
    end if;
  end if;
  if p_payload ? 'invoiceDate' then
    v_date := nullif(p_payload->>'invoiceDate', '')::date;
    if v_date is null then raise exception 'An invoice date cannot be cleared.'; end if;
    if v_date is distinct from i.invoice_date then
      -- The period follows the date and is derived HERE, from the invoice's own book: the client never names one. A date in no period,
      -- or in a period whose status_code is not OPEN (soft-closed, not open yet, closed, locked), is refused in plain words.
      v_new_period := mfin.fn_mfin_open_period_for(i.accounting_book_id, v_date);
      v_new_date := v_date;
    end if;
  end if;
  if v_new_date is null then
    -- The date is not changing: the invoice's own period must still be open, or the first payment would be refused. (A date change was
    -- checked above against the period it moves to, which is the way out of a period that has closed.)
    select ap.period_name, ap.status_code into v_pname, v_pcode from mfin.accounting_period ap where ap.id = i.accounting_period_id;
    if v_pcode is distinct from 'OPEN' then
      raise exception 'The accounting period % is %. Choose an invoice date in an open period.', coalesce(v_pname, '(unknown)'),
        case v_pcode when 'FUTURE_OPEN' then 'not open yet' when 'SOFT_CLOSED' then 'soft closed' else lower(replace(coalesce(v_pcode, 'not found'), '_', ' ')) end
        using errcode = 'invalid_parameter_value';
    end if;
  end if;
  if p_payload ? 'servicePeriodStart' or p_payload ? 'servicePeriodEnd' then
    if not v_has_period then
      raise exception 'This database does not store a service period for an invoice yet.' using errcode = 'feature_not_supported';
    end if;
    v_start := nullif(p_payload->>'servicePeriodStart', '')::date;
    v_end   := nullif(p_payload->>'servicePeriodEnd', '')::date;
    if (v_start is null) <> (v_end is null) then
      raise exception 'A service period needs both a start and an end.' using errcode = 'invalid_parameter_value';
    end if;
    if v_start is not null and v_end < v_start then
      raise exception 'The service period ends before it starts.' using errcode = 'invalid_parameter_value';
    end if;
  end if;

  if p_payload->'lines' is null or jsonb_typeof(p_payload->'lines') <> 'array' or jsonb_array_length(p_payload->'lines') = 0 then
    raise exception 'An invoice needs at least one line.' using errcode = 'invalid_parameter_value';
  end if;

  -- The lines, validated as the create validates them, then replaced as a set.
  delete from mfin.ar_invoice_line where ar_invoice_id = v_id;
  for v_line in select * from jsonb_array_elements(p_payload->'lines') loop
    perform mfin.fn_mfin_assert_payload_keys(v_line, array[
      'description','quantity','unitPrice','taxAmount','projectId','revenueAccountId'], 'An invoice line');
    v_n := v_n + 1;
    v_desc  := nullif(v_line->>'description', '');
    v_qty   := nullif(v_line->>'quantity', '')::numeric;
    v_price := nullif(v_line->>'unitPrice', '')::numeric;
    v_tax   := coalesce(nullif(v_line->>'taxAmount', '')::numeric, 0);
    v_proj  := nullif(v_line->>'projectId', '')::uuid;
    v_acct  := nullif(v_line->>'revenueAccountId', '')::uuid;
    if v_desc is null then raise exception 'Line % needs a description.', v_n; end if;
    if v_qty is null then raise exception 'Line % needs a quantity (a flat fee is quantity 1).', v_n; end if;
    if v_price is null then raise exception 'Line % needs a unit price.', v_n; end if;
    perform mfin.fn_mfin_assert_tenant_fk(v_org, 'project', v_proj);
    perform mfin.fn_mfin_assert_tenant_fk(v_org, 'account', v_acct);
    insert into mfin.ar_invoice_line (
      ar_invoice_id, line_number, description, quantity, unit_price, line_amount, tax_amount, project_id, revenue_account_id,
      tax_category_id, tax_rate_id, status, created_at, created_by, updated_at, updated_by)
    values (v_id, v_n, v_desc, v_qty, v_price, v_qty * v_price, v_tax, v_proj, v_acct,
            null, null, 'ACTIVE', now(), v_actor, now(), v_actor);
  end loop;

  select coalesce(sum(l.line_amount), 0), coalesce(sum(l.tax_amount), 0) into v_sub, v_tax_total
  from mfin.ar_invoice_line l where l.ar_invoice_id = v_id;
  v_total := v_sub + v_tax_total;

  -- Totals and audit first: this statement names none of invoice_date / due_date / payment_term_id, so the header guard stays out.
  update mfin.ar_invoice
     set subtotal_txn_amount = v_sub, tax_txn_amount = v_tax_total, total_txn_amount = v_total, total_func_amount = v_total,
         paid_txn_amount = 0, outstanding_txn_amount = v_total,
         updated_at = now(), updated_by = v_actor
   where id = v_id;
  -- Only when the date or the term really changes: the header guard then recalculates due_date = invoice date + the term's due
  -- days (the server's rule for every invoice), and the date / period guards (when applied) check the new date.
  if v_new_date is not null or (v_term is not null and v_term is distinct from i.payment_term_id) then
    update mfin.ar_invoice
       set invoice_date = coalesce(v_new_date, invoice_date), payment_term_id = coalesce(v_term, payment_term_id),
           accounting_period_id = coalesce(v_new_period, accounting_period_id),
           exchange_rate_date = coalesce(v_new_date, exchange_rate_date)
     where id = v_id;
  end if;
  if v_has_period and (p_payload ? 'servicePeriodStart' or p_payload ? 'servicePeriodEnd') then
    execute 'update mfin.ar_invoice set service_period_start = $2, service_period_end = $3 where id = $1' using v_id, v_start, v_end;
  end if;
  if v_has_version then
    execute 'update mfin.ar_invoice set row_version = row_version + 1 where id = $1' using v_id;
  end if;

  return jsonb_build_object('arInvoiceId', v_id, 'invoiceNumber', i.invoice_number, 'statusCode', 'DRAFT',
                            'totalTxnAmount', v_total,
                            'rowVersion', case when v_has_version then (select (to_jsonb(x)->>'row_version')::integer from mfin.ar_invoice x where x.id = v_id) end);
end $$;

-- Internal: no client role. The owner of the function (and so every SECURITY DEFINER caller) can still run it.
revoke all on function mfin.fn_mfin_post_held_invoice(uuid) from public, anon, authenticated;
revoke all on function mfin.fn_mfin_open_period_for(uuid, date) from public, anon, authenticated;
revoke all on function mfin.fn_mfin_post_ar_invoice(jsonb) from public, anon;
grant execute on function mfin.fn_mfin_post_ar_invoice(jsonb) to authenticated;
revoke all on function mfin.fn_mfin_update_ar_invoice_draft(jsonb) from public, anon;
grant execute on function mfin.fn_mfin_update_ar_invoice_draft(jsonb) to authenticated;
comment on function mfin.fn_mfin_open_period_for(uuid, date) is
  'MFin v2 Sprint 7.5: INTERNAL. The period of the book''s calendar that contains the date; refused in plain words unless its status_code is OPEN. A direct lookup, not the live resolver (GAPS G61).';
comment on function mfin.fn_mfin_post_held_invoice(uuid) is
  'MFin v2 Sprint 7.5: INTERNAL. Posts a held customer invoice (clears posting_hold, then fn_mfin_post_document). Called by fn_mfin_post_ar_invoice and by the receipt-allocation trigger. Posting errors propagate unchanged.';
comment on function mfin.fn_mfin_post_ar_invoice(jsonb) is
  'MFin v2 Sprint 7.5: posts a held customer invoice now (fn_mfin_post_held_invoice). No screen calls it: recording the first payment posts the invoice.';
comment on function mfin.fn_mfin_update_ar_invoice_draft(jsonb) is
  'MFin v2 Sprint 7.5: edits lines, invoice date, service period, due date and terms of a HELD, never-posted customer invoice. Customer, legal entity, accounting book, currency and number are never changed.';

notify pgrst, 'reload schema';

commit;
