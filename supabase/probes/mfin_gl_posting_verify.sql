-- ═══════════════════════════════════════════════════════════════════════════════
-- VERIFY 20260930231000 — MFIN GL posting. Read-only. Expect no FAIL.
-- G08 and G09 (Sprint 7.5) report SKIPPED while mfin.ar_invoice.posting_hold does not exist (migration A not applied: nothing can be held, so there is
-- nothing to test), and must PASS from migration A on. G02 must stay PASS: the posting engine is not client-callable.
-- G10 (migration E) must PASS once E is applied: no client role (PUBLIC, anon, authenticated) can execute the repair function
-- fn_mfin_post_pending_for_organization, which would post a held invoice. SKIPPED when the function does not exist. Before E a FAIL here is information, not an error.
-- ═══════════════════════════════════════════════════════════════════════════════
with chk as (
  select 'G01 deferred posting triggers' c,
         (select count(*) from pg_trigger where tgname in ('trg_mfin_post_ar_invoice','trg_mfin_post_ap_invoice','trg_mfin_post_receipt','trg_mfin_post_payment')
            and tgenabled = 'O' and tgdeferrable and tginitdeferred) = 4 ok, 'ar_invoice / ap_invoice / receipt / payment' d
  union all
  select 'G02 engine not client-callable',
         not has_function_privilege('authenticated', 'mfin.fn_mfin_post_document(text,uuid)', 'EXECUTE'), ''
  union all
  select 'G03 no ACTIVE document left unposted',
         (select count(*) from mfin.ar_invoice where posted_journal_entry_id is null and status = 'ACTIVE' and total_txn_amount <> 0
            -- Sprint 7.5: a HELD invoice is deliberately unposted. Before migration A the column does not exist and nothing is held.
            and not coalesce((to_jsonb(ar_invoice)->>'posting_hold')::boolean, false))
       + (select count(*) from mfin.ap_invoice where posted_journal_entry_id is null and status = 'ACTIVE' and total_txn_amount <> 0)
       + (select count(*) from mfin.receipt where posted_journal_entry_id is null and status = 'ACTIVE')
       + (select count(*) from mfin.payment where posted_journal_entry_id is null and status = 'ACTIVE') = 0, ''
  union all
  select 'G04 every journal balances',
         not exists (select 1 from mfin.journal_entry je
                     where (select coalesce(sum(debit_amount - credit_amount), 0) from mfin.journal_entry_line l where l.journal_entry_id = je.id) <> 0),
         (select count(*) from mfin.journal_entry)::text || ' journal(s)'
  union all
  select 'G05 posted documents match their journal',
         not exists (select 1 from mfin.ar_invoice i join mfin.journal_entry je on je.id = i.posted_journal_entry_id
                     where (select sum(debit_amount) from mfin.journal_entry_line l where l.journal_entry_id = je.id) <> round(i.total_txn_amount * i.exchange_rate, 2)
                        or je.source_document_id <> i.id)
     and not exists (select 1 from mfin.receipt r join mfin.journal_entry je on je.id = r.posted_journal_entry_id
                     where (select sum(debit_amount) from mfin.journal_entry_line l where l.journal_entry_id = je.id) <> round(r.functional_amount, 2))
     and not exists (select 1 from mfin.payment p join mfin.journal_entry je on je.id = p.posted_journal_entry_id
                     where (select sum(debit_amount) from mfin.journal_entry_line l where l.journal_entry_id = je.id) <> round(p.functional_amount, 2)), ''
  union all
  select 'G06 journals stay inside their organization',
         not exists (select 1 from mfin.journal_entry je join mfin.accounting_book ab on ab.id = je.accounting_book_id
                     where ab.organization_id <> je.organization_id)
     and not exists (select 1 from mfin.journal_entry je join mfin.journal_entry_line l on l.journal_entry_id = je.id
                     join mfin.account a on a.id = l.account_id join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id
                     where c.organization_id <> je.organization_id), ''
  union all
  select 'G07 posted documents are status POSTED (or VOID once reversed)',
         not exists (select 1 from mfin.ar_invoice where posted_journal_entry_id is not null and status_code not in ('POSTED','VOID'))
     and not exists (select 1 from mfin.receipt where posted_journal_entry_id is not null and status_code not in ('POSTED','VOID')), ''
  union all
  -- Sprint 7.5 (migration A onwards). PASS with no held invoices, and before migration A (no posting_hold column: nothing is held).
  select 'G08 held invoices are DRAFT with no journal entry',
         case when not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'ar_invoice' and column_name = 'posting_hold')
              then null else not exists (select 1 from mfin.ar_invoice i where coalesce((to_jsonb(i)->>'posting_hold')::boolean, false)
                       -- A held invoice that was VOIDED keeps its flag; Void posts it and reverses it (existing path), so VOID is allowed.
                       and i.status_code <> 'VOID' and (i.posted_journal_entry_id is not null or i.status_code <> 'DRAFT')) end,
         (select count(*) from mfin.ar_invoice i where coalesce((to_jsonb(i)->>'posting_hold')::boolean, false) and i.status_code = 'DRAFT')::text || ' held invoice(s)'
  union all
  select 'G09 no held invoice has a receipt allocation',
         -- held = the flag AND still a DRAFT (the same definition the screens use). A flagged invoice that is no longer a DRAFT is G08's finding.
         case when not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'ar_invoice' and column_name = 'posting_hold')
              then null else not exists (select 1 from mfin.ar_invoice i join mfin.receipt_allocation a on a.ar_invoice_id = i.id and a.status = 'ACTIVE'
                     where coalesce((to_jsonb(i)->>'posting_hold')::boolean, false) and i.status_code = 'DRAFT') end,
         case when exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'ar_invoice' and column_name = 'posting_hold')
              then '' else 'SKIPPED: mfin.ar_invoice.posting_hold does not exist (migration A is not applied)' end
  union all
  -- Migration E. Every overload; PUBLIC is looked at through the ACL (a grant to PUBLIC reaches every role). NULL (SKIPPED) when there is no such function.
  select 'G10 repair function not client-callable',
         case when not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_post_pending_for_organization')
              then null
              else not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                               where n.nspname = 'mfin' and p.proname = 'fn_mfin_post_pending_for_organization'
                                 and (has_function_privilege('authenticated', p.oid, 'EXECUTE') or has_function_privilege('anon', p.oid, 'EXECUTE')
                                      or exists (select 1 from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where a.grantee = 0 and a.privilege_type = 'EXECUTE'))) end,
         'expected PASS after migration E; the session RPC fn_mfin_post_pending_documents() stays client-callable (KNOWN ISSUE, GAPS G43)')
select c as check_name, case when ok is null then 'SKIPPED' when ok then 'PASS' else 'FAIL' end as result, d as detail from chk order by c;
