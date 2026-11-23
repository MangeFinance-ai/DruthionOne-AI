-- Read-only readiness check for the C8z fixture on Zappos (Test), organization 221.
-- One SELECT, one row per check: (n, check_item, value, verdict). Never errors on a
-- missing object: what is absent shows as MISSING. Writes nothing.
--
-- Corrected 2026-10-23 after the first live run: admin.app_user, admin.user_context and
-- admin.user_organization do not exist live, so nothing reads them; fiscal_calendar is
-- reached through legal_entity_id (it has no organization_id live); mfin.account has no
-- organization_id (it is reached through chart_of_accounts_id). Descriptive columns are
-- read through to_jsonb(row) ->> 'column', so a column missing live yields NULL rather
-- than an error; join keys are referenced directly.
--
-- verdict:  OK    ready for C8z
--           STOP  C8z must not be written/applied until this is resolved (see value)
--           NOTE  informational; does not block C8z
with
org as (select o.organization_id, to_jsonb(o) ->> 'organization_code' as code, (to_jsonb(o) ->> 'status')::boolean as status
        from admin.organization o where o.organization_id = 221),
le as (select l.id, to_jsonb(l) ->> 'legal_entity_code' as code, to_jsonb(l) ->> 'functional_currency_code' as ccy, to_jsonb(l) ->> 'status' as status
       from mfin.legal_entity l where l.organization_id = 221),
book as (select b.id, to_jsonb(b) ->> 'book_code' as code, to_jsonb(b) ->> 'book_type' as book_type, to_jsonb(b) ->> 'functional_currency_code' as ccy,
                b.legal_entity_id, to_jsonb(b) ->> 'status' as status
         from mfin.accounting_book b where b.organization_id = 221),
coa as (select c.id, to_jsonb(c) ->> 'coa_code' as code, c.legal_entity_id, to_jsonb(c) ->> 'status' as status
        from mfin.chart_of_accounts c where c.legal_entity_id in (select id from le)),
acct as (
  select a.account_code::text as code, a.id, to_jsonb(a) ->> 'account_name' as account_name,
         (to_jsonb(a) ->> 'reconciliation_required')::boolean as reconciliation_required,
         (to_jsonb(a) ->> 'control_account')::boolean as control_account,
         (to_jsonb(a) ->> 'allow_posting')::boolean as allow_posting, to_jsonb(a) ->> 'status' as status
  from mfin.account a join coa on coa.id = a.chart_of_accounts_id
  where a.account_code::text in ('1010', '1100', '2000', '3900')
),
per as (
  select to_jsonb(ap) ->> 'period_name' as period_name, ap.start_date, ap.end_date, to_jsonb(ap) ->> 'status_code' as status_code
  from mfin.accounting_period ap
  join mfin.fiscal_year fy on fy.id = ap.fiscal_year_id
  join mfin.fiscal_calendar fc on fc.id = fy.fiscal_calendar_id
  where fc.legal_entity_id in (select id from le)
),
riley as (select u.id from auth.users u where lower(u.email) = 'riley.testadmin@amazon.com'),
recon_iface as (select ai.interface_id from admin.application_interface ai where ai.interface_code = 'MFIN_ACC_BANK_RECON' and ai.status = true),
acct_row as (
  select x.code, x.n,
         (select format('id %s | %s | reconciliation_required=%s control_account=%s allow_posting=%s status=%s',
                        a.id, a.account_name, a.reconciliation_required, a.control_account, a.allow_posting, a.status)
            from acct a where a.code = x.code limit 1) as value,
         (select count(*) from acct a where a.code = x.code) as cnt,
         (select bool_and(a.reconciliation_required) from acct a where a.code = x.code) as rr,
         (select bool_and(a.control_account) from acct a where a.code = x.code) as ctl
  from (values ('1010', 50), ('1100', 60), ('2000', 70), ('3900', 80)) as x(code, n)
)
select n, check_item, value, verdict from (
  select 10 as n, 'organization 221' as check_item,
         coalesce((select format('%s, active=%s', code, status) from org), 'MISSING') as value,
         case when (select status from org) is true then 'OK' else 'STOP' end as verdict
  union all
  select 20, 'legal entity (id, currency)',
         coalesce((select string_agg(format('%s | %s | %s | status=%s', id, code, ccy, status), '; ') from le), 'MISSING'),
         case (select count(*) from le) when 1 then 'OK' when 0 then 'STOP' else 'STOP (more than one; C8z expects exactly one)' end
  union all
  select 30, 'accounting book (id, type, currency)',
         coalesce((select string_agg(format('%s | %s | %s | %s | status=%s', id, code, book_type, ccy, status), '; ') from book), 'MISSING'),
         case when (select count(*) from book where book_type = 'PRIMARY' and status = 'ACTIVE') <> 1 then 'STOP (need exactly one ACTIVE PRIMARY book)'
              when exists (select 1 from book b join le on le.id = b.legal_entity_id where b.book_type = 'PRIMARY' and b.ccy is distinct from le.ccy)
                then 'NOTE (book currency differs from the legal entity''s; the test bank account will use the book currency)'
              else 'OK' end
  union all
  select 40, 'chart of accounts',
         coalesce((select string_agg(format('%s | %s | status=%s', id, code, status), '; ') from coa), 'MISSING'),
         case when exists (select 1 from coa where status = 'ACTIVE') then 'OK'
              else 'STOP (no chart of accounts: run Getting Started for Zappos (Test) in the app first)' end
  union all
  select r.n, 'account ' || r.code ||
              case r.code when '1010' then ' (bank)' when '1100' then ' (receivables)' when '2000' then ' (payables)' else ' (opening balance equity)' end,
         coalesce(r.value, 'MISSING'),
         case
           when r.cnt = 0 and r.code = '3900' then 'NOTE (created automatically on the first opening-balance post; only needed later, for C11b)'
           when r.cnt = 0 then 'STOP (missing)'
           when r.cnt > 1 then 'STOP (more than one chart has this code)'
           when r.code = '1010' and r.rr is not true then 'STOP (exists but reconciliation_required = false; C8z will NOT change it: decide first)'
           when r.code = '1010' and r.ctl is true then 'STOP (is a control account; a bank account must not be)'
           else 'OK' end
  from acct_row r
  union all
  select 90, 'period Feb 2026',
         coalesce((select string_agg(format('%s %s..%s status_code=%s', period_name, start_date, end_date, status_code), '; ')
                   from per where date '2026-02-15' between start_date and end_date), 'MISSING (no period covers 2026-02-15)'),
         case when exists (select 1 from per where date '2026-02-15' between start_date and end_date and status_code = 'OPEN') then 'OK'
              else 'STOP for Feb 2026 dates (see the next row for an open month to use instead)' end
  union all
  select 95, 'OPEN periods (most recent 6)',
         coalesce((select string_agg(format('%s %s..%s', period_name, start_date, end_date), '; ' order by start_date desc)
                   from (select * from per where status_code = 'OPEN' order by start_date desc limit 6) p), 'NONE'),
         case when exists (select 1 from per where status_code = 'OPEN') then 'NOTE' else 'STOP (no OPEN period at all)' end
  union all
  select 100, 'existing bank accounts / TEST_FIXTURE journals',
         format('%s bank account(s), %s TEST_FIXTURE journal(s)',
                (select count(*) from mfin.bank_account where organization_id = 221),
                (select count(*) from mfin.journal_entry where organization_id = 221 and source_document_type = 'TEST_FIXTURE')),
         case when (select count(*) from mfin.bank_account where organization_id = 221) = 0
                   and (select count(*) from mfin.journal_entry where organization_id = 221 and source_document_type = 'TEST_FIXTURE') = 0
              then 'OK' else 'STOP (fixture data already present)' end
  union all
  select 110, 'riley.testadmin@amazon.com',
         coalesce((select format('auth id %s | roles in 221: %s (the active organization and app-user checks are made by the C11 TEST through the live functions)',
                     r.id,
                     coalesce((select string_agg(distinct ro.role_code::text, ',') from admin.user_role ur join admin.role ro on ro.role_id = ur.role_id
                               where ur.auth_user_id = r.id and ur.organization_id = 221 and ur.status), 'none'))
                   from riley r), 'MISSING (no auth user with that email)'),
         case when not exists (select 1 from riley) then 'STOP' else 'NOTE' end
  union all
  select 120, 'Riley assigned on MFIN_ACC_BANK_RECON in 221',
         coalesce((select string_agg(distinct ro.role_code::text, ',') from admin.user_role ur
                   join admin.role ro on ro.role_id = ur.role_id
                   where ur.auth_user_id = (select id from riley) and ur.organization_id = 221 and ur.status
                     and ur.interface_id = (select interface_id from recon_iface)), 'NOT ASSIGNED'),
         case when exists (select 1 from admin.user_role ur where ur.auth_user_id = (select id from riley) and ur.organization_id = 221
                           and ur.status and ur.interface_id = (select interface_id from recon_iface))
              then 'OK' else 'STOP for the C11 TEST only (assign Riley''s MFIN_ADMIN on Bank Reconciliation in Access Control)' end
) checks
order by n;
