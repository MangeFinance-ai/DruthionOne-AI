-- Druthion One / MFin v2, migration F — edit an UNPAID vendor bill in place (same record, same id).
-- Forward-only. Rollback: supabase/rollbacks/20261109160000_mfin_ap_invoice_update_unpaid_rollback.sql
--
-- ⚠️ NOT APPLIED ANYWHERE. Written in the repository only. Independent of A to E (it touches no held-invoice object). One NEW function; nothing
--    that exists is replaced.
--
-- OWNER DECISION: a vendor bill that has NO payment applied can be edited and keeps its id; one with a payment applied cannot be edited at all.
-- fn_mfin_update_ap_invoice_unpaid(p_payload jsonb) -> jsonb. Payload keys: apInvoiceId, vendorId, invoiceDate, paymentTermId,
-- vendorInvoiceNumber, lines (same line keys as the create). Legal entity, accounting book, currency and the internal document number are NEVER
-- changed (not payload keys; an unknown key is refused).
--   · Authority: fn_mfin_write_org('MFIN_MO_INVOICE', 'UPDATE') (signed in, usable session, the caller's organization, UPDATE privilege) and the
--     bill must belong to that organization.
--   · REFUSED: a VOID bill; a bill with an ACTIVE payment allocation ("payments applied"); a bill with an active vendor credit; a date in a
--     period whose status_code is not OPEN (own direct lookup: it needs neither period-resolver name, GAPS G61); a vendor that is not ACTIVE
--     (only when the vendor changes); a changed payment term that is not ACTIVE.
--   · THE LEDGER. A bill is posted when it is created, so its journal already exists. The edit keeps the audit trail intact: the old journal is
--     REVERSED (fn_mfin_reverse_journal, dated the old journal's own date, so the reversal lands in the period it corrects), the lines are
--     replaced and the totals recomputed, and the bill is POSTED AGAIN through the same posting engine (fn_mfin_post_document). The ledger then
--     shows original, reversal and corrected journals; nothing is overwritten.
--   · ⚠️ JOURNAL NUMBERS ARE UNIQUE PER BOOK AND THE ENGINE DERIVES THEM FROM THE BILL NUMBER ('JE-' || number; the reversal adds '-REV').
--     Posting the corrected bill under the same number would collide with the first journal. So BEFORE the reversal the superseded journal is
--     renamed '<number>-v<k>' (k = how many journals this bill has had), which also gives its reversal a distinct '-v<k>-REV' number. The
--     corrected journal takes the plain 'JE-<number>'. (No trigger on journal_entry blocks a rename; supabase/probes/mfin_held_invoice_preflight.sql
--     reads the live triggers and constraints, P10-P21. UNVERIFIED until the dry-run is read.)
--   · posting_date: the live posting_date trigger makes it follow invoice_date while the bill is UNPOSTED. The old posting link is cleared first so
--     the trigger sees an unposted bill, exactly as at creation.
--   · All of it is ONE transaction: any refusal (closed period, missing account, a failed re-post) rolls back the reversal, the new lines and the
--     rename, and leaves the bill as it was.

begin;

do $pre$
begin
  if to_regprocedure('mfin.fn_mfin_post_document(text,uuid)') is null or to_regprocedure('mfin.fn_mfin_reverse_journal(uuid,date,uuid,text)') is null
     or to_regprocedure('mfin.fn_mfin_write_org(text,text)') is null or to_regprocedure('mfin.fn_mfin_recompute_ap_invoice_settlement(uuid)') is null then
    raise exception 'The posting engine / reversal / write-org / settlement helpers from 20260930231000 and 20260930233000 are not applied.';
  end if;
  if (select count(*) from information_schema.columns where table_schema = 'mfin' and (table_name, column_name) in (
        ('accounting_period','id'),('accounting_period','fiscal_year_id'),('accounting_period','period_number'),('accounting_period','period_name'),
        ('accounting_period','start_date'),('accounting_period','end_date'),('accounting_period','status'),('accounting_period','status_code'),
        ('fiscal_year','id'),('fiscal_year','fiscal_calendar_id'),('accounting_book','id'),('accounting_book','fiscal_calendar_id'))) <> 12 then
    raise exception 'mfin.accounting_period / fiscal_year / accounting_book do not have the columns the period lookup reads.';
  end if;
end $pre$;

create or replace function mfin.fn_mfin_update_ap_invoice_unpaid(p_payload jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_actor uuid := auth.uid(); v_id uuid; i mfin.ap_invoice%rowtype;
  v_vend uuid; v_vend_status text; v_term uuid; v_term_status text; v_term_code text; v_date date; v_number text;
  v_period uuid; v_pcode text; v_pname text;
  v_line jsonb; v_n int := 0; v_qty numeric; v_price numeric; v_tax numeric; v_desc text; v_proj uuid; v_acct uuid;
  v_sub numeric; v_tax_total numeric; v_total numeric; v_je uuid; v_rev uuid; v_old_je uuid; v_jdate date; v_k int; v_new_status text;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload,
    array['apInvoiceId','vendorId','invoiceDate','paymentTermId','vendorInvoiceNumber','lines'], 'The bill edit');
  v_org := mfin.fn_mfin_write_org('MFIN_MO_INVOICE', 'UPDATE');
  v_id := nullif(p_payload->>'apInvoiceId', '')::uuid;
  if v_id is null then raise exception 'A bill is required.' using errcode = 'null_value_not_allowed'; end if;

  select * into i from mfin.ap_invoice where id = v_id for update;
  if i.id is null or i.organization_id <> v_org then
    raise exception 'That bill does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if i.status_code = 'VOID' then
    raise exception 'Bill % is void and cannot be edited.', i.internal_document_number using errcode = 'object_not_in_prerequisite_state';
  end if;
  if exists (select 1 from mfin.payment_allocation a where a.ap_invoice_id = v_id and a.status = 'ACTIVE') then
    raise exception 'Bill % has a payment applied, so it cannot be edited.', i.internal_document_number using errcode = 'object_not_in_prerequisite_state';
  end if;
  if exists (select 1 from mfin.ap_credit_note c where c.ap_invoice_id = v_id and c.status = 'ACTIVE' and c.status_code <> 'VOID') then
    raise exception 'Bill % has vendor credits, so it cannot be edited. Void them first.', i.internal_document_number using errcode = 'object_not_in_prerequisite_state';
  end if;

  v_vend := nullif(p_payload->>'vendorId', '')::uuid;
  v_term := nullif(p_payload->>'paymentTermId', '')::uuid;
  v_date := nullif(p_payload->>'invoiceDate', '')::date;
  v_number := nullif(btrim(coalesce(p_payload->>'vendorInvoiceNumber', '')), '');
  if v_vend is null then raise exception 'A vendor is required.' using errcode = 'null_value_not_allowed'; end if;
  if v_term is null then raise exception 'A payment term is required.' using errcode = 'null_value_not_allowed'; end if;
  if v_date is null then raise exception 'An invoice date is required.' using errcode = 'null_value_not_allowed'; end if;
  if v_number is null then raise exception 'The vendor''s own invoice number is required.' using errcode = 'null_value_not_allowed'; end if;
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'vendor', v_vend);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'payment term', v_term);
  if v_vend is distinct from i.vendor_id then
    select v.status into v_vend_status from mfin.vendor v where v.id = v_vend;
    if v_vend_status is distinct from 'ACTIVE' then raise exception 'That vendor is inactive; activate it first.' using errcode = 'check_violation'; end if;
  end if;
  if v_term is distinct from i.payment_term_id then
    select t.term_code, t.status into v_term_code, v_term_status from mfin.payment_term t where t.id = v_term;
    if v_term_status is distinct from 'ACTIVE' then raise exception 'Payment term % is inactive.', coalesce(v_term_code, '') using errcode = 'check_violation'; end if;
  end if;

  -- The period of the bill's own book that contains the date, which must be OPEN (the same direct lookup as migration C's fn_mfin_open_period_for).
  select ap.id, ap.status_code, ap.period_name into v_period, v_pcode, v_pname
  from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
  join mfin.accounting_period ap on ap.fiscal_year_id = fy.id
  where ab.id = i.accounting_book_id and v_date between ap.start_date and ap.end_date and ap.status = 'ACTIVE'
  order by ap.period_number limit 1;
  if v_period is null then raise exception 'No accounting period covers %. Choose a date in an open period.', v_date using errcode = 'no_data_found'; end if;
  if v_pcode is distinct from 'OPEN' then
    raise exception 'The accounting period % is %. Choose a date in an open period.', v_pname,
      case v_pcode when 'FUTURE_OPEN' then 'not open yet' when 'SOFT_CLOSED' then 'soft closed' else lower(replace(coalesce(v_pcode, 'not open'), '_', ' ')) end
      using errcode = 'invalid_parameter_value';
  end if;

  if p_payload->'lines' is null or jsonb_typeof(p_payload->'lines') <> 'array' or jsonb_array_length(p_payload->'lines') = 0 then
    raise exception 'A bill needs at least one line.' using errcode = 'invalid_parameter_value';
  end if;

  -- 1. The old journal: renamed out of the way, then reversed in its own period.
  v_old_je := i.posted_journal_entry_id;
  if v_old_je is not null then
    select journal_date into v_jdate from mfin.journal_entry where id = v_old_je;
    select count(*) into v_k from mfin.journal_entry j where j.source_document_type = 'AP_INVOICE' and j.source_document_id = v_id and j.journal_number not like '%-REV';
    update mfin.journal_entry set journal_number = journal_number || '-v' || v_k where id = v_old_je;
    v_rev := mfin.fn_mfin_reverse_journal(v_old_je, v_jdate, v_actor, 'Bill edited');
    -- Unposted again, exactly as at creation: the posting_date trigger lets posting_date follow a changed invoice_date, and the engine will post it.
    update mfin.ap_invoice set posted_journal_entry_id = null, status_code = 'DRAFT' where id = v_id;
  end if;

  -- 2. The lines, validated as the create validates them, then replaced as a set.
  delete from mfin.ap_invoice_line where ap_invoice_id = v_id;
  for v_line in select * from jsonb_array_elements(p_payload->'lines') loop
    perform mfin.fn_mfin_assert_payload_keys(v_line, array['description','quantity','unitPrice','taxAmount','projectId','expenseOrAssetAccountId'], 'A bill line');
    v_n := v_n + 1;
    v_desc  := nullif(v_line->>'description', '');
    v_qty   := nullif(v_line->>'quantity', '')::numeric;
    v_price := nullif(v_line->>'unitPrice', '')::numeric;
    v_tax   := coalesce(nullif(v_line->>'taxAmount', '')::numeric, 0);
    v_proj  := nullif(v_line->>'projectId', '')::uuid;
    v_acct  := nullif(v_line->>'expenseOrAssetAccountId', '')::uuid;
    if v_desc is null then raise exception 'Line % needs a description.', v_n; end if;
    if v_qty is null then raise exception 'Line % needs a quantity (a flat fee is quantity 1).', v_n; end if;
    if v_price is null then raise exception 'Line % needs a unit price.', v_n; end if;
    perform mfin.fn_mfin_assert_tenant_fk(v_org, 'project', v_proj);
    perform mfin.fn_mfin_assert_tenant_fk(v_org, 'account', v_acct);
    insert into mfin.ap_invoice_line (
      ap_invoice_id, line_number, description, quantity, unit_price, line_amount, tax_amount, project_id, expense_or_asset_account_id,
      tax_category_id, tax_rate_id, line_purpose, status, created_at, created_by, updated_at, updated_by)
    values (v_id, v_n, v_desc, v_qty, v_price, v_qty * v_price, v_tax, v_proj, v_acct, null, null, null, 'ACTIVE', now(), v_actor, now(), v_actor);
  end loop;

  select coalesce(sum(l.line_amount), 0), coalesce(sum(l.tax_amount), 0) into v_sub, v_tax_total from mfin.ap_invoice_line l where l.ap_invoice_id = v_id;
  v_total := v_sub + v_tax_total;

  -- 3. The header. due_date is recalculated by the header guard (date + the term's days), as at creation.
  update mfin.ap_invoice
     set vendor_id = v_vend, vendor_invoice_number = v_number, payment_term_id = v_term, invoice_date = v_date, accounting_period_id = v_period,
         exchange_rate_date = v_date, subtotal_txn_amount = v_sub, tax_txn_amount = v_tax_total, total_txn_amount = v_total, total_func_amount = v_total,
         paid_txn_amount = 0, outstanding_txn_amount = v_total, updated_at = now(), updated_by = v_actor
   where id = v_id;

  -- 4. Posted again by the same engine (a zero bill posts nothing and stays a draft, as at creation).
  if v_total <> 0 then
    v_je := mfin.fn_mfin_post_document('AP_INVOICE', v_id);
    if v_je is null then raise exception 'Bill % has nothing to post.', i.internal_document_number using errcode = 'object_not_in_prerequisite_state'; end if;
  end if;
  perform mfin.fn_mfin_recompute_ap_invoice_settlement(v_id);
  select status_code into v_new_status from mfin.ap_invoice where id = v_id;

  return jsonb_build_object('apInvoiceId', v_id, 'documentNumber', i.internal_document_number, 'statusCode', v_new_status,
                            'totalTxnAmount', v_total, 'journalEntryId', v_je, 'reversalJournalEntryId', v_rev);
end $$;

revoke all on function mfin.fn_mfin_update_ap_invoice_unpaid(jsonb) from public, anon;
grant execute on function mfin.fn_mfin_update_ap_invoice_unpaid(jsonb) to authenticated;
comment on function mfin.fn_mfin_update_ap_invoice_unpaid(jsonb) is
  'MFin v2: edits an UNPAID vendor bill in place (same id): reverses the old journal, replaces the lines, posts the corrected journal. Refused with a payment or vendor credit applied, a void bill, or a period that is not OPEN.';

notify pgrst, 'reload schema';

commit;
