-- ═══════════════════════════════════════════════════════════════════════════════
-- VERIFY 20260930233000 — MFIN document lifecycle. Read-only. Expect no FAIL.
-- ═══════════════════════════════════════════════════════════════════════════════
with chk as (
  select 'L01 lifecycle RPCs present and client-callable' c,
         (select count(*) from unnest(array['mfin.fn_mfin_void_ar_invoice(jsonb)','mfin.fn_mfin_void_ap_invoice(jsonb)',
            'mfin.fn_mfin_void_receipt(jsonb)','mfin.fn_mfin_void_payment(jsonb)','mfin.fn_mfin_unallocate_receipt(jsonb)',
            'mfin.fn_mfin_unallocate_payment(jsonb)','mfin.fn_mfin_allocate_receipt_many(jsonb)','mfin.fn_mfin_allocate_payment_many(jsonb)',
            'mfin.fn_mfin_create_ar_credit_note(jsonb,jsonb)','mfin.fn_mfin_create_ap_credit_note(jsonb,jsonb)',
            'mfin.fn_mfin_void_credit_note(jsonb)']) s
          where to_regprocedure(s) is not null and has_function_privilege('authenticated', s, 'EXECUTE')
            and not has_function_privilege('anon', s, 'EXECUTE')) = 11 ok, '11 RPCs, authenticated only' d
  union all
  select 'L02 internals not client-callable',
         not has_function_privilege('authenticated', 'mfin.fn_mfin_reverse_journal(uuid,date,uuid,text)', 'EXECUTE')
     and not has_function_privilege('authenticated', 'mfin.fn_mfin_post_credit_note(text,uuid)', 'EXECUTE')
     and not has_function_privilege('authenticated', 'mfin.fn_mfin_recompute_ar_invoice_settlement(uuid)', 'EXECUTE')
     and not has_function_privilege('authenticated', 'mfin.fn_mfin_write_org(text,text)', 'EXECUTE'), ''
  union all
  select 'L03 credit note tables read-only to clients, RLS on',
         (select bool_and(c.relrowsecurity) from pg_class c where c.oid in ('mfin.ar_credit_note'::regclass, 'mfin.ar_credit_note_line'::regclass,
            'mfin.ap_credit_note'::regclass, 'mfin.ap_credit_note_line'::regclass))
     and not has_table_privilege('authenticated', 'mfin.ar_credit_note', 'INSERT,UPDATE,DELETE')
     and not has_table_privilege('authenticated', 'mfin.ap_credit_note', 'INSERT,UPDATE,DELETE')
     and not has_table_privilege('anon', 'mfin.ar_credit_note', 'SELECT'), ''
  union all
  select 'L04 triggers: credit note posting (deferred) + allocation guards',
         (select count(*) from pg_trigger where tgname in ('trg_mfin_post_ar_credit_note','trg_mfin_post_ap_credit_note')
            and tgenabled = 'O' and tgdeferrable and tginitdeferred) = 2
     and (select count(*) from pg_trigger where tgname in ('trg_mfin_guard_receipt_allocation','trg_mfin_guard_payment_allocation')
            and tgenabled = 'O') = 2, ''
  union all
  select 'L05 CN / VCN numbering for every fiscal year with invoices',
         not exists (select 1 from mfin.document_sequence ds where ds.document_type_code = 'AR_INVOICE'
                     and (select count(*) from mfin.document_sequence x where x.fiscal_year_id = ds.fiscal_year_id
                          and x.legal_entity_id = ds.legal_entity_id and x.document_type_code in ('AR_CREDIT_NOTE','AP_CREDIT_NOTE')) <> 2),
         (select count(*) from mfin.document_sequence where document_type_code in ('AR_CREDIT_NOTE','AP_CREDIT_NOTE'))::text || ' series'
  union all
  select 'L06 new tenants get 6 document types',
         (select count(*) from mfin.fn_mfin_oob_document_type_spec()) = 6, ''
  union all
  select 'L07 invoice balances reconcile (total − paid − credited)',
         not exists (select 1 from mfin.ar_invoice where outstanding_txn_amount
                       <> case when status_code = 'VOID' then 0 else total_txn_amount - paid_txn_amount - credited_txn_amount end)
     and not exists (select 1 from mfin.ap_invoice where outstanding_txn_amount
                       <> case when status_code = 'VOID' then 0 else total_txn_amount - paid_txn_amount - credited_txn_amount end), ''
  union all
  select 'L08 paid / credited match their rows',
         not exists (select 1 from mfin.ar_invoice i where i.paid_txn_amount <> coalesce((select sum(allocated_txn_amount) from mfin.receipt_allocation
                       where ar_invoice_id = i.id and status = 'ACTIVE'), 0)
                       or i.credited_txn_amount <> coalesce((select sum(total_txn_amount) from mfin.ar_credit_note
                       where ar_invoice_id = i.id and status = 'ACTIVE' and status_code <> 'VOID'), 0))
     and not exists (select 1 from mfin.ap_invoice i where i.paid_txn_amount <> coalesce((select sum(allocated_txn_amount) from mfin.payment_allocation
                       where ap_invoice_id = i.id and status = 'ACTIVE'), 0)
                       or i.credited_txn_amount <> coalesce((select sum(total_txn_amount) from mfin.ap_credit_note
                       where ap_invoice_id = i.id and status = 'ACTIVE' and status_code <> 'VOID'), 0)), ''
  union all
  select 'L09 voided documents: reversed, nothing applied',
         not exists (select 1 from mfin.ar_invoice where status_code = 'VOID' and (posted_journal_entry_id is not null and reversal_journal_entry_id is null or paid_txn_amount <> 0))
     and not exists (select 1 from mfin.ap_invoice where status_code = 'VOID' and (posted_journal_entry_id is not null and reversal_journal_entry_id is null or paid_txn_amount <> 0))
     and not exists (select 1 from mfin.receipt r where status_code = 'VOID' and (reversal_journal_entry_id is null
                       or exists (select 1 from mfin.receipt_allocation a where a.receipt_id = r.id and a.status = 'ACTIVE')))
     and not exists (select 1 from mfin.payment p where status_code = 'VOID' and (reversal_journal_entry_id is null
                       or exists (select 1 from mfin.payment_allocation a where a.payment_id = p.id and a.status = 'ACTIVE'))),
         (select count(*) from mfin.ar_invoice where status_code = 'VOID')::text || ' void invoice(s), '
         || (select count(*) from mfin.receipt where status_code = 'VOID')::text || ' void receipt(s)'
  union all
  select 'L10 credit notes posted and balanced',
         not exists (select 1 from mfin.ar_credit_note where status_code <> 'VOID' and posted_journal_entry_id is null and total_txn_amount <> 0)
     and not exists (select 1 from mfin.ap_credit_note where status_code <> 'VOID' and posted_journal_entry_id is null and total_txn_amount <> 0)
     and not exists (select 1 from mfin.journal_entry je where je.source_document_type in ('AR_CREDIT_NOTE','AP_CREDIT_NOTE')
                     and (select coalesce(sum(debit_amount - credit_amount), 0) from mfin.journal_entry_line l where l.journal_entry_id = je.id) <> 0),
         (select count(*) from mfin.ar_credit_note)::text || ' AR / ' || (select count(*) from mfin.ap_credit_note)::text || ' AP'
  union all
  select 'L11 no receipt or payment applied beyond its amount',
         not exists (select 1 from mfin.receipt r where (select coalesce(sum(allocated_txn_amount), 0) from mfin.receipt_allocation a
                       where a.receipt_id = r.id and a.status = 'ACTIVE') > r.transaction_amount)
     and not exists (select 1 from mfin.payment p where (select coalesce(sum(allocated_txn_amount), 0) from mfin.payment_allocation a
                       where a.payment_id = p.id and a.status = 'ACTIVE') > p.transaction_amount), ''
)
select c, case when ok then 'PASS' else 'FAIL' end, d from chk order by c;
