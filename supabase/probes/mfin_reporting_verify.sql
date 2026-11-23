-- ═══════════════════════════════════════════════════════════════════════════════
-- VERIFY 20260930232000 — MFIN reporting / dashboard / ledger reads. Read-only.
-- ═══════════════════════════════════════════════════════════════════════════════
with fns(sig) as (values ('mfin.fn_mfin_run_report(text,jsonb)'),('mfin.fn_mfin_dashboard_summary(jsonb)'),
    ('mfin.fn_mfin_list_journal_entries(jsonb)'),('mfin.fn_mfin_get_journal_entry(uuid)'),('mfin.fn_mfin_list_posting_batches(jsonb)'),
    ('mfin.fn_mfin_get_posting_batch(uuid)'),('mfin.fn_mfin_general_ledger(jsonb)'),('mfin.fn_mfin_list_collections(jsonb)'),
    ('mfin.fn_mfin_collections_summary(jsonb)'),('mfin.fn_mfin_list_expenses(jsonb)')),
chk as (
  select 'R01 read RPCs present' c, (select count(*) from fns where to_regprocedure(sig) is null) = 0 ok, '10 entry points' d
  union all
  select 'R02 authenticated may execute, anon may not',
         not exists (select 1 from fns where to_regprocedure(sig) is not null
                     and (not has_function_privilege('authenticated', sig, 'EXECUTE') or has_function_privilege('anon', sig, 'EXECUTE'))), ''
  union all
  select 'R03 STABLE SECURITY DEFINER, gated by fn_mfin_read_org',
         not exists (select 1 from fns join pg_proc p on p.oid = to_regprocedure(fns.sig)
                     where not p.prosecdef or p.provolatile <> 's' or position('mfin.fn_mfin_read_org(' in pg_get_functiondef(p.oid)) = 0), ''
  union all
  select 'R04 helpers not client-callable',
         not has_function_privilege('authenticated', 'mfin.fn_mfin_gl_lines(uuid,date,date)', 'EXECUTE')
         and not has_function_privilege('authenticated', 'mfin.fn_mfin_read_org(text)', 'EXECUTE'), ''
  union all
  select 'R05 every book''s trial balance balances',
         not exists (select 1 from mfin.accounting_book ab
                     where (select coalesce(sum(l.debit_amount - l.credit_amount), 0) from mfin.journal_entry je
                            join mfin.journal_entry_line l on l.journal_entry_id = je.id
                            where je.accounting_book_id = ab.id and je.status = 'ACTIVE' and je.status_code = 'POSTED') <> 0),
         (select count(*) from mfin.accounting_book)::text || ' book(s)'
  union all
  select 'R06 report interfaces registered',
         (select count(*) from admin.application_interface where interface_code in ('MFIN_RPT_TB','MFIN_RPT_BS','MFIN_RPT_IS','MFIN_RPT_AR',
            'MFIN_RPT_AP','MFIN_RPT_MARGIN','MFIN_DASHBOARD','MFIN_ACC_JOURNAL','MFIN_ACC_BATCH','MFIN_ACC_LEDGER','MFIN_MI_COLLECTIONS','MFIN_MO_EXPENSE')
            and status) = 12, '')
select c as check_name, case when ok then 'PASS' else 'FAIL' end as result, d as detail from chk order by c;
