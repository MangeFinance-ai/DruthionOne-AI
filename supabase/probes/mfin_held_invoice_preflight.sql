-- ═══════════════════════════════════════════════════════════════════════════════
-- PREFLIGHT for the held-invoice migrations (20261109101000 to 130000). READ-ONLY: one SELECT, nothing is created, changed or locked.
-- Run it on the LIVE database before the dry-runs (docs/mfin-v2/MERGE-CHECKLIST.md, "Held invoices"). It answers what the repository cannot:
-- what the live database actually has. Paste the whole result table back. Every row is a FACT to read, not a pass/fail, except where the
-- expectation column says what the migrations and dry-runs ASSUME; a row that differs from its expectation is a finding, not an error.
-- ═══════════════════════════════════════════════════════════════════════════════
with fn as (
  select to_regprocedure('mfin.fn_mfin_post_on_commit()')                      as post_on_commit,
         to_regprocedure('mfin.fn_mfin_update_ar_invoice(uuid,jsonb)')         as update_ar_invoice,
         to_regprocedure('mfin.fn_mfin_post_document(text,uuid)')              as post_document,
         to_regprocedure('mfin.fn_mfin_run_recurring_invoice_proposals()')     as recurring_runner,
         to_regprocedure('mfin.fn_mfin_period_for_date(uuid,date)')            as period_for_date,
         to_regprocedure('mfin.fn_mfin_rip_period_for_date(uuid,date)')        as rip_period_for_date
), rows_ as (
  select 10 as ord, 'P01 admin.app_user is absent (UUID-native identity)' as check_name,
         coalesce(to_regclass('admin.app_user')::text, 'absent') as value, 'absent: the dry-runs read admin.user_organization, not app_user' as expectation
  union all
  select 11, 'P02 mfin.fn_mfin_is_active_app_user() is absent',
         coalesce(to_regprocedure('mfin.fn_mfin_is_active_app_user()')::text, 'absent'), 'absent (dropped by 20261007220000); present is harmless'
  union all
  select 12, 'P03 admin.fn_session_account_usable() exists',
         coalesce(to_regprocedure('admin.fn_session_account_usable()')::text, 'MISSING'), 'present: the new functions and the peek function rely on it'
  union all
  select 13, 'P04 admin.user_organization has the columns the dry-run reads',
         coalesce((select string_agg(column_name, ', ' order by column_name) from information_schema.columns
                   where table_schema = 'admin' and table_name = 'user_organization' and column_name in ('auth_user_id', 'organization_id', 'status', 'is_primary')), 'MISSING'),
         'auth_user_id, is_primary, organization_id, status'
  union all
  select 20, 'P05 fn_mfin_post_on_commit: md5 as stored / md5 without carriage returns',
         (select md5(prosrc) || ' / ' || md5(replace(prosrc, chr(13), '')) from pg_proc, fn where oid = fn.post_on_commit),
         'second value a417056f687655ae49e26d590be638ac; first value the same (LF) or abe939cc93a668c3afe514cc8aca4baf (CRLF). Migration B accepts both'
  union all
  select 21, 'P06 fn_mfin_post_on_commit already knows posting_hold?',
         (select (prosrc like '%posting_hold%')::text from pg_proc, fn where oid = fn.post_on_commit), 'false before migration B'
  union all
  select 22, 'P07 the posting engine is not client-callable (probe G02)',
         (not has_function_privilege('authenticated', 'mfin.fn_mfin_post_document(text,uuid)', 'EXECUTE'))::text, 'true'
  union all
  select 30, 'P08 mfin.ar_invoice.posted_journal_entry_id type',
         (select format_type(a.atttypid, a.atttypmod) from pg_attribute a where a.attrelid = 'mfin.ar_invoice'::regclass and a.attname = 'posted_journal_entry_id'), 'uuid'
  union all
  select 31, 'P09 mfin.ar_invoice has posting_hold / row_version / service_period_start already?',
         (select coalesce(string_agg(column_name, ', ' order by column_name), 'none of them') from information_schema.columns
          where table_schema = 'mfin' and table_name = 'ar_invoice' and column_name in ('posting_hold', 'row_version', 'service_period_start', 'service_period_end', 'posting_date')),
         'none before the migrations; posting_date present only if C14b-7a was applied'
  union all
  select 32, 'P10 row level security on the tables the new SQL touches (enabled / forced)',
         (select string_agg(c.relname || ' ' || c.relrowsecurity::text || '/' || c.relforcerowsecurity::text, '; ' order by c.relname) from pg_class c
          where c.oid in ('mfin.ar_invoice'::regclass, 'mfin.ar_invoice_line'::regclass, 'mfin.receipt_allocation'::regclass, 'mfin.ar_credit_note'::regclass, 'mfin.journal_entry'::regclass)),
         'forced = false everywhere (a FORCED policy would also bind the SECURITY DEFINER owner)'
  union all
  select 40 + t.n, 'P1' || t.n || ' triggers on mfin.' || t.name || ' (name, timing, events)',
         coalesce((select string_agg(tg.tgname || ' [' || case when tg.tgtype & 2 = 2 then 'before' when tg.tgtype & 64 = 64 then 'instead' else 'after' end
                     || ' ' || concat_ws('/', case when tg.tgtype & 4 = 4 then 'insert' end, case when tg.tgtype & 8 = 8 then 'delete' end, case when tg.tgtype & 16 = 16 then 'update' end)
                     || case when tg.tgdeferrable then ' deferrable' else '' end || ']', '; ' order by tg.tgname)
                   from pg_trigger tg where tg.tgrelid = ('mfin.' || t.name)::regclass and not tg.tgisinternal), 'none'),
         'read it against SPRINT75-MAP.md: the toy schema had only the guards copied from the repository'
  from (values (1, 'ar_invoice'), (2, 'ar_invoice_line'), (3, 'receipt_allocation'), (4, 'ar_credit_note'), (5, 'journal_entry'), (6, 'ap_invoice'), (7, 'ap_invoice_line')) as t(n, name)
  union all
  select 50, 'P20 constraints on mfin.ar_invoice_line',
         coalesce((select string_agg(c.conname || ' ' || pg_get_constraintdef(c.oid), '; ' order by c.conname) from pg_constraint c where c.conrelid = 'mfin.ar_invoice_line'::regclass), 'none'),
         'a unique (ar_invoice_id, line_number) is fine: the edit deletes every line, then inserts 1..n'
  union all
  select 51, 'P21 CHECK constraints on mfin.ar_invoice',
         coalesce((select string_agg(c.conname || ' ' || pg_get_constraintdef(c.oid), '; ' order by c.conname) from pg_constraint c where c.conrelid = 'mfin.ar_invoice'::regclass and c.contype = 'c'), 'none'),
         'nothing that forbids status DRAFT with posting_hold, or a changed invoice_date / accounting_period_id'
  union all
  select 60, 'P30 fn_mfin_update_ar_invoice (the Sprint 7.3 panel): declares v_posted bigint? calls the dropped app_user helper?',
         coalesce((select (prosrc like '%v_posted bigint%')::text || ' / ' || (prosrc like '%fn_mfin_is_active_app_user%')::text from pg_proc, fn where oid = fn.update_ar_invoice), 'null: the function does not exist'),
         'NULL / "does not exist" means this database has no Sprint 7.3 panel function: the capability probe (termsUpdate) hides the panel. true / true would mean it fails on every call (GAPS G50). The held-invoice edit does not use it'
  union all
  select 70, 'P40 the recurring runner exists; calls fn_mfin_rip_generate?; calls fn_mfin_create_ar_invoice?; names held / post / repair / allocation?',
         coalesce((select (d like '%fn_mfin_rip_generate%')::text || ' / ' || (d like '%fn_mfin_create_ar_invoice%')::text || ' / ' || (d like '%fn_mfin_create_ar_invoice_held%' or d like '%posting_hold%' or d like '%fn_mfin_post_ar_invoice%'
                    or d like '%fn_mfin_post_pending%' or d like '%receipt_allocation%')::text
                  from (select pg_get_functiondef(fn.recurring_runner) as d from fn where fn.recurring_runner is not null) x), 'function not found'),
         'true / false / false: it calls fn_mfin_rip_generate, which only writes recurring_invoice_proposal rows (it never creates or posts an invoice), and it never touches the held-invoice objects'
  union all
  select 71, 'P41 the recurring runner, first 1800 characters of its definition',
         coalesce((select left(pg_get_functiondef(fn.recurring_runner), 1800) from fn where fn.recurring_runner is not null), 'function not found'), 'read it: it must keep posting exactly as today'
  union all
  select 72, 'P42 period resolver functions: fn_mfin_period_for_date(uuid,date) / fn_mfin_rip_period_for_date(uuid,date)',
         coalesce(fn.period_for_date::text, 'absent') || ' / ' || coalesce(fn.rip_period_for_date::text, 'absent'), 'either may be absent: the held-invoice functions use their own lookup (fn_mfin_open_period_for) and need neither (GAPS G61)'
  from fn
  union all
  select 73, 'P43 accounting_period.status_code values in use',
         coalesce((select string_agg(status_code || ' ' || n, ', ' order by status_code) from (select status_code, count(*) n from mfin.accounting_period group by 1) q), 'none'),
         'OPEN, FUTURE_OPEN, SOFT_CLOSED (and CLOSED / LOCKED once a period is closed). Only OPEN accepts a held invoice'
  union all
  select 74, 'P44 columns the period lookup reads (12 expected)',
         (select count(*)::text from information_schema.columns where table_schema = 'mfin' and (table_name, column_name) in (
            ('accounting_period','id'),('accounting_period','fiscal_year_id'),('accounting_period','period_number'),('accounting_period','period_name'),
            ('accounting_period','start_date'),('accounting_period','end_date'),('accounting_period','status'),('accounting_period','status_code'),
            ('fiscal_year','id'),('fiscal_year','fiscal_calendar_id'),('accounting_book','id'),('accounting_book','fiscal_calendar_id'))), '12: migration C refuses to install with fewer'
  union all
  select 75, 'P45 the repair function fn_mfin_post_pending_for_organization: overloads, and who may execute (client roles)',
         coalesce((select string_agg(p.oid::regprocedure::text || ' authenticated=' || has_function_privilege('authenticated', p.oid, 'EXECUTE')::text
                     || ' anon=' || has_function_privilege('anon', p.oid, 'EXECUTE')::text, '; ')
                   from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_post_pending_for_organization'), 'function not found'),
         'authenticated=false anon=false already (20260930231000 revoked them); migration E makes sure, and records what it revoked'
  union all
  select 80, 'P50 who owns the posting engine and may it run as definer?',
         (select p.proowner::regrole::text || ' / security definer = ' || p.prosecdef::text from pg_proc p, fn where p.oid = fn.post_document), 'postgres / security definer = true'
)
select check_name, value, expectation from rows_ order by ord;
