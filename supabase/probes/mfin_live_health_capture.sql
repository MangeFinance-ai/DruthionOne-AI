-- ═══════════════════════════════════════════════════════════════════════════════
-- MFIN LIVE HEALTH CAPTURE — read-only. Run before and after the 2026-09-30 23xxxx
-- chain; paste the whole result back. Writes nothing.
-- One row per check: section | item | value
-- ═══════════════════════════════════════════════════════════════════════════════
with app as (select application_id from admin.application where application_code = 'MFIN'),
prov as (select admin.fn_provider_organization_id() id),
orgs as (
  select o.organization_id, o.organization_code, o.country_id, o.currency_code,
         exists (select 1 from admin.organization_application oa, app
                 where oa.organization_id = o.organization_id and oa.application_id = app.application_id and oa.status) raw_mfin,
         coalesce(admin.fn_effective_organization_application(o.organization_id, (select application_id from app)), false) eff_mfin
  from admin.organization o where o.status)
select * from (
  select 1 ord, 'routine' section, r.sig item,
         case when to_regprocedure(r.sig) is null then 'ABSENT' else 'present' end value
  from (values ('mfin.fn_mfin_create_ar_invoice(jsonb,jsonb)'),('mfin.fn_mfin_create_ap_invoice(jsonb,jsonb)'),
               ('mfin.fn_mfin_create_receipt(jsonb)'),('mfin.fn_mfin_create_payment(jsonb)'),
               ('mfin.fn_mfin_allocate_receipt(jsonb)'),('mfin.fn_mfin_allocate_payment(jsonb)'),
               ('mfin.fn_mfin_provision_organization_defaults(bigint,uuid)'),('mfin.fn_mfin_setup_organization()'),
               ('mfin.fn_mfin_setup_status()'),('mfin.fn_mfin_post_document(text,uuid)'),
               ('mfin.fn_mfin_run_report(text,jsonb)'),('mfin.fn_mfin_dashboard_summary(jsonb)'),
               ('mfin.fn_mfin_general_ledger(jsonb)'),('mfin.fn_mfin_list_journal_entries(jsonb)')) r(sig)
  union all
  select 2, 'trigger', t.tgrelid::regclass::text || '.' || t.tgname,
         case t.tgenabled when 'O' then 'enabled' when 'D' then 'DISABLED' else t.tgenabled::text end
         || case when t.tgdeferrable then ' deferred' else '' end
  from pg_trigger t where not t.tgisinternal and (t.tgname like 'trg_mfin_%')
  union all
  select 3, 'column', 'mfin.project.customer_id nullable', is_nullable
  from information_schema.columns where table_schema = 'mfin' and table_name = 'project' and column_name = 'customer_id'
  union all
  select 3, 'column', 'mfin.currency.currency_code', data_type || '(' || coalesce(character_maximum_length::text, '') || ')'
  from information_schema.columns where table_schema = 'mfin' and table_name = 'currency' and column_name = 'currency_code'
  union all
  select 4, 'currency', coalesce(string_agg(currency_code || ' ' || status, ', ' order by currency_code), '(none)'), count(*)::text
  from mfin.currency
  union all
  select 5, 'org ' || o.organization_id || ' ' || o.organization_code,
         'mfin raw/effective' || case when o.organization_id = (select id from prov) then ' (PROVIDER)' else '' end,
         o.raw_mfin || '/' || o.eff_mfin
         || ' · le=' || (select count(*) from mfin.legal_entity x where x.organization_id = o.organization_id)
         || ' book=' || (select count(*) from mfin.accounting_book x where x.organization_id = o.organization_id)
         || ' coa=' || (select count(*) from mfin.chart_of_accounts x where x.organization_id = o.organization_id)
         || ' acct=' || (select count(*) from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id where c.organization_id = o.organization_id)
         || ' fy=' || (select count(*) from mfin.fiscal_year fy join mfin.fiscal_calendar fc on fc.id = fy.fiscal_calendar_id where fc.organization_id = o.organization_id)
         || ' period_now=' || (select count(*) from mfin.accounting_period ap join mfin.fiscal_year fy on fy.id = ap.fiscal_year_id
                                 join mfin.fiscal_calendar fc on fc.id = fy.fiscal_calendar_id
                               where fc.organization_id = o.organization_id and current_date between ap.start_date and ap.end_date)
         || ' terms=' || (select count(*) from mfin.payment_term x where x.organization_id = o.organization_id)
         || ' seq=' || (select count(*) from mfin.document_sequence x where x.organization_id = o.organization_id)
         || ' proj=' || (select count(*) from mfin.project x where x.organization_id = o.organization_id)
         || ' cust=' || (select count(*) from mfin.customer x where x.organization_id = o.organization_id)
         || ' vend=' || (select count(*) from mfin.vendor x where x.organization_id = o.organization_id)
         || ' ar=' || (select count(*) from mfin.ar_invoice x where x.organization_id = o.organization_id)
         || ' ap=' || (select count(*) from mfin.ap_invoice x where x.organization_id = o.organization_id)
         || ' rcpt=' || (select count(*) from mfin.receipt x where x.organization_id = o.organization_id)
         || ' pmt=' || (select count(*) from mfin.payment x where x.organization_id = o.organization_id)
         || ' je=' || (select count(*) from mfin.journal_entry x where x.organization_id = o.organization_id)
         || ' codes=' || (select count(*) from admin.code_value x where x.organization_id = o.organization_id)
  from orgs o where o.raw_mfin or o.eff_mfin
     or exists (select 1 from mfin.legal_entity x where x.organization_id = o.organization_id)
  union all
  select 6, 'documents', 'unposted ACTIVE (ar/ap/rcpt/pmt)',
         (select count(*) from mfin.ar_invoice where posted_journal_entry_id is null and status = 'ACTIVE') || '/'
      || (select count(*) from mfin.ap_invoice where posted_journal_entry_id is null and status = 'ACTIVE') || '/'
      || (select count(*) from mfin.receipt where posted_journal_entry_id is null and status = 'ACTIVE') || '/'
      || (select count(*) from mfin.payment where posted_journal_entry_id is null and status = 'ACTIVE')
  union all
  select 7, 'interfaces', 'MFIN interface codes active',
         (select count(*) from admin.application_interface ai, app where ai.application_id = app.application_id and ai.status)::text
) x order by ord, section, item;
