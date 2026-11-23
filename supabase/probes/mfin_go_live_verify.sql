-- ═══════════════════════════════════════════════════════════════════════════════
-- VERIFY 20260930236000 — period close, manual journals, opening balances.
-- Read-only. Expect no FAIL.
-- ═══════════════════════════════════════════════════════════════════════════════
with chk as (
  select 'P01 go-live RPCs present, authenticated only' c,
         (select count(*) from unnest(array['mfin.fn_mfin_close_period(jsonb)','mfin.fn_mfin_reopen_period(jsonb)',
            'mfin.fn_mfin_create_manual_journal(jsonb,jsonb)','mfin.fn_mfin_reverse_journal_entry(jsonb)',
            'mfin.fn_mfin_post_opening_balances(jsonb)','mfin.fn_mfin_opening_balance_status(jsonb)']) s
          where to_regprocedure(s) is not null and has_function_privilege('authenticated', s, 'EXECUTE')
            and not has_function_privilege('anon', s, 'EXECUTE')) = 6 ok, '' d
  union all
  select 'P02 guards: nothing posts into a closed period; status changes only by RPC',
         (select count(*) from pg_trigger where tgname in ('trg_mfin_guard_period_status','trg_mfin_guard_journal_period') and tgenabled = 'O') = 2, ''
  union all
  select 'P03 no journal sits in a closed period it was posted after',
         not exists (select 1 from mfin.journal_entry je join mfin.accounting_period ap on ap.id = je.accounting_period_id
                     where ap.status_code = 'CLOSED' and ap.closed_at is not null and je.created_at > ap.closed_at),
         (select count(*) from mfin.accounting_period where status_code = 'CLOSED')::text || ' closed period(s)'
  union all
  select 'P04 every journal balances (manual and opening included)',
         not exists (select 1 from mfin.journal_entry je
                     where (select coalesce(sum(debit_amount - credit_amount), 0) from mfin.journal_entry_line l where l.journal_entry_id = je.id) <> 0),
         (select count(*) from mfin.journal_entry where source_document_type in ('MANUAL_JOURNAL','OPENING_BALANCE'))::text || ' manual/opening journal(s)'
  union all
  select 'P05 no manual or opening journal touches a control account',
         not exists (select 1 from mfin.journal_entry je join mfin.journal_entry_line l on l.journal_entry_id = je.id
                     join mfin.account a on a.id = l.account_id
                     where je.source_document_type in ('MANUAL_JOURNAL','OPENING_BALANCE') and a.control_account
                       and je.journal_number not like '%-REV'), ''
  union all
  select 'P06 at most one live opening balance per book',
         not exists (select accounting_book_id from mfin.journal_entry where source_document_type = 'OPENING_BALANCE'
                     and reversal_journal_entry_id is null and journal_number not like '%-REV' group by 1 having count(*) > 1), ''
  union all
  select 'P07 routines still behind the licence check',
         not exists (select 1 from pg_proc where pronamespace = 'mfin'::regnamespace
                     and prosrc like '%admin.fn_has_interface_privilege_in_org(%' and proname not in ('fn_mfin_has_privilege','fn_mfin_privileged_orgs')), ''
  union all
  select 'P08 conversion status (3900 Opening Balance Equity per book; 0 = trial balance and open items agree)',
         true,
         (select string_agg(le.legal_entity_code || ':' || coalesce((select sum(l.credit_amount - l.debit_amount)::text
             from mfin.journal_entry_line l join mfin.account a on a.id = l.account_id
             join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id
             where c.legal_entity_id = le.id and a.account_code = '3900'), 'none'), ', ') from mfin.legal_entity le)
)
select c, case when ok then 'PASS' else 'FAIL' end, d from chk order by c;
