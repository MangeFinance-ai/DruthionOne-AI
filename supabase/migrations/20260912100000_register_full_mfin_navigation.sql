-- Druthion One -- register the complete MFIN navigation: 7 modules, 4 GROUP headings, 35 pages.
--
-- ============================================================================
-- WHAT THIS DOES
-- ============================================================================
-- Converges MFIN's database navigation onto the canonical target the frontend already
-- implements. After this migration the DB-driven sidebar shows the whole product instead of
-- four prototype screens.
--
-- It is a CONVERGENCE, not an addition. Every legacy row that CARRIES something -- interfaces,
-- grants, assignments -- is renamed IN PLACE, keeping its primary key and therefore all of it:
--
--     module    MIN00001   -> MFIN_MONEY_IN        interface  MI_INVOICE -> MFIN_MI_INVOICE
--               MOUT00001  -> MFIN_MONEY_OUT                  MI_PAYMENT -> MFIN_MI_PAYMENT
--               ADMIN      -> MFIN_ADMIN                      MO_INVOICE -> MFIN_MO_INVOICE
--                                                             MO_PAYMENT -> MFIN_MO_PAYMENT
--
-- Four modules are genuinely new: MFIN_DASHBOARD, MFIN_ACCOUNTING, MFIN_REPORTING,
-- MFIN_DOCUMENTS.
--
-- ── ⚠️ COA IS DELIBERATELY NOT TOUCHED ──────────────────────────────────────
--
-- An earlier draft of this file renamed the existing MFIN module COA to MFIN_ACCOUNTING, on the
-- assumption that a module called "Chart of Accounts" was the Accounting module under an old
-- name. A live inspection settled it, and the assumption was wrong in the way that matters:
--
--     module_id = 5, module_code = COA, module_name = 'Chart of Accounts'
--     ZERO application_interface children
--     ZERO user_role assignments
--
-- An in-place rename exists to carry grants and interface_ids across. COA has neither, so the
-- rename bought nothing -- and it cost something real: it would have renamed a module named
-- after a PAGE this migration also registers (MFIN_ADM_COA, "Chart of Accounts", under
-- Administration -> Accounting Setup), destroying the evidence of what COA had been. So:
--
--     COA is not renamed, not deleted, not deactivated, not reordered, and not re-granted.
--     Not one column of module_id 5 is written by this file or by its rollback.
--     It is not counted as a canonical module, here or in the verification SQL.
--
-- It costs nothing to leave: buildMfinNavigation() drops any module with no reachable page
-- (`.filter(module => module.isNavigable && module.pages.length > 0)`), so an empty legacy
-- module puts nothing in the sidebar. Retiring it is a separate, deliberate decision with its
-- own migration -- and one made by someone who knows what it was for.
--
-- Nothing here touches a business table, a policy, an RPC or a finance calculation. It writes
-- to exactly four tables: application_module, application_interface, role_interface_privilege
-- and user_role.
--
-- ============================================================================
-- IDENTITY -- THE RULE EVERY STATEMENT OBEYS
-- ============================================================================
-- `interface_code` is NOT known to be unique, and neither is `module_code`. No UNIQUE
-- constraint on either has been verified and this migration does not add one. So:
--
--     a module    is identified by  (MFIN application_id, module_code, status = true)
--     an interface is identified by (MFIN application_id, module_id, interface_code)
--
-- Module identity is then carried as an ID, never re-compared by code: application_interface
-- holds application_id and module_id as independent foreign keys, and a code-to-code comparison
-- would happily match a module of another application that shares the code, or an inactive MFIN
-- duplicate. Every interface predicate below compares ai.module_id against a module_id resolved
-- once, up front.
--
-- The rollback uses the identical tuples.
--
-- ============================================================================
-- WHY A RENAME NEEDS A PREFLIGHT, AND WHY IT REFUSES RATHER THAN GUESSES
-- ============================================================================
-- Renaming MIN00001 to MFIN_MONEY_IN is safe only if MFIN_MONEY_IN does not already exist.
-- If both are present, this file cannot know which is the real one -- one may be a half-applied
-- earlier run, or a hand-made row, or a genuine second module. Merging them would silently
-- orphan grants; picking one would silently discard a module. So PART 2 refuses, names both
-- rows, and changes nothing. The same rule governs the four legacy interface conversions.
--
-- Re-running after a successful apply is a no-op: the legacy code is gone, the canonical one
-- resolves to exactly one row, and every convergence statement is guarded by IS DISTINCT FROM.
--
-- ============================================================================
-- CUSTOMERS / VENDORS -- HIDDEN, NOT REMOVED
-- ============================================================================
-- 20260911133000_register_mfin_parties.sql registered CUSTOMERS and VENDORS and, uniquely in
-- MFIN so far, put real RLS policies on mfin.customer and mfin.vendor keyed
-- to fn_has_interface_privilege_in_org(organization_id, array['CUSTOMERS'|'VENDORS'], <action>).
--
-- ⚠️ THOSE TWO INTERFACE CODES ARE LOAD-BEARING SECURITY OBJECTS. Deleting either row, or its
--    role_interface_privilege / user_role rows, revokes every read and write on the customer and
--    vendor tables for everyone. This migration therefore does exactly one thing to them:
--
--        is_navigable = false
--
--    status stays true, the interface_id stays, every grant stays. They become invisible
--    permission anchors. The canonical VISIBLE pages are MFIN_MI_CUSTOMER and MFIN_MO_VENDOR,
--    registered below under Money In and Money Out. Two rows, one table, deliberately -- see
--    docs/MFIN-PORT.md section 7a. A later RLS convergence migration retires the anchors.
--
-- ============================================================================
-- ROUTES AND COMPONENT KEYS ARE COPIED FROM THE COMPILED FRONTEND, NOT INVENTED
-- ============================================================================
-- Every route/component_key pair below was read out of src/features/mfin/mfin-component-registry.ts
-- and the route host that owns each key. src/features/mfin/mfin-navigation-registration.test.ts
-- asserts this file and that registry cannot drift: it parses the 35 pairs out of this very
-- migration and requires resolveMfinComponent() to return a component for each.
--
-- ⚠️ A component_key with no registry entry does not error -- toPage() drops the row and the
--    screen silently never appears. That is the failure the test exists to prevent.
--
-- Schema: admin. Idempotent. Reversible:
--   supabase/rollbacks/20260912100000_register_full_mfin_navigation_rollback.sql
-- Verified by:
--   supabase/tests/mfin_full_navigation_test.sql
--
-- NOT APPLIED to any project by the assistant that wrote it.

begin;

-- ============================================================================
-- PART 1 -- The expected navigation, declared once.
--
-- Temporary tables rather than repeated CTEs: a CTE cannot cross statement boundaries, and this
-- mapping is consumed by eleven statements. Repeating it is how one copy drifts.
-- ============================================================================

create temporary table tmp_mfin_module (
  module_code        text primary key,   -- canonical
  legacy_code        text,               -- null when the module is genuinely new
  module_name        text not null,
  module_description text not null,
  display_order      integer not null
) on commit drop;

-- ⚠️ THIS TABLE IS THE DEFINITION OF "CANONICAL". Every statement below -- rename, insert,
--    converge, grant, count, report -- is driven by it, so a module absent from it is a module
--    this migration does not act on. COA is absent from it on purpose (see the header): that
--    single omission is what makes "leave COA alone" true everywhere at once, rather than a rule
--    each statement has to remember separately.
--
--    MFIN_ACCOUNTING therefore has legacy_code null: it is CREATED, with a new module_id, and
--    nothing is carried into it.
insert into tmp_mfin_module values
  ('MFIN_DASHBOARD',  null,        'Dashboard',      'Finance overview.',                        10),
  ('MFIN_MONEY_IN',   'MIN00001',  'Money In',       'Customer invoicing and receipts.',         20),
  ('MFIN_MONEY_OUT',  'MOUT00001', 'Money Out',      'Vendor bills and payments.',               30),
  ('MFIN_ACCOUNTING', null,        'Accounting',     'Journals, batches and the ledger.',        40),
  ('MFIN_REPORTING',  null,        'Reporting',      'Financial statements and ageing.',         50),
  ('MFIN_DOCUMENTS',  null,        'Documents',      'Finance document storage.',                60),
  ('MFIN_ADMIN',      'ADMIN',     'Administration', 'Master data and finance configuration.',   70);

-- ⚠️ MFIN_DASHBOARD is BOTH a module_code and an interface_code. That is deliberate and legal --
--    they are different tables -- and it is the consequence of application_interface.module_id
--    being NOT NULL: the Dashboard is one page that belongs to no other module, so it needs a
--    module of its own to hang from. PART 12 of MfinLayout renders that pair as one entry rather
--    than "Dashboard / Dashboard"; see the note there.

create temporary table tmp_mfin_interface (
  module_code           text not null,
  interface_code        text primary key,   -- canonical; unique WITHIN this expected set only
  legacy_code           text,               -- null unless an existing row is converted in place
  parent_code           text,               -- the GROUP this page sits under, or null
  interface_name        text not null,
  interface_description text not null,
  interface_type        text not null,      -- 'PAGE' | 'GROUP'
  route                 text,               -- null for GROUP
  component_key         text,               -- null for GROUP
  is_navigable          boolean not null,
  display_order         integer not null
) on commit drop;

-- ── Dashboard ───────────────────────────────────────────────────────────────
insert into tmp_mfin_interface values
  ('MFIN_DASHBOARD', 'MFIN_DASHBOARD', null, null, 'Dashboard', 'Cash, receivables and payables at a glance.', 'PAGE', '/mfin', 'mfin.dashboard', true, 10);

-- ── Money In ────────────────────────────────────────────────────────────────
insert into tmp_mfin_interface values
  ('MFIN_MONEY_IN', 'MFIN_MI_CUSTOMER',    null,         null, 'Customer',         'Customer master records.',                  'PAGE', '/mfin/money-in/customers',   'mfin.money_in.customers',   true, 10),
  ('MFIN_MONEY_IN', 'MFIN_MI_INVOICE',     'MI_INVOICE', null, 'Customer Invoice', 'Create and manage customer invoices.',      'PAGE', '/mfin/money-in/invoices',    'mfin.money_in.invoices',    true, 20),
  ('MFIN_MONEY_IN', 'MFIN_MI_PAYMENT',     'MI_PAYMENT', null, 'Payment',          'Record payments received from customers.',  'PAGE', '/mfin/money-in/payments',    'mfin.money_in.payments',    true, 30),
  ('MFIN_MONEY_IN', 'MFIN_MI_RECEIPT',     null,         null, 'Receipt',          'Receipts issued to customers.',             'PAGE', '/mfin/money-in/receipts',    'mfin.money_in.receipts',    true, 40),
  ('MFIN_MONEY_IN', 'MFIN_MI_COLLECTIONS', null,         null, 'Collections',      'Outstanding receivables and ageing.',       'PAGE', '/mfin/money-in/collections', 'mfin.money_in.collections', true, 50);

-- ── Money Out ───────────────────────────────────────────────────────────────
insert into tmp_mfin_interface values
  ('MFIN_MONEY_OUT', 'MFIN_MO_VENDOR',  null,         null, 'Vendor',         'Vendor master records.',                 'PAGE', '/mfin/money-out/vendors',  'mfin.money_out.vendors',  true, 10),
  ('MFIN_MONEY_OUT', 'MFIN_MO_INVOICE', 'MO_INVOICE', null, 'Vendor Invoice', 'Record and manage vendor invoices.',     'PAGE', '/mfin/money-out/invoices', 'mfin.money_out.invoices', true, 20),
  ('MFIN_MONEY_OUT', 'MFIN_MO_PAYMENT', 'MO_PAYMENT', null, 'Payment',        'Record payments made to vendors.',       'PAGE', '/mfin/money-out/payments', 'mfin.money_out.payments', true, 30),
  ('MFIN_MONEY_OUT', 'MFIN_MO_RECEIPT', null,         null, 'Receipt',        'Remittances received from vendors.',     'PAGE', '/mfin/money-out/receipts', 'mfin.money_out.receipts', true, 40),
  ('MFIN_MONEY_OUT', 'MFIN_MO_EXPENSE', null,         null, 'Expense',        'Costs posted to expense accounts.',      'PAGE', '/mfin/money-out/expenses', 'mfin.money_out.expenses', true, 50);

-- ── Accounting ──────────────────────────────────────────────────────────────
insert into tmp_mfin_interface values
  ('MFIN_ACCOUNTING', 'MFIN_ACC_JOURNAL', null, null, 'Journal Entries', 'Journal headers and their lines.',   'PAGE', '/mfin/accounting/journal-entries', 'mfin.accounting.journal_entries', true, 10),
  ('MFIN_ACCOUNTING', 'MFIN_ACC_BATCH',   null, null, 'Posting Batches', 'Batches of entries awaiting posting.', 'PAGE', '/mfin/accounting/posting-batches', 'mfin.accounting.posting_batches', true, 20),
  ('MFIN_ACCOUNTING', 'MFIN_ACC_LEDGER',  null, null, 'General Ledger',  'Account activity and balances.',     'PAGE', '/mfin/accounting/general-ledger',  'mfin.accounting.general_ledger',  true, 30);

-- ── Reporting ───────────────────────────────────────────────────────────────
insert into tmp_mfin_interface values
  ('MFIN_REPORTING', 'MFIN_RPT_TB',     null, null, 'Trial Balance',    'Debits and credits by account.',        'PAGE', '/mfin/reporting/trial-balance',    'mfin.reporting.trial_balance',    true, 10),
  ('MFIN_REPORTING', 'MFIN_RPT_BS',     null, null, 'Balance Sheet',    'Assets, liabilities and equity.',       'PAGE', '/mfin/reporting/balance-sheet',    'mfin.reporting.balance_sheet',    true, 20),
  ('MFIN_REPORTING', 'MFIN_RPT_IS',     null, null, 'Income Statement', 'Revenue and expenses for a period.',    'PAGE', '/mfin/reporting/income-statement', 'mfin.reporting.income_statement', true, 30),
  ('MFIN_REPORTING', 'MFIN_RPT_AR',     null, null, 'AR Aging',         'Receivables by age band.',              'PAGE', '/mfin/reporting/ar-aging',         'mfin.reporting.ar_aging',         true, 40),
  ('MFIN_REPORTING', 'MFIN_RPT_AP',     null, null, 'AP Aging',         'Payables by age band.',                 'PAGE', '/mfin/reporting/ap-aging',         'mfin.reporting.ap_aging',         true, 50),
  ('MFIN_REPORTING', 'MFIN_RPT_MARGIN', null, null, 'Project Margin',   'Revenue against cost by project.',      'PAGE', '/mfin/reporting/project-margin',   'mfin.reporting.project_margin',   true, 60);

-- ── Documents ───────────────────────────────────────────────────────────────
--
-- ⚠️ ROUTE IS /mfin/documents, NOT /mfin/documents/vault. The registration brief specifies the
--    shorter form and the module has exactly one page, so the extra segment adds nothing. The
--    route host's doc comment was corrected to match in the same change -- the DATABASE row is
--    what the resolver matches against, so the two must agree or the comment becomes a lie.
insert into tmp_mfin_interface values
  ('MFIN_DOCUMENTS', 'MFIN_DOC_VAULT', null, null, 'Document Vault', 'Finance documents by folder.', 'PAGE', '/mfin/documents', 'mfin.documents.vault', true, 10);

-- ── Administration: four GROUP headings ─────────────────────────────────────
--
-- ⚠️ is_navigable = false ON A GROUP IS NOT "HIDDEN". It is the truthful value: is_navigable
--    answers "is this row a navigation DESTINATION", and a heading has no destination -- route
--    and component_key are null for the same reason. buildModuleNodes() renders a GROUP from its
--    interface_type and its children, and applies the is_navigable test only to PAGE rows
--    (toPage()). A group the user cannot READ is still dropped, and a group whose children are
--    all filtered out is still dropped -- an empty heading advertises screens nobody can reach.
--    mfin-navigation-registration.test.ts pins this so a future "consistency fix" that applies
--    the is_navigable test to groups cannot silently empty the Administration sidebar.
insert into tmp_mfin_interface values
  ('MFIN_ADMIN', 'MFIN_ADM_GRP_DELIVERY',   null, null, 'Delivery Setup',   'Delivery and project configuration.', 'GROUP', null, null, false, 10),
  ('MFIN_ADMIN', 'MFIN_ADM_GRP_ACCOUNTING', null, null, 'Accounting Setup', 'Books, periods and accounts.',        'GROUP', null, null, false, 20),
  ('MFIN_ADMIN', 'MFIN_ADM_GRP_TAX',        null, null, 'Tax Setup',        'Tax regimes, categories and rates.',  'GROUP', null, null, false, 30),
  ('MFIN_ADMIN', 'MFIN_ADM_GRP_FINANCE',    null, null, 'Finance Settings', 'Currencies, terms and numbering.',    'GROUP', null, null, false, 40);

-- ── Administration: the fourteen pages, each under its heading ──────────────
insert into tmp_mfin_interface values
  ('MFIN_ADMIN', 'MFIN_ADM_PROJECT',     null, 'MFIN_ADM_GRP_DELIVERY',   'Projects',           'Projects costs and revenue are attributed to.', 'PAGE', '/mfin/administration/projects',           'mfin.administration.projects',           true, 10),

  ('MFIN_ADMIN', 'MFIN_ADM_ENTITY',      null, 'MFIN_ADM_GRP_ACCOUNTING', 'Legal Entities',     'The entities that own the books.',              'PAGE', '/mfin/administration/legal-entities',     'mfin.administration.legal_entities',     true, 10),
  ('MFIN_ADMIN', 'MFIN_ADM_LOCATION',    null, 'MFIN_ADM_GRP_ACCOUNTING', 'Locations',          'Operating locations.',                          'PAGE', '/mfin/administration/locations',          'mfin.administration.locations',          true, 20),
  ('MFIN_ADMIN', 'MFIN_ADM_BOOK',        null, 'MFIN_ADM_GRP_ACCOUNTING', 'Accounting Books',   'Books and their functional currency.',          'PAGE', '/mfin/administration/accounting-books',   'mfin.administration.accounting_books',   true, 30),
  ('MFIN_ADMIN', 'MFIN_ADM_COA',         null, 'MFIN_ADM_GRP_ACCOUNTING', 'Chart of Accounts',  'The account hierarchy.',                        'PAGE', '/mfin/administration/chart-of-accounts',  'mfin.administration.chart_of_accounts',  true, 40),
  ('MFIN_ADMIN', 'MFIN_ADM_PERIOD',      null, 'MFIN_ADM_GRP_ACCOUNTING', 'Fiscal & Periods',   'Calendars, years and accounting periods.',      'PAGE', '/mfin/administration/fiscal-periods',     'mfin.administration.fiscal_periods',     true, 50),

  ('MFIN_ADMIN', 'MFIN_ADM_TAX_REGIME',  null, 'MFIN_ADM_GRP_TAX',        'Tax Regimes',        'Tax regimes in force.',                         'PAGE', '/mfin/administration/tax-regimes',        'mfin.administration.tax_regimes',        true, 10),
  ('MFIN_ADMIN', 'MFIN_ADM_TAX_JURIS',   null, 'MFIN_ADM_GRP_TAX',        'Tax Jurisdictions',  'Jurisdictions a rate can apply in.',            'PAGE', '/mfin/administration/tax-jurisdictions',  'mfin.administration.tax_jurisdictions',  true, 20),
  ('MFIN_ADMIN', 'MFIN_ADM_TAX_CAT',     null, 'MFIN_ADM_GRP_TAX',        'Tax Categories',     'Categories a rate is keyed to.',                'PAGE', '/mfin/administration/tax-categories',     'mfin.administration.tax_categories',     true, 30),
  ('MFIN_ADMIN', 'MFIN_ADM_TAX_RATE',    null, 'MFIN_ADM_GRP_TAX',        'Tax Rates',          'Effective-dated rates by category.',            'PAGE', '/mfin/administration/tax-rates',          'mfin.administration.tax_rates',          true, 40),

  ('MFIN_ADMIN', 'MFIN_ADM_CURRENCY',    null, 'MFIN_ADM_GRP_FINANCE',    'Currencies',         'Currencies the books may transact in.',         'PAGE', '/mfin/administration/currencies',         'mfin.administration.currencies',         true, 10),
  ('MFIN_ADMIN', 'MFIN_ADM_PAYTERM',     null, 'MFIN_ADM_GRP_FINANCE',    'Payment Terms',      'Due days and early-settlement discounts.',      'PAGE', '/mfin/administration/payment-terms',      'mfin.administration.payment_terms',      true, 20),
  ('MFIN_ADMIN', 'MFIN_ADM_CODELIST',    null, 'MFIN_ADM_GRP_FINANCE',    'Code Lists',         'Reference code lists and their values.',        'PAGE', '/mfin/administration/code-lists',         'mfin.administration.code_lists',         true, 30),
  ('MFIN_ADMIN', 'MFIN_ADM_SEQUENCE',    null, 'MFIN_ADM_GRP_FINANCE',    'Document Numbering', 'Document number sequences.',                    'PAGE', '/mfin/administration/document-numbering', 'mfin.administration.document_numbering', true, 40);

-- The two hidden security anchors, named here so PART 8 and the rollback both resolve them
-- through the same declaration rather than repeating literals.
create temporary table tmp_mfin_anchor (
  module_code    text not null,
  interface_code text primary key
) on commit drop;

insert into tmp_mfin_anchor values
  ('MFIN_ADMIN', 'CUSTOMERS'),
  ('MFIN_ADMIN', 'VENDORS');

-- ============================================================================
-- PART 2 -- Preflight. Resolve every identity, and refuse on any ambiguity.
--
-- Nothing has been written at this point. Every failure below aborts the transaction with the
-- offending rows named, so the operator repairs a known situation rather than a mystery.
-- ============================================================================
do $$
declare
  v_app_id bigint;
  v_count int;
  v_detail text;
  r record;
begin
  -- ---------------------------------------------------------------- the application
  select count(*) into v_count
  from admin.application where application_code = 'MFIN' and status = true;
  if v_count <> 1 then
    raise exception 'Expected exactly one active MFIN application, found %. Nothing was changed.', v_count;
  end if;

  select application_id into v_app_id
  from admin.application where application_code = 'MFIN' and status = true;

  -- ---------------------------------------------------------------- module identity
  -- For each canonical module: how many active MFIN rows carry the legacy code, and how many
  -- carry the canonical code? Four outcomes are fine and one is not.
  for r in
    select t.module_code, t.legacy_code, t.module_name,
           (select count(*) from admin.application_module m
             where m.application_id = v_app_id and m.status = true
               and m.module_code = t.module_code) as canonical_n,
           (select count(*) from admin.application_module m
             where t.legacy_code is not null and m.application_id = v_app_id and m.status = true
               and m.module_code = t.legacy_code) as legacy_n
    from tmp_mfin_module t
    order by t.display_order
  loop
    if r.canonical_n > 1 then
      raise exception 'Module % resolves to % active MFIN rows. Which one is real is not this migration''s call. Nothing was changed.', r.module_code, r.canonical_n;
    end if;
    if r.legacy_n > 1 then
      raise exception 'Legacy module % resolves to % active MFIN rows. Nothing was changed.', r.legacy_code, r.legacy_n;
    end if;
    -- ⚠️ THE AMBIGUOUS CASE. Both spellings present means an earlier half-apply, a hand-made
    --    row, or two genuinely different modules. Renaming the legacy one would collide;
    --    merging them would orphan whichever module_id lost. Refused.
    if r.canonical_n = 1 and r.legacy_n = 1 then
      raise exception 'Both % and its legacy code % exist as active MFIN modules. Resolve by hand -- decide which module_id keeps the grants -- then re-apply. Nothing was changed.', r.module_code, r.legacy_code;
    end if;

    if r.legacy_n = 1 then
      -- Surfaced, not asserted: this migration cannot prove that the module carrying the legacy
      -- code is the one the mapping means. Printing its current name puts the evidence in the
      -- apply log, where an operator can see COA really was the Accounting module before the
      -- rename went through -- and can roll back if it was not.
      select m.module_name into v_detail
      from admin.application_module m
      where m.application_id = v_app_id and m.status = true and m.module_code = r.legacy_code;
      raise notice 'RENAME  module % (currently named "%") -> % ("%")', r.legacy_code, v_detail, r.module_code, r.module_name;
    elsif r.canonical_n = 1 then
      raise notice 'KEEP    module % already canonical', r.module_code;
    else
      raise notice 'CREATE  module % ("%")', r.module_code, r.module_name;
    end if;
  end loop;

  -- ---------------------------------------------------------------- legacy interface identity
  -- Same three-way test for the four prototype rows, resolved through the module they live under
  -- BY ID. The module is resolved by legacy code OR canonical code, because PART 3 has not run
  -- yet on a first apply but has on a re-apply.
  for r in
    select t.interface_code, t.legacy_code, t.module_code,
           m.module_id,
           (select count(*) from admin.application_interface ai
             where ai.application_id = v_app_id and ai.module_id = m.module_id
               and ai.interface_code = t.interface_code) as canonical_n,
           (select count(*) from admin.application_interface ai
             where ai.application_id = v_app_id and ai.module_id = m.module_id
               and ai.interface_code = t.legacy_code) as legacy_n
    from tmp_mfin_interface t
    join tmp_mfin_module tm on tm.module_code = t.module_code
    join admin.application_module m
      on m.application_id = v_app_id and m.status = true
     and m.module_code in (tm.module_code, coalesce(tm.legacy_code, tm.module_code))
    where t.legacy_code is not null
  loop
    if r.canonical_n > 1 or r.legacy_n > 1 then
      raise exception 'Interface % / % resolves to more than one row under module % (canonical=%, legacy=%). Nothing was changed.', r.legacy_code, r.interface_code, r.module_code, r.canonical_n, r.legacy_n;
    end if;
    if r.canonical_n = 1 and r.legacy_n = 1 then
      raise exception 'Both % and % exist under module %. Resolve by hand -- one of them holds the grants. Nothing was changed.', r.legacy_code, r.interface_code, r.module_code;
    end if;
    if r.legacy_n = 1 then
      raise notice 'CONVERT interface % -> % (in place, interface_id preserved)', r.legacy_code, r.interface_code;
    end if;
  end loop;

  -- ---------------------------------------------------------------- wrong-module conflicts
  -- A row under MFIN already carrying one of the canonical interface codes but hanging off a
  -- module that is not the expected one. Compared by module_id against the resolved expected
  -- module. Reported and refused, never repaired: moving somebody else's row is not a
  -- registration migration's call.
  --
  -- ⚠️ The expected module is matched by canonical code OR legacy code. PART 3 has not run yet
  --    on a first apply, so the Money In module is still spelled MIN00001 at this point. Matching
  --    only the canonical spelling would resolve nothing and then report every hand-created
  --    canonical row — one sitting under exactly the right module — as a conflict, refusing a
  --    migration that had nothing wrong with it.
  select count(*), string_agg(format('interface_id=%s code=%s is under module_id=%s (code=%s), expected module %s/%s',
                                     ai.interface_id, ai.interface_code, ai.module_id,
                                     coalesce(actual_m.module_code, '<unresolved>'),
                                     tm.module_code, coalesce(tm.legacy_code, '-')), '; ')
    into v_count, v_detail
  from tmp_mfin_interface t
  join tmp_mfin_module tm on tm.module_code = t.module_code
  join admin.application_interface ai
    on ai.application_id = v_app_id and ai.interface_code = t.interface_code
  left join admin.application_module actual_m on actual_m.module_id = ai.module_id
  where actual_m.module_id is null
     or actual_m.application_id is distinct from v_app_id
     or actual_m.status is distinct from true
     or actual_m.module_code not in (tm.module_code, coalesce(tm.legacy_code, tm.module_code));

  if v_count > 0 then
    raise exception 'Canonical MFIN interface code(s) already exist under an unexpected module: %. Resolve by hand. Nothing was changed.', v_detail;
  end if;

  -- ---------------------------------------------------------------- the security anchors
  -- Not a failure if they are absent (an environment where Havi's migration has not run), but
  -- loudly reported either way, because their presence is what the RLS policies depend on.
  select count(*) into v_count
  from admin.application_interface ai
  join tmp_mfin_anchor a on a.interface_code = ai.interface_code
  where ai.application_id = v_app_id;

  if v_count = 0 then
    raise notice 'NOTE    CUSTOMERS/VENDORS security anchors not present -- 20260911133000 has not been applied here. Nothing to hide.';
  else
    raise notice 'ANCHOR  % CUSTOMERS/VENDORS row(s) found; they will be set is_navigable=false and otherwise left exactly as they are.', v_count;
  end if;

  -- ---------------------------------------------------------------- the ADMIN role
  -- fn_auto_provision_admin_for_interface (20260909020000) does SELECT ... INTO on
  -- role_code = 'ADMIN' with no LIMIT, so more than one active ADMIN role would already be
  -- breaking every interface insert in this database. Asserted here so the failure names the
  -- cause instead of surfacing as a cardinality error from a trigger.
  select count(*) into v_count from admin.role where role_code = 'ADMIN' and status = true;
  if v_count <> 1 then
    raise exception 'Expected exactly one active ADMIN role, found %. fn_auto_provision_admin_for_interface cannot function with %; nothing was changed.', v_count, v_count;
  end if;

  select count(*) into v_count from admin.role where role_code = 'FINADMIN' and status = true;
  if v_count = 0 then
    raise notice 'NOTE    no active FINADMIN role in this database -- ADMIN grants only.';
  else
    raise notice 'GRANT   % active FINADMIN role(s) will receive the canonical hierarchy alongside ADMIN.', v_count;
  end if;

  select count(*) into v_count from admin.privilege where privilege_code = 'FULL_ACCESS';
  if v_count <> 1 then
    raise exception 'Expected exactly one FULL_ACCESS privilege, found %. Nothing was changed.', v_count;
  end if;

  raise notice 'Preflight passed: MFIN application_id=%. Every module and interface identity resolved unambiguously.', v_app_id;
end $$;

-- ============================================================================
-- PART 3 -- Modules: rename the legacy ones in place, then create the genuinely new ones.
--
-- ⚠️ RENAME, NOT DELETE-AND-INSERT. application_interface.module_id, user_role.module_id and
--    every grant already point at these module_ids. A new row with the canonical code would
--    strand all of them under a module nobody can see.
-- ============================================================================

update admin.application_module m
set module_code        = t.module_code,
    module_name        = t.module_name,
    module_description = t.module_description,
    display_order      = t.display_order,
    is_navigable       = true,
    status             = true,
    updated_at         = now()
from tmp_mfin_module t
join admin.application app
  on app.application_code = 'MFIN' and app.status = true
where t.legacy_code is not null
  and m.application_id = app.application_id
  and m.module_code = t.legacy_code
  and m.status = true;

-- Converge a module that is already canonical -- an earlier apply, or a re-run. Same field set,
-- so a partially-converged row cannot survive with a stale name or order.
update admin.application_module m
set module_name        = t.module_name,
    module_description = t.module_description,
    display_order      = t.display_order,
    is_navigable       = true,
    status             = true,
    updated_at         = now()
from tmp_mfin_module t
join admin.application app
  on app.application_code = 'MFIN' and app.status = true
where m.application_id = app.application_id
  and m.module_code = t.module_code
  and m.status = true
  and (m.module_name is distinct from t.module_name
       or m.module_description is distinct from t.module_description
       or m.display_order is distinct from t.display_order
       or m.is_navigable is distinct from true);

insert into admin.application_module
  (application_id, module_code, module_name, module_description, parent_module_id, route,
   display_order, is_navigable, status)
select app.application_id, t.module_code, t.module_name, t.module_description, null, null,
       t.display_order, true, true
from tmp_mfin_module t
join admin.application app
  on app.application_code = 'MFIN' and app.status = true
where not exists (
  select 1 from admin.application_module m
  where m.application_id = app.application_id
    and m.module_code = t.module_code
    and m.status = true
);

-- ============================================================================
-- PART 4 -- The four Administration GROUP headings.
--
-- Inserted BEFORE the pages, because a page's parent_interface_id has to resolve to a row that
-- already exists. Splitting groups from pages is the whole reason this part is separate.
-- ============================================================================

insert into admin.application_interface
  (application_id, module_id, parent_interface_id, interface_code, interface_name,
   interface_description, interface_type, route, component_key, is_navigable, display_order, status)
select app.application_id, m.module_id, null, t.interface_code, t.interface_name,
       t.interface_description, t.interface_type, t.route, t.component_key, t.is_navigable,
       t.display_order, true
from tmp_mfin_interface t
join admin.application app
  on app.application_code = 'MFIN' and app.status = true
join admin.application_module m
  on m.application_id = app.application_id and m.module_code = t.module_code and m.status = true
where t.interface_type = 'GROUP'
  and not exists (
    select 1 from admin.application_interface ai
    where ai.application_id = app.application_id
      and ai.module_id = m.module_id
      and ai.interface_code = t.interface_code
  );

update admin.application_interface ai
set interface_name        = t.interface_name,
    interface_description = t.interface_description,
    interface_type        = t.interface_type,
    route                 = t.route,
    component_key         = t.component_key,
    is_navigable          = t.is_navigable,
    display_order         = t.display_order,
    parent_interface_id   = null,
    status                = true,
    updated_at            = now()
from tmp_mfin_interface t
join admin.application app
  on app.application_code = 'MFIN' and app.status = true
join admin.application_module m
  on m.application_id = app.application_id and m.module_code = t.module_code and m.status = true
where t.interface_type = 'GROUP'
  and ai.application_id = app.application_id
  and ai.module_id = m.module_id
  and ai.interface_code = t.interface_code
  and (ai.interface_name is distinct from t.interface_name
       or ai.interface_description is distinct from t.interface_description
       or ai.interface_type is distinct from t.interface_type
       or ai.route is distinct from t.route
       or ai.component_key is distinct from t.component_key
       or ai.is_navigable is distinct from t.is_navigable
       or ai.display_order is distinct from t.display_order
       or ai.parent_interface_id is distinct from null
       or ai.status is distinct from true);

-- ============================================================================
-- PART 5 -- Convert the four prototype interfaces IN PLACE.
--
-- ⚠️ THE INTERFACE_ID IS THE POINT. role_interface_privilege.interface_id and
--    user_role.interface_id both reference it. Deleting and re-inserting these four rows would
--    drop every administrator's assignment to the two invoice and two payment screens and then
--    silently rebuild only the ones PART 8 happens to cover. An UPDATE keeps the key and keeps
--    every grant, which is why the brief asks for a rename rather than a re-registration.
--
-- PART 2 has already proved each of these resolves to exactly one row, under the right module,
-- with no canonical twin.
--
-- The frontend survives this because MfinRequireInterface checks BOTH spellings through
-- interfaceCodeAliases() -- the four workspace pages still guard on the legacy codes, and would
-- otherwise lock out every holder the moment this statement ran. Those aliases stay for one
-- verification cycle (see section 14 of the brief) and are removed separately.
-- ============================================================================

update admin.application_interface ai
set interface_code        = t.interface_code,
    interface_name        = t.interface_name,
    interface_description = t.interface_description,
    interface_type        = t.interface_type,
    route                 = t.route,
    component_key         = t.component_key,
    is_navigable          = t.is_navigable,
    display_order         = t.display_order,
    parent_interface_id   = null,
    status                = true,
    updated_at            = now()
from tmp_mfin_interface t
join admin.application app
  on app.application_code = 'MFIN' and app.status = true
join admin.application_module m
  on m.application_id = app.application_id and m.module_code = t.module_code and m.status = true
where t.legacy_code is not null
  and ai.application_id = app.application_id
  and ai.module_id = m.module_id
  and ai.interface_code = t.legacy_code;

-- ============================================================================
-- PART 6 -- The pages: insert what is missing, converge what is there.
--
-- Runs after PART 5, so a converted prototype row already carries its canonical code and the
-- NOT EXISTS below finds it. Without that ordering this part would insert a second Customer
-- Invoice alongside the renamed one.
--
-- parent_interface_id resolves through a LEFT JOIN on the GROUP row PART 4 guaranteed exists.
-- LEFT, not inner: a page with parent_code null must still insert.
-- ============================================================================

insert into admin.application_interface
  (application_id, module_id, parent_interface_id, interface_code, interface_name,
   interface_description, interface_type, route, component_key, is_navigable, display_order, status)
select app.application_id, m.module_id, parent.interface_id, t.interface_code, t.interface_name,
       t.interface_description, t.interface_type, t.route, t.component_key, t.is_navigable,
       t.display_order, true
from tmp_mfin_interface t
join admin.application app
  on app.application_code = 'MFIN' and app.status = true
join admin.application_module m
  on m.application_id = app.application_id and m.module_code = t.module_code and m.status = true
left join admin.application_interface parent
  on t.parent_code is not null
 and parent.application_id = app.application_id
 and parent.module_id = m.module_id
 and parent.interface_code = t.parent_code
where t.interface_type = 'PAGE'
  and not exists (
    select 1 from admin.application_interface ai
    where ai.application_id = app.application_id
      and ai.module_id = m.module_id
      and ai.interface_code = t.interface_code
  );

update admin.application_interface ai
set interface_name        = t.interface_name,
    interface_description = t.interface_description,
    interface_type        = t.interface_type,
    route                 = t.route,
    component_key         = t.component_key,
    is_navigable          = t.is_navigable,
    display_order         = t.display_order,
    parent_interface_id   = parent.interface_id,
    status                = true,
    updated_at            = now()
from tmp_mfin_interface t
join admin.application app
  on app.application_code = 'MFIN' and app.status = true
join admin.application_module m
  on m.application_id = app.application_id and m.module_code = t.module_code and m.status = true
left join admin.application_interface parent
  on t.parent_code is not null
 and parent.application_id = app.application_id
 and parent.module_id = m.module_id
 and parent.interface_code = t.parent_code
where t.interface_type = 'PAGE'
  and ai.application_id = app.application_id
  and ai.module_id = m.module_id
  and ai.interface_code = t.interface_code
  and (ai.interface_name is distinct from t.interface_name
       or ai.interface_description is distinct from t.interface_description
       or ai.interface_type is distinct from t.interface_type
       or ai.route is distinct from t.route
       or ai.component_key is distinct from t.component_key
       or ai.is_navigable is distinct from t.is_navigable
       or ai.display_order is distinct from t.display_order
       or ai.parent_interface_id is distinct from parent.interface_id
       or ai.status is distinct from true);

-- ============================================================================
-- PART 7 -- Hide the CUSTOMERS / VENDORS security anchors.
--
-- ⚠️ ONE COLUMN. is_navigable = false and nothing else.
--
--    status stays true: an inactive interface is excluded from the grant loader, and
--    fn_has_interface_privilege_in_org resolves through the same grant model, so deactivating
--    these rows would revoke every read and write on customer and vendor.
--
--    The interface_id, the role_interface_privilege rows and the user_role rows are all left
--    exactly as Havi's migration created them. This statement cannot delete anything.
--
--    Effect on the sidebar: buildModuleNodes -> toPage() drops a PAGE with is_navigable false,
--    so Administration stops showing a second Customers and a second Vendors next to the
--    canonical Money In / Money Out ones. Effect on authorization: none whatsoever.
-- ============================================================================

update admin.application_interface ai
set is_navigable = false,
    updated_at   = now()
from tmp_mfin_anchor a
join admin.application app
  on app.application_code = 'MFIN' and app.status = true
where ai.application_id = app.application_id
  and ai.interface_code = a.interface_code
  and ai.is_navigable is distinct from false;

-- ============================================================================
-- PART 8 -- Grants for ADMIN and FINADMIN.
--
-- ── Why FULL_ACCESS on the GROUP rows too ───────────────────────────────────
--
-- The brief prefers READ for structural interfaces if the system has no established pattern.
-- It has one, and it is FULL_ACCESS: trg_auto_provision_admin_for_interface (20260909020000)
-- fires on every application_interface insert and unconditionally writes ADMIN + FULL_ACCESS +
-- ALLOW, GROUP rows included. Writing READ here would leave the four headings with two
-- conflicting grant rows for the same role and immediately disagree with the trigger. So this
-- follows the pattern the database already enforces. FULL_ACCESS expands to the four CRUD
-- privileges in expandFullAccess(), so hasPrivilege(code,'READ') is satisfied either way -- the
-- difference is bookkeeping, not access.
--
-- ── What this does NOT do ───────────────────────────────────────────────────
--
-- No user is created. No role is created. No grant reaches anyone who does not already hold an
-- active ADMIN or FINADMIN assignment. `authenticated` as a class gets nothing.
-- ============================================================================

-- 8a. Role-level grants. ON CONFLICT on (role_id, interface_id, privilege_id) -- the same
--     conflict target fn_auto_provision_admin_for_interface uses, which is what establishes that
--     this key exists. DO UPDATE rather than DO NOTHING so a previously revoked or DENYed grant
--     is restored to ALLOW/active instead of leaving a screen quietly unreachable.
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from tmp_mfin_interface t
join admin.application app
  on app.application_code = 'MFIN' and app.status = true
join admin.application_module m
  on m.application_id = app.application_id and m.module_code = t.module_code and m.status = true
join admin.application_interface ai
  on ai.application_id = app.application_id and ai.module_id = m.module_id
 and ai.interface_code = t.interface_code
cross join admin.role r
cross join admin.privilege p
where r.role_code in ('ADMIN', 'FINADMIN') and r.status = true
  and p.privilege_code = 'FULL_ACCESS'
on conflict (role_id, interface_id, privilege_id)
do update set effect = 'ALLOW', status = true;

-- 8b. Reactivate assignments belonging to CURRENT holders only.
--
-- ⚠️ Runs BEFORE 8c. The insert there is NOT EXISTS-guarded on
--    (user_id, organization_id, role_id, interface_id) regardless of status, so an inactive row
--    blocks its own replacement and the assignment would stay dead.
--
--    But "inactive" is also how access is REVOKED. Reactivating every inactive row would hand
--    these screens back to people whose access was deliberately removed. So this is restricted
--    to (user, organization, role) combinations that still hold at least one active assignment
--    under that role today. A former administrator has none, and is left exactly as they are.
--    This restores no revoked access; it can only return a current holder to what their still
--    active role already implies.
update admin.user_role ur
set status = true, updated_at = now()
from tmp_mfin_interface t
join admin.application app
  on app.application_code = 'MFIN' and app.status = true
join admin.application_module m
  on m.application_id = app.application_id and m.module_code = t.module_code and m.status = true
join admin.application_interface ai
  on ai.application_id = app.application_id and ai.module_id = m.module_id
 and ai.interface_code = t.interface_code
join (
  select distinct holder.user_id, holder.organization_id, holder.role_id
  from admin.user_role holder
  join admin.role hr
    on hr.role_id = holder.role_id and hr.role_code in ('ADMIN', 'FINADMIN') and hr.status = true
  where holder.status = true
) current_holder on true
where ur.interface_id = ai.interface_id
  and ur.role_id = current_holder.role_id
  and ur.user_id = current_holder.user_id
  and ur.organization_id = current_holder.organization_id
  and ur.status is distinct from true;

-- 8c. Insert the assignments that are genuinely absent, for current holders.
--
-- The organization/application/module/interface shape is the same one fn_assign_access and
-- 20260911133000 produce: one row per (user, role, organization, interface).
insert into admin.user_role
  (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
select distinct holder.user_id, holder.role_id, holder.organization_id,
       ai.application_id, ai.module_id, ai.interface_id, true
from tmp_mfin_interface t
join admin.application app
  on app.application_code = 'MFIN' and app.status = true
join admin.application_module m
  on m.application_id = app.application_id and m.module_code = t.module_code and m.status = true
join admin.application_interface ai
  on ai.application_id = app.application_id and ai.module_id = m.module_id
 and ai.interface_code = t.interface_code
join admin.user_role holder on holder.status = true
join admin.role r
  on r.role_id = holder.role_id and r.role_code in ('ADMIN', 'FINADMIN') and r.status = true
where not exists (
  select 1 from admin.user_role existing
  where existing.user_id = holder.user_id
    and existing.organization_id = holder.organization_id
    and existing.role_id = holder.role_id
    and existing.interface_id = ai.interface_id
);

-- ============================================================================
-- PART 9 -- Report, so applying this is self-verifying.
-- ============================================================================
do $$
declare
  r record;
  v_pages int;
  v_groups int;
  v_modules int;
begin
  select count(*) into v_modules
  from tmp_mfin_module t
  join admin.application app on app.application_code = 'MFIN' and app.status = true
  join admin.application_module m
    on m.application_id = app.application_id and m.module_code = t.module_code and m.status = true;

  select count(*) filter (where t.interface_type = 'PAGE'),
         count(*) filter (where t.interface_type = 'GROUP')
    into v_pages, v_groups
  from tmp_mfin_interface t
  join admin.application app on app.application_code = 'MFIN' and app.status = true
  join admin.application_module m
    on m.application_id = app.application_id and m.module_code = t.module_code and m.status = true
  join admin.application_interface ai
    on ai.application_id = app.application_id and ai.module_id = m.module_id
   and ai.interface_code = t.interface_code and ai.status = true;

  raise notice '--- MFIN navigation registered: % modules, % GROUP headings, % pages ---', v_modules, v_groups, v_pages;

  if v_modules <> 7 then raise exception 'Expected 7 canonical MFIN modules after apply, found %.', v_modules; end if;
  if v_groups <> 4 then raise exception 'Expected 4 Administration GROUP rows after apply, found %.', v_groups; end if;
  if v_pages <> 35 then raise exception 'Expected 35 canonical MFIN pages after apply, found %.', v_pages; end if;

  for r in
    select m.display_order as mo, m.module_code, ai.display_order as io,
           ai.interface_code, ai.interface_type, coalesce(ai.route, '-') as route,
           coalesce(ai.component_key, '-') as component_key, ai.is_navigable
    from tmp_mfin_interface t
    join admin.application app on app.application_code = 'MFIN' and app.status = true
    join admin.application_module m
      on m.application_id = app.application_id and m.module_code = t.module_code and m.status = true
    join admin.application_interface ai
      on ai.application_id = app.application_id and ai.module_id = m.module_id
     and ai.interface_code = t.interface_code
    order by m.display_order, ai.display_order, ai.interface_code
  loop
    raise notice '  % % / % % [%] % -> %', r.mo, r.module_code, r.io, r.interface_code,
      r.interface_type, r.route, r.component_key;
  end loop;

  for r in
    select ai.interface_id, ai.interface_code, ai.is_navigable, ai.status
    from admin.application_interface ai
    join admin.application app on app.application_id = ai.application_id
    join tmp_mfin_anchor a on a.interface_code = ai.interface_code
    where app.application_code = 'MFIN'
  loop
    raise notice '  ANCHOR interface_id=% % is_navigable=% status=% (RLS permission anchor, hidden from the sidebar, grants untouched)',
      r.interface_id, r.interface_code, r.is_navigable, r.status;
  end loop;
end $$;

commit;

notify pgrst, 'reload schema';
