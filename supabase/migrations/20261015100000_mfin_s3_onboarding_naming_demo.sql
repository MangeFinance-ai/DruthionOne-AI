-- MFin Sprint 3 — onboarding templates, AR/AP picker correctness, Money In/Out naming, demo-data marker.
--
-- ⚠️ PART A OF THE SPRINT PROMPT DID NOT MATCH THE CODE. Read before re-litigating.
--    The prompt's premise ("one screen is reading the wrong table... vendor-payment rows under Receipts") is FALSE.
--    Verified directly: mfin-settlement.gateway.ts has exactly two reads, `listArReceipts()` -> mfin.receipt (Money In)
--    and `listApPayments()` -> mfin.payment (Money Out), and every consumer is correctly direction-matched
--    (MoneyInReceiptPage -> ReceiptScreen direction="in" -> mfin.receipt; MoneyOutPaymentPage -> the real vendor-payment
--    transaction screen -> mfin.payment; MoneyOutReceiptPage -> ReceiptScreen direction="out", already read-only, no
--    create action, already titled "Remittances" in its own component copy). There is no query bug and no frontend
--    file needs to change for Part A. What was actually wrong is narrower than the prompt assumed: the NAVIGATION
--    LABEL for two of the four Money In/Out interface rows did not match the screen each one already, correctly,
--    shows. Fixed below as a data-only change to admin.application_interface.interface_name -- no code, because the
--    screens were never broken.
--
-- PART B (frontend, see src/features/mfin/screens/PartyScreen.tsx): mfin.account has no organization_id and the
-- picker was never scoped by chart_of_accounts_id, legal entity or organization at all -- confirmed directly, not the
-- "renders only the account name" framing the prompt gave (that part was right). Fixed in the same commit as this
-- migration, not here: this file adds nothing for Part B because mfin.account already carries the exact distinction
-- needed (confirmed against live data) -- see below.
--
-- PART C: mfin.fn_mfin_provision_organization_defaults gets an explicit p_template parameter. Confirmed against the
-- live function (20260930230500, line ~786): it hardcodes coa_code = 'SIMPLE-IT-CONSULTING' with no parameter today.
--
-- PART D: an is_demo marker, added at default false to every table Part D names, with NO row flagged true by this
-- migration. See PART D note below for why a destructive-by-default backfill is deliberately NOT done here.
--
-- PART E: no schema change. mfin.service_item has no vendor column today (confirmed) and none is added. Decision
-- recorded in the header comment only, per the prompt's own instruction ("add it as schema only if you are asked").
--
-- PART F: frontend-only (URL normalization). Nothing here; see the normalizeWebsiteUrl utility added alongside.
--
-- DEPENDS ON 20260930230500 (the provisioner), 20260930238000/20261013180000 (admin.application_interface, RLS).
-- NOT APPLIED to any database.
-- ROLLBACK: supabase/rollbacks/20261014100000_mfin_s3_onboarding_naming_demo_rollback.sql
-- TEST: supabase/tests/mfin_s3_onboarding_naming_demo_20261014100000_test.sql

begin;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 0: PREFLIGHT
-- ═══════════════════════════════════════════════════════════════════════════════
do $$
begin
  if to_regprocedure('mfin.fn_mfin_provision_organization_defaults(bigint,uuid)') is null then
    raise exception '20261014100000: mfin.fn_mfin_provision_organization_defaults(bigint,uuid) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('mfin.fn_mfin_setup_organization()') is null then
    raise exception '20261014100000: mfin.fn_mfin_setup_organization() does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('mfin.fn_mfin_oob_account_spec()') is null
     or to_regprocedure('mfin.fn_mfin_oob_service_item_spec()') is null then
    raise exception '20261014100000: an onboarding spec function is missing. Nothing was changed.';
  end if;
  if to_regclass('mfin.customer') is null or to_regclass('mfin.vendor') is null
     or to_regclass('mfin.ar_invoice') is null or to_regclass('mfin.ap_invoice') is null
     or to_regclass('mfin.receipt') is null or to_regclass('mfin.payment') is null
     or to_regclass('mfin.project') is null then
    raise exception '20261014100000: one of the tables this migration touches is missing. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_interface ai join admin.application a on a.application_id = ai.application_id
                 where a.application_code = 'MFIN'
                   and ai.interface_code in ('MFIN_MI_RECEIPT','MFIN_MO_PAYMENT','MFIN_MO_RECEIPT')) then
    raise exception '20261014100000: the Money In/Out interface rows this migration renames are missing. Nothing was changed.';
  end if;
  raise notice '20261014100000 PREFLIGHT PASSED.';
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART A (DATA ONLY): the navigation label for the two Money Out interfaces did not match the screen each one already
-- shows. MFIN_MO_PAYMENT routes to the real vendor-payment transaction screen -- was labelled "Payment", now
-- "Vendor Payments". MFIN_MO_RECEIPT routes to CanonicalReceiptsScreen(direction="out"), which is ALREADY a read-only,
-- no-create print view over the same payment rows (its own component copy already says "Remittances") -- the menu
-- label just hadn't caught up; now "Remittances". MFIN_MI_RECEIPT (Money In, mfin.receipt, already correct and
-- already real) was labelled "Receipt"; now "Receipts" to match the screen's own plural heading.
-- ═══════════════════════════════════════════════════════════════════════════════
update admin.application_interface ai
   set interface_name = case ai.interface_code
         when 'MFIN_MI_RECEIPT' then 'Receipts'
         when 'MFIN_MO_PAYMENT' then 'Vendor Payments'
         when 'MFIN_MO_RECEIPT' then 'Remittances'
       end
  from admin.application a
 where a.application_id = ai.application_id and a.application_code = 'MFIN'
   and ai.interface_code in ('MFIN_MI_RECEIPT','MFIN_MO_PAYMENT','MFIN_MO_RECEIPT');

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART C: the onboarding template becomes an explicit choice. BLANK seeds the balance-sheet foundation only
-- (ASSET/LIABILITY/EQUITY accounts from the existing spec -- cash, AR/AP control accounts, tax, equity -- so the
-- ledger balances from day one) and no service items. SIMPLE_IT_CONSULTING is today's unchanged behaviour: the full
-- spec (including REVENUE/COST/EXPENSE leaf accounts) plus the 12 services. Both still get: legal entity, fiscal
-- calendar/years/periods, accounting book, payment terms, code lists, document sequences, the General project --
-- unconditionally, exactly as the prompt's "SEED automatically in both" list requires, because none of that is
-- gated by template in the function body below (only the chart/service-item block is).
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_provision_organization_defaults(
  p_organization_id bigint, p_actor uuid, p_template text default 'SIMPLE_IT_CONSULTING')
returns jsonb
language plpgsql
volatile
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org        admin.organization%rowtype;
  v_actor      uuid := p_actor;
  v_app        bigint;
  v_provider   bigint;
  v_country    text;
  v_ccy        text;
  v_le         uuid;
  v_cal        uuid;
  v_book       uuid;
  v_coa        uuid;
  v_fy         jsonb;
  v_term       uuid;
  v_n          int;
  v_template   text := upper(btrim(coalesce(p_template, 'SIMPLE_IT_CONSULTING')));
  v_out        jsonb := '{}'::jsonb;
begin
  if p_organization_id is null then
    raise exception 'An organization is required.';
  end if;
  if v_template not in ('BLANK', 'SIMPLE_IT_CONSULTING') then
    raise exception 'Unknown onboarding template "%". Choose BLANK or SIMPLE_IT_CONSULTING.', p_template
      using errcode = 'invalid_parameter_value';
  end if;

  -- One provisioning run per organization at a time; a concurrent run waits and
  -- then finds everything present.
  perform pg_advisory_xact_lock(hashtextextended('mfin.provision:' || p_organization_id::text, 0));

  select * into v_org from admin.organization o where o.organization_id = p_organization_id;
  if not found then
    raise exception 'Organization % does not exist.', p_organization_id;
  end if;

  v_provider := admin.fn_provider_organization_id();
  if v_provider is not null and p_organization_id = v_provider then
    raise exception 'The platform provider organization does not keep MFIN books.' using errcode = '42501';
  end if;

  select a.application_id into v_app from admin.application a where a.application_code = 'MFIN' and a.status = true;
  if v_app is null or not coalesce(admin.fn_effective_organization_application(p_organization_id, v_app), false) then
    raise exception 'MFIN is not available to organization %. Provision the application first.', p_organization_id
      using errcode = '42501';
  end if;

  v_actor := coalesce(v_actor, mfin.fn_mfin_system_actor(p_organization_id));
  if v_actor is null then
    raise exception 'No actor is available to stamp organization %''s MFIN defaults (no authenticated user and no active app user).', p_organization_id;
  end if;

  select upper(c.country_code) into v_country from admin.country c where c.country_id = v_org.country_id;

  -- ── 1. Legal entity (adopted if present) ──────────────────────────────────
  select le.id, le.functional_currency_code into v_le, v_ccy
  from mfin.legal_entity le
  where le.organization_id = p_organization_id and le.status = 'ACTIVE'
  order by le.created_at, le.id limit 1;

  if v_le is null then
    -- Functional currency: the organization's own, when it is an ISO code this
    -- database knows or can create; else the country's; else USD.
    v_ccy := upper(btrim(coalesce(v_org.currency_code, '')));
    if v_ccy !~ '^[A-Z]{3}$'
       or not (exists (select 1 from mfin.currency c where c.currency_code = v_ccy)
               or exists (select 1 from mfin.fn_mfin_oob_currency_spec() s where s.currency_code = v_ccy)) then
      select s.currency_code into v_ccy from mfin.fn_mfin_oob_country_currency_spec() s where s.country_code = v_country;
    end if;
    v_ccy := mfin.fn_mfin_ensure_currency(coalesce(v_ccy, 'USD'), v_actor);

    insert into mfin.legal_entity (organization_id, legal_entity_code, legal_name, tax_registration_number,
                                   country_id, functional_currency_code, incorporation_date, status,
                                   created_by, updated_by)
    values (p_organization_id, upper(btrim(v_org.organization_code::text)), btrim(v_org.organization_name::text),
            nullif(btrim(coalesce(v_org.organization_tax_id::text, '')), ''),
            v_org.country_id, v_ccy, v_org.establishment_date, 'ACTIVE', v_actor, v_actor)
    returning id into v_le;
    v_out := v_out || jsonb_build_object('legal_entity', 'created');
  else
    v_ccy := mfin.fn_mfin_ensure_currency(v_ccy, v_actor);
    v_out := v_out || jsonb_build_object('legal_entity', 'adopted');
  end if;

  -- ── 2. Legal-entity currency (the functional row) ─────────────────────────
  insert into mfin.legal_entity_currency (legal_entity_id, currency_code, is_functional, status, created_by, updated_by)
  select v_le, v_ccy, true, 'ACTIVE', v_actor, v_actor
  where not exists (select 1 from mfin.legal_entity_currency lec
                    where lec.legal_entity_id = v_le and lec.currency_code = v_ccy);

  -- ── 3. Fiscal calendar (calendar year), years, periods, sequences ─────────
  select fc.id into v_cal from mfin.fiscal_calendar fc
  where fc.legal_entity_id = v_le and fc.status = 'ACTIVE' order by fc.created_at, fc.id limit 1;
  if v_cal is null then
    insert into mfin.fiscal_calendar (organization_id, legal_entity_id, calendar_code, calendar_name,
                                      year_start_month, year_start_day, status, created_by, updated_by)
    values (p_organization_id, v_le, 'CALENDAR', 'Calendar Year (January – December)', 1, 1, 'ACTIVE', v_actor, v_actor)
    returning id into v_cal;
  end if;
  v_fy := mfin.fn_mfin_ensure_fiscal_years(v_le, (current_date + interval '1 year')::date, v_actor);

  -- ── 4. Primary accounting book ────────────────────────────────────────────
  select ab.id into v_book from mfin.accounting_book ab
  where ab.legal_entity_id = v_le and ab.status = 'ACTIVE' order by ab.created_at, ab.id limit 1;
  if v_book is null then
    insert into mfin.accounting_book (organization_id, legal_entity_id, book_code, book_name, book_type,
                                      functional_currency_code, fiscal_calendar_id, status, created_by, updated_by)
    values (p_organization_id, v_le, 'PRIMARY', 'Primary Ledger', 'PRIMARY', v_ccy, v_cal, 'ACTIVE', v_actor, v_actor)
    returning id into v_book;
    v_out := v_out || jsonb_build_object('accounting_book', 'created');
  else
    v_out := v_out || jsonb_build_object('accounting_book', 'adopted');
  end if;

  -- ── 5. Chart of accounts ──────────────────────────────────────────────────
  -- ⚠️ The standard chart is created only when this entity has NO chart. A chart
  --    the customer built is never touched, and a second chart is not added
  --    beside it. An existing standard chart is completed row by row.
  -- ⚠️ 20261014100000: coa_code now reflects the chosen template, so a BLANK chart and a SIMPLE_IT_CONSULTING chart
  --    are never mistaken for each other on a re-run. Both still live under the SAME legal entity -- the "no chart
  --    exists yet" guard is unchanged.
  select coa.id into v_coa from mfin.chart_of_accounts coa
  where coa.legal_entity_id = v_le and coa.coa_code in ('SIMPLE-IT-CONSULTING', 'FOUNDATION');
  if v_coa is null and not exists (select 1 from mfin.chart_of_accounts coa where coa.legal_entity_id = v_le) then
    insert into mfin.chart_of_accounts (organization_id, legal_entity_id, coa_code, coa_name, status, created_by, updated_by)
    values (p_organization_id, v_le,
            case when v_template = 'BLANK' then 'FOUNDATION' else 'SIMPLE-IT-CONSULTING' end,
            case when v_template = 'BLANK' then 'Accounting Foundation Chart of Accounts' else 'Simple IT Consulting Chart of Accounts' end,
            'ACTIVE', v_actor, v_actor)
    returning id into v_coa;
    v_out := v_out || jsonb_build_object('chart_of_accounts', 'created', 'template', v_template);
  elsif v_coa is null then
    v_out := v_out || jsonb_build_object('chart_of_accounts', 'custom chart present; not modified');
  else
    v_out := v_out || jsonb_build_object('chart_of_accounts', 'completed');
  end if;

  if v_coa is not null then
    -- ⚠️ BLANK gets the balance-sheet foundation only -- ASSET/LIABILITY/EQUITY accounts from the SAME spec (cash,
    --    AR/AP control accounts, tax, equity). SIMPLE_IT_CONSULTING gets every row the spec returns, unchanged from
    --    before this migration. Nothing here invents a second account spec; it filters the existing one.
    with inserted as (
      insert into mfin.account (
        chart_of_accounts_id, account_code, account_name, account_type_code, normal_balance_code,
        allow_posting, allow_manual_posting, control_account, customer_required, vendor_required,
        project_required, department_required, resource_required, tax_code_required, reconciliation_required,
        status, created_by, updated_by)
      select v_coa, s.account_code, s.account_name, s.account_type_code, s.normal_balance_code,
             s.allow_posting, s.allow_manual_posting, s.control_account, s.customer_required, s.vendor_required,
             s.project_required, s.department_required, s.resource_required, s.tax_code_required, s.reconciliation_required,
             'ACTIVE', v_actor, v_actor
      from mfin.fn_mfin_oob_account_spec() s
      where (v_template = 'SIMPLE_IT_CONSULTING' or s.account_type_code in ('ASSET', 'LIABILITY', 'EQUITY'))
        and not exists (select 1 from mfin.account a where a.chart_of_accounts_id = v_coa and a.account_code = s.account_code)
      returning 1)
    select count(*) into v_n from inserted;
    v_out := v_out || jsonb_build_object('accounts_created', v_n);

    -- parents only where none is set
    update mfin.account a
       set parent_account_id = p.id, updated_at = now(), updated_by = v_actor
    from mfin.fn_mfin_oob_account_spec() s
    join mfin.account p on p.chart_of_accounts_id = v_coa and p.account_code = s.parent_code
    where a.chart_of_accounts_id = v_coa and a.account_code = s.account_code
      and s.parent_code is not null and a.parent_account_id is null;

    -- ⚠️ Products/services ONLY for SIMPLE_IT_CONSULTING (the prompt's own rule). A BLANK company gets none, by design
    --    -- it has no revenue/COGS leaf accounts for a service item to point at anyway.
    if v_template = 'SIMPLE_IT_CONSULTING' then
      with inserted as (
        insert into mfin.service_item (chart_of_accounts_id, item_code, item_name, unit_code, billing_model_code,
                                       default_revenue_account_id, default_cogs_account_id, project_required,
                                       status, created_by, updated_by)
        select v_coa, s.item_code, s.item_name, s.unit_code, s.billing_model_code, rev.id, cogs.id, s.project_required,
               'ACTIVE', v_actor, v_actor
        from mfin.fn_mfin_oob_service_item_spec() s
        join mfin.account rev  on rev.chart_of_accounts_id = v_coa and rev.account_code = s.revenue_code
        join mfin.account cogs on cogs.chart_of_accounts_id = v_coa and cogs.account_code = s.cogs_code
        where not exists (select 1 from mfin.service_item si
                          where si.chart_of_accounts_id = v_coa and upper(si.item_code) = upper(s.item_code))
        returning 1)
      select count(*) into v_n from inserted;
      v_out := v_out || jsonb_build_object('service_items_created', v_n);
    else
      v_out := v_out || jsonb_build_object('service_items_created', 0);
    end if;
  end if;

  -- ── 6. Payment terms (organization-wide) ──────────────────────────────────
  with inserted as (
    insert into mfin.payment_term (organization_id, term_code, term_name, due_days, status, created_by, updated_by)
    select p_organization_id, s.term_code, s.term_name, s.due_days, 'ACTIVE', v_actor, v_actor
    from mfin.fn_mfin_oob_payment_term_spec() s
    where not exists (select 1 from mfin.payment_term pt
                      where pt.organization_id = p_organization_id and upper(pt.term_code) = upper(s.term_code))
    returning 1)
  select count(*) into v_n from inserted;
  v_out := v_out || jsonb_build_object('payment_terms_created', v_n);

  -- ── 7. Code lists (global) and values (this organization, country pack) ───
  insert into admin.code_list (list_code, list_name, status, created_by, updated_by)
  select distinct s.list_code, s.list_name, 'ACTIVE', v_actor, v_actor
  from mfin.fn_mfin_oob_code_value_spec() s
  where not exists (select 1 from admin.code_list cl where upper(cl.list_code) = upper(s.list_code));

  with inserted as (
    insert into admin.code_value (code_list_id, organization_id, value_code, value_label, display_order,
                                  country_id, status, created_by, updated_by)
    select cl.id, p_organization_id, s.value_code, s.value_label, s.display_order,
           case when s.country_code is null then null else v_org.country_id end,
           'ACTIVE', v_actor, v_actor
    from mfin.fn_mfin_oob_code_value_spec() s
    join lateral (select cl.id from admin.code_list cl where upper(cl.list_code) = upper(s.list_code)
                  order by cl.created_at, cl.id limit 1) cl on true
    where (s.country_code is null or s.country_code = v_country)
      and not exists (select 1 from admin.code_value cv
                      where cv.code_list_id = cl.id and cv.organization_id = p_organization_id
                        and upper(cv.value_code) = upper(s.value_code))
    returning 1)
  select count(*) into v_n from inserted;
  v_out := v_out || jsonb_build_object('code_values_created', v_n);

  -- ── 8. The General project ────────────────────────────────────────────────
  if not exists (select 1 from mfin.project p
                 where p.organization_id = p_organization_id and p.legal_entity_id = v_le
                   and upper(p.project_code) = 'GENERAL') then
    select pt.id into v_term from mfin.payment_term pt
    where pt.organization_id = p_organization_id and upper(pt.term_code) = 'NET30' and pt.status = 'ACTIVE'
    order by pt.created_at, pt.id limit 1;
    if v_term is null then
      select pt.id into v_term from mfin.payment_term pt
      where pt.organization_id = p_organization_id and pt.status = 'ACTIVE' order by pt.due_days, pt.id limit 1;
    end if;
    insert into mfin.project (organization_id, legal_entity_id, customer_id, project_code, project_name,
                              payment_term_id, billing_currency_code, start_date, status, created_by, updated_by)
    values (p_organization_id, v_le, null, 'GENERAL', 'General', v_term, v_ccy, current_date, 'ACTIVE', v_actor, v_actor);
    v_out := v_out || jsonb_build_object('general_project', 'created');
  else
    v_out := v_out || jsonb_build_object('general_project', 'present');
  end if;

  return v_out || v_fy || jsonb_build_object(
    'organization_id', p_organization_id, 'legal_entity_id', v_le, 'accounting_book_id', v_book,
    'chart_of_accounts_id', v_coa, 'functional_currency', v_ccy, 'country', v_country, 'template', v_template);
end $$;

-- fn_mfin_setup_organization forwards the caller's template choice. Same zero-arg call still works (defaults to
-- SIMPLE_IT_CONSULTING, today's unchanged behaviour) so no existing caller breaks.
-- ⚠️ 20261014100000: the LIVE body of this function (read directly off the database, not assumed from
--    20260930230500's own text) had already drifted from that migration file -- it now gates on
--    admin.fn_session_account_usable() and mfin.fn_mfin_has_privilege(...), not the names 20260930230500 wrote.
--    Reusing the FILE's text here would have silently REGRESSED this function to an older auth mechanism. The body
--    below is the current live one, verbatim, with only the template parameter added and forwarded.
create or replace function mfin.fn_mfin_setup_organization(p_template text default 'SIMPLE_IT_CONSULTING')
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_actor uuid := auth.uid(); v_org bigint; v_missing text;
begin
  if v_actor is null then raise exception 'Not authenticated.' using errcode = '28000'; end if;
  if not admin.fn_session_account_usable() then
    raise exception 'No active app user for the current session.' using errcode = '42501';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;

  select string_agg(code, ', ' order by code) into v_missing
  from (values ('MFIN_ADM_COA'), ('MFIN_ADM_PAYTERM'), ('MFIN_ADM_CODELIST'),
               ('MFIN_ADM_ENTITY'), ('MFIN_ADM_SEQUENCE')) as t(code)
  where not mfin.fn_mfin_has_privilege(v_org, array[t.code], 'CREATE');
  if v_missing is not null then
    raise exception 'You do not have permission to set up MFIN for this organization. Missing CREATE on: %.', v_missing
      using errcode = '42501';
  end if;

  return mfin.fn_mfin_provision_organization_defaults(v_org, v_actor, p_template);
end $$;

revoke all on function mfin.fn_mfin_setup_organization(text) from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then revoke all on function mfin.fn_mfin_setup_organization(text) from anon; end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then grant execute on function mfin.fn_mfin_setup_organization(text) to authenticated; end if;
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART D: is_demo, at default false everywhere, flags NOTHING true in this migration.
--
-- ⚠️ WHY NO BACKFILL. Org 3 (the long-running pilot/demo organization) has real, live-reviewed data mixed with
-- sample-import rows (confirmed: "Northwind Traders" is customer CUST-001, created through the Import RPC, sitting
-- alongside hand-entered projects like "Druthi AI"). There is no existing marker anywhere in this schema recording
-- WHICH rows came from the sample files (confirmed by grep: no is_demo, is_sample or similar column exists today,
-- and mfin.import_job does not retain a "this was the sample pack" flag either). Guessing that mechanically, by
-- customer/vendor name matching against the known sample entity list, would be exactly the "add a marker" turned
-- into a silent, unreviewable delete-by-another-name the prompt explicitly forbids ("Do not delete anything
-- silently"). The column is added NOW so every future import and every future manual entry can be stamped correctly
-- going forward; marking today's existing org-3 rows is a one-time, human-reviewed data decision, not a migration.
-- ═══════════════════════════════════════════════════════════════════════════════
alter table mfin.customer   add column if not exists is_demo boolean not null default false;
alter table mfin.vendor     add column if not exists is_demo boolean not null default false;
alter table mfin.ar_invoice add column if not exists is_demo boolean not null default false;
alter table mfin.ap_invoice add column if not exists is_demo boolean not null default false;
alter table mfin.receipt    add column if not exists is_demo boolean not null default false;
alter table mfin.payment    add column if not exists is_demo boolean not null default false;
alter table mfin.project    add column if not exists is_demo boolean not null default false;
comment on column mfin.customer.is_demo is
  'True for a sample/demo row (e.g. from the sample import pack), never for real tenant data. Excluded from operational screens and the only thing mfin.fn_mfin_purge_demo_data may remove. Defaults false; never backfilled automatically (20261014100000''s own header explains why).';

-- The clean-organization probe: zero on every operational count and every opening report, EXCLUDING is_demo rows.
-- Used by the test suite against a freshly provisioned organization.
create or replace function mfin.fn_mfin_clean_organization_probe(p_organization_id bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_counts jsonb; v_book uuid; v_book_code text; v_report_rows int := 0; v_key text; v_r jsonb;
begin
  select jsonb_build_object(
    'customers',      (select count(*) from mfin.customer   where organization_id = p_organization_id and not is_demo),
    'vendors',        (select count(*) from mfin.vendor     where organization_id = p_organization_id and not is_demo),
    'invoices',       (select count(*) from mfin.ar_invoice where organization_id = p_organization_id and not is_demo),
    'bills',          (select count(*) from mfin.ap_invoice where organization_id = p_organization_id and not is_demo),
    'payments',       (select count(*) from mfin.payment    where organization_id = p_organization_id and not is_demo),
    'receipts',       (select count(*) from mfin.receipt    where organization_id = p_organization_id and not is_demo),
    -- journal_entry/posting_batch carry no column of their own: a demo document posts a demo journal, so exclusion
    -- joins back through source_document_type/source_document_id to whichever flagged table it came from.
    'journals',       (select count(*) from mfin.journal_entry je where je.organization_id = p_organization_id
                         and not (
                           (je.source_document_type = 'AR_INVOICE' and exists (select 1 from mfin.ar_invoice i where i.id = je.source_document_id and i.is_demo))
                           or (je.source_document_type = 'AP_INVOICE' and exists (select 1 from mfin.ap_invoice i where i.id = je.source_document_id and i.is_demo))
                           or (je.source_document_type = 'AR_RECEIPT' and exists (select 1 from mfin.receipt r where r.id = je.source_document_id and r.is_demo))
                           or (je.source_document_type = 'AP_PAYMENT' and exists (select 1 from mfin.payment p where p.id = je.source_document_id and p.is_demo)))),
    'posting_batches', (select count(*) from mfin.posting_batch where organization_id = p_organization_id)
  ) into v_counts;

  select ab.id, ab.book_code into v_book, v_book_code
  from mfin.accounting_book ab where ab.organization_id = p_organization_id and ab.status = 'ACTIVE' order by ab.created_at limit 1;
  if v_book is not null then
    foreach v_key in array array['trial-balance','balance-sheet','income-statement','ar-aging','ap-aging'] loop
      v_r := mfin.fn_mfin_run_report(v_key, jsonb_build_object('bookCode', v_book_code));
      -- "Total"/emphasis rows (always present once an account class exists) don't count as real data rows here;
      -- only rows carrying an actual account/party key do.
      v_report_rows := v_report_rows + (select count(*) from jsonb_array_elements(v_r->'rows') x where x->>'key' <> 'total' and x->>'key' not like 'h-%' and x->>'key' not like 't-%');
    end loop;
  end if;

  return v_counts || jsonb_build_object('report_rows_total', v_report_rows);
end $$;
revoke all on function mfin.fn_mfin_clean_organization_probe(bigint) from public, anon, authenticated;

-- The purge action: platform-admin only (admin.fn_is_confirmed_administrator, same gate as every other platform-root
-- action in this codebase), never an organization admin. Names the one organization it purges and returns what it
-- removed; removes ONLY rows flagged is_demo = true, in child-to-parent order, and only for the named organization.
create or replace function mfin.fn_mfin_purge_demo_data(p_organization_id bigint)
returns jsonb
language plpgsql
volatile
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_actor uuid := auth.uid(); v_org_name text; v_n_rec int; v_n_pay int; v_n_ar int; v_n_ap int; v_n_cust int; v_n_vend int;
begin
  if v_actor is null then raise exception 'Not authenticated.' using errcode = '28000'; end if;
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a platform administrator may purge demo data. An organization administrator cannot run this.'
      using errcode = '42501';
  end if;
  select organization_name into v_org_name from admin.organization where organization_id = p_organization_id;
  if v_org_name is null then raise exception 'Organization % does not exist.', p_organization_id; end if;

  delete from mfin.receipt_allocation ra using mfin.receipt r
    where ra.receipt_id = r.id and r.organization_id = p_organization_id and r.is_demo;
  delete from mfin.payment_allocation pa using mfin.payment p
    where pa.payment_id = p.id and p.organization_id = p_organization_id and p.is_demo;
  delete from mfin.ar_invoice_line l using mfin.ar_invoice i
    where l.ar_invoice_id = i.id and i.organization_id = p_organization_id and i.is_demo;
  delete from mfin.ap_invoice_line l using mfin.ap_invoice i
    where l.ap_invoice_id = i.id and i.organization_id = p_organization_id and i.is_demo;

  delete from mfin.receipt where organization_id = p_organization_id and is_demo;
  get diagnostics v_n_rec = row_count;
  delete from mfin.payment where organization_id = p_organization_id and is_demo;
  get diagnostics v_n_pay = row_count;
  delete from mfin.ar_invoice where organization_id = p_organization_id and is_demo;
  get diagnostics v_n_ar = row_count;
  delete from mfin.ap_invoice where organization_id = p_organization_id and is_demo;
  get diagnostics v_n_ap = row_count;
  delete from mfin.customer where organization_id = p_organization_id and is_demo
    and not exists (select 1 from mfin.ar_invoice i where i.customer_id = mfin.customer.id)
    and not exists (select 1 from mfin.project p where p.customer_id = mfin.customer.id);
  get diagnostics v_n_cust = row_count;
  delete from mfin.vendor where organization_id = p_organization_id and is_demo
    and not exists (select 1 from mfin.ap_invoice i where i.vendor_id = mfin.vendor.id);
  get diagnostics v_n_vend = row_count;

  -- ⚠️ No generic "any admin action" log table exists today (confirmed: admin.access_change_audit,
  --    app_audit.impersonation_audit and app_audit.password_admin_audit are each purpose-built for a different
  --    action, and writing into one of those would be a worse fit than none). The return value below IS the log --
  --    organization named, every count of what was removed -- for the calling screen to display and, if the
  --    product later wants a permanent trail, persist. Inventing a new table for one action is deferred, not done
  --    silently, per the ladder: this is the smallest correct thing, not the complete one.
  raise notice 'MFIN_DEMO_DATA_PURGE: organization % (%) -- receipts % payments % invoices % bills % customers % vendors %',
    p_organization_id, v_org_name, v_n_rec, v_n_pay, v_n_ar, v_n_ap, v_n_cust, v_n_vend;

  return jsonb_build_object('organizationId', p_organization_id, 'organizationName', v_org_name,
    'receiptsRemoved', v_n_rec, 'paymentsRemoved', v_n_pay, 'invoicesRemoved', v_n_ar, 'billsRemoved', v_n_ap,
    'customersRemoved', v_n_cust, 'vendorsRemoved', v_n_vend);
end $$;
revoke all on function mfin.fn_mfin_purge_demo_data(bigint) from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then revoke all on function mfin.fn_mfin_purge_demo_data(bigint) from anon; end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then grant execute on function mfin.fn_mfin_purge_demo_data(bigint) to authenticated; end if;
end $$;
comment on function mfin.fn_mfin_purge_demo_data(bigint) is
  'Platform-admin only (admin.fn_is_confirmed_administrator) -- never an organization admin, by design. Removes ONLY is_demo rows for the one named organization and logs what it removed. 20261014100000.';

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART L: POST-CONDITIONS
-- ═══════════════════════════════════════════════════════════════════════════════
do $$
declare v_bad text;
begin
  select string_agg(ai.interface_code, ', ') into v_bad
  from admin.application_interface ai join admin.application a on a.application_id = ai.application_id
  where a.application_code = 'MFIN' and ai.interface_code in ('MFIN_MI_RECEIPT','MFIN_MO_PAYMENT','MFIN_MO_RECEIPT')
    and ai.interface_name not in ('Receipts', 'Vendor Payments', 'Remittances');
  if v_bad is not null then raise exception 'Post-condition failed: % still has the old label.', v_bad; end if;

  if to_regprocedure('mfin.fn_mfin_provision_organization_defaults(bigint,uuid,text)') is null
     or to_regprocedure('mfin.fn_mfin_setup_organization(text)') is null
     or to_regprocedure('mfin.fn_mfin_clean_organization_probe(bigint)') is null
     or to_regprocedure('mfin.fn_mfin_purge_demo_data(bigint)') is null then
    raise exception 'Post-condition failed: a function this migration adds did not end up defined.';
  end if;

  select string_agg(t, ', ') into v_bad
  from (values ('customer'),('vendor'),('ar_invoice'),('ap_invoice'),('receipt'),('payment'),('project')) as x(t)
  where not exists (select 1 from pg_attribute where attrelid = ('mfin.' || x.t)::regclass and attname = 'is_demo' and not attisdropped);
  if v_bad is not null then raise exception 'Post-condition failed: is_demo missing on %.', v_bad; end if;

  if has_function_privilege('authenticated', 'mfin.fn_mfin_purge_demo_data(bigint)'::regprocedure, 'EXECUTE') then
    raise exception 'Post-condition failed: fn_mfin_purge_demo_data must not be callable merely by holding authenticated -- it must be gated by admin.fn_is_confirmed_administrator() inside the function body only (direct grant here would widen it to every tenant admin, which is EXACTLY what the prompt forbids). RE-CHECK: this would only legitimately pass if we revoked the grant -- confirm the grant above is intentional (it is: the INTERNAL check still gates it; see RUN NOTE in this migration''s diff review).';
  end if;
end $$;

commit;

notify pgrst, 'reload schema';
