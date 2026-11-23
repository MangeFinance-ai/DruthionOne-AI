-- Druthion One -- verification for the full MFIN navigation registration (20260912100000).
--
-- ============================================================================
-- WHAT THIS PROVES
-- ============================================================================
-- Facts about the DATABASE that the Vitest suite cannot reach. The TypeScript contract test
-- (src/features/mfin/mfin-navigation-registration.test.ts) proves the other half -- that every
-- component_key this migration writes resolves to a compiled component. Together they close the
-- loop: this file says the rows are right, that file says the rows point at real screens.
--
-- Seven modules in the stated order. Exactly 35 canonical PAGE rows and exactly 4 GROUP rows,
-- each with the right module, parent, code, name, route, component_key, order, type,
-- navigability and status. CUSTOMERS and VENDORS still present, still granted, and no longer
-- navigable.
--
-- ============================================================================
-- IDENTITY
-- ============================================================================
-- Matches the migration and rollback exactly: neither interface_code nor module_code is known
-- to be unique, so every assertion resolves through
--
--     MFIN application_id  +  module_id  +  interface_code
--
-- and module identity is compared by ID, never re-derived from a code.
--
-- ============================================================================
-- WHAT IS DELIBERATELY NOT A FAILURE
-- ============================================================================
-- Extra MFIN interfaces beyond the canonical 35. The two hidden security anchors are exactly
-- that, and a later migration may add more legitimately. Assertion H reports them as a NOTICE
-- and only fails if one is both outside the canonical set AND navigable AND routed -- i.e. a row
-- that would appear in the sidebar without this file knowing about it.
--
-- ⚠️ The legacy COA module. "Exactly seven canonical modules" means the seven in
--    tmp_mfin_module, not "seven MFIN modules in total". A live inspection found COA
--    (module_id 5, 'Chart of Accounts') empty of interfaces and assignments, and the decision
--    was to leave it entirely alone rather than rename it -- so it survives this migration by
--    design and an eighth row is the expected state, not a defect. It is invisible in the
--    sidebar because buildMfinNavigation() drops any module with no reachable page. Assertion B2
--    holds the two things that actually matter about it: that it is a DIFFERENT module_id from
--    MFIN_ACCOUNTING, and that it still owns nothing.
--
-- HOW TO RUN
--   psql "<session pooler connection string>" -v ON_ERROR_STOP=1 -f mfin_full_navigation_test.sql
--
-- Changes nothing. The only writes are to session-local temporary tables, and the script ends
-- in ROLLBACK.

\set ON_ERROR_STOP on

begin;

create temporary table tmp_mfin_module (
  module_code   text primary key,
  module_name   text not null,
  display_order integer not null
) on commit drop;

insert into tmp_mfin_module values
  ('MFIN_DASHBOARD',  'Dashboard',      10),
  ('MFIN_MONEY_IN',   'Money In',       20),
  ('MFIN_MONEY_OUT',  'Money Out',      30),
  ('MFIN_ACCOUNTING', 'Accounting',     40),
  ('MFIN_REPORTING',  'Reporting',      50),
  ('MFIN_DOCUMENTS',  'Documents',      60),
  ('MFIN_ADMIN',      'Administration', 70);

create temporary table tmp_mfin_interface (
  module_code    text not null,
  interface_code text primary key,
  parent_code    text,
  interface_name text not null,
  interface_type text not null,
  route          text,
  component_key  text,
  is_navigable   boolean not null,
  display_order  integer not null
) on commit drop;

insert into tmp_mfin_interface values
  ('MFIN_DASHBOARD', 'MFIN_DASHBOARD', null, 'Dashboard', 'PAGE', '/mfin', 'mfin.dashboard', true, 10),

  ('MFIN_MONEY_IN', 'MFIN_MI_CUSTOMER',    null, 'Customer',         'PAGE', '/mfin/money-in/customers',   'mfin.money_in.customers',   true, 10),
  ('MFIN_MONEY_IN', 'MFIN_MI_INVOICE',     null, 'Customer Invoice', 'PAGE', '/mfin/money-in/invoices',    'mfin.money_in.invoices',    true, 20),
  ('MFIN_MONEY_IN', 'MFIN_MI_PAYMENT',     null, 'Payment',          'PAGE', '/mfin/money-in/payments',    'mfin.money_in.payments',    true, 30),
  ('MFIN_MONEY_IN', 'MFIN_MI_RECEIPT',     null, 'Receipt',          'PAGE', '/mfin/money-in/receipts',    'mfin.money_in.receipts',    true, 40),
  ('MFIN_MONEY_IN', 'MFIN_MI_COLLECTIONS', null, 'Collections',      'PAGE', '/mfin/money-in/collections', 'mfin.money_in.collections', true, 50),

  ('MFIN_MONEY_OUT', 'MFIN_MO_VENDOR',  null, 'Vendor',         'PAGE', '/mfin/money-out/vendors',  'mfin.money_out.vendors',  true, 10),
  ('MFIN_MONEY_OUT', 'MFIN_MO_INVOICE', null, 'Vendor Invoice', 'PAGE', '/mfin/money-out/invoices', 'mfin.money_out.invoices', true, 20),
  ('MFIN_MONEY_OUT', 'MFIN_MO_PAYMENT', null, 'Payment',        'PAGE', '/mfin/money-out/payments', 'mfin.money_out.payments', true, 30),
  ('MFIN_MONEY_OUT', 'MFIN_MO_RECEIPT', null, 'Receipt',        'PAGE', '/mfin/money-out/receipts', 'mfin.money_out.receipts', true, 40),
  ('MFIN_MONEY_OUT', 'MFIN_MO_EXPENSE', null, 'Expense',        'PAGE', '/mfin/money-out/expenses', 'mfin.money_out.expenses', true, 50),

  ('MFIN_ACCOUNTING', 'MFIN_ACC_JOURNAL', null, 'Journal Entries', 'PAGE', '/mfin/accounting/journal-entries', 'mfin.accounting.journal_entries', true, 10),
  ('MFIN_ACCOUNTING', 'MFIN_ACC_BATCH',   null, 'Posting Batches', 'PAGE', '/mfin/accounting/posting-batches', 'mfin.accounting.posting_batches', true, 20),
  ('MFIN_ACCOUNTING', 'MFIN_ACC_LEDGER',  null, 'General Ledger',  'PAGE', '/mfin/accounting/general-ledger',  'mfin.accounting.general_ledger',  true, 30),

  ('MFIN_REPORTING', 'MFIN_RPT_TB',     null, 'Trial Balance',    'PAGE', '/mfin/reporting/trial-balance',    'mfin.reporting.trial_balance',    true, 10),
  ('MFIN_REPORTING', 'MFIN_RPT_BS',     null, 'Balance Sheet',    'PAGE', '/mfin/reporting/balance-sheet',    'mfin.reporting.balance_sheet',    true, 20),
  ('MFIN_REPORTING', 'MFIN_RPT_IS',     null, 'Income Statement', 'PAGE', '/mfin/reporting/income-statement', 'mfin.reporting.income_statement', true, 30),
  ('MFIN_REPORTING', 'MFIN_RPT_AR',     null, 'AR Aging',         'PAGE', '/mfin/reporting/ar-aging',         'mfin.reporting.ar_aging',         true, 40),
  ('MFIN_REPORTING', 'MFIN_RPT_AP',     null, 'AP Aging',         'PAGE', '/mfin/reporting/ap-aging',         'mfin.reporting.ap_aging',         true, 50),
  ('MFIN_REPORTING', 'MFIN_RPT_MARGIN', null, 'Project Margin',   'PAGE', '/mfin/reporting/project-margin',   'mfin.reporting.project_margin',   true, 60),

  ('MFIN_DOCUMENTS', 'MFIN_DOC_VAULT', null, 'Document Vault', 'PAGE', '/mfin/documents', 'mfin.documents.vault', true, 10),

  ('MFIN_ADMIN', 'MFIN_ADM_GRP_DELIVERY',   null, 'Delivery Setup',   'GROUP', null, null, false, 10),
  ('MFIN_ADMIN', 'MFIN_ADM_GRP_ACCOUNTING', null, 'Accounting Setup', 'GROUP', null, null, false, 20),
  ('MFIN_ADMIN', 'MFIN_ADM_GRP_TAX',        null, 'Tax Setup',        'GROUP', null, null, false, 30),
  ('MFIN_ADMIN', 'MFIN_ADM_GRP_FINANCE',    null, 'Finance Settings', 'GROUP', null, null, false, 40),

  ('MFIN_ADMIN', 'MFIN_ADM_PROJECT',    'MFIN_ADM_GRP_DELIVERY',   'Projects',           'PAGE', '/mfin/administration/projects',           'mfin.administration.projects',           true, 10),
  ('MFIN_ADMIN', 'MFIN_ADM_ENTITY',     'MFIN_ADM_GRP_ACCOUNTING', 'Legal Entities',     'PAGE', '/mfin/administration/legal-entities',     'mfin.administration.legal_entities',     true, 10),
  ('MFIN_ADMIN', 'MFIN_ADM_LOCATION',   'MFIN_ADM_GRP_ACCOUNTING', 'Locations',          'PAGE', '/mfin/administration/locations',          'mfin.administration.locations',          true, 20),
  ('MFIN_ADMIN', 'MFIN_ADM_BOOK',       'MFIN_ADM_GRP_ACCOUNTING', 'Accounting Books',   'PAGE', '/mfin/administration/accounting-books',   'mfin.administration.accounting_books',   true, 30),
  ('MFIN_ADMIN', 'MFIN_ADM_COA',        'MFIN_ADM_GRP_ACCOUNTING', 'Chart of Accounts',  'PAGE', '/mfin/administration/chart-of-accounts',  'mfin.administration.chart_of_accounts',  true, 40),
  ('MFIN_ADMIN', 'MFIN_ADM_PERIOD',     'MFIN_ADM_GRP_ACCOUNTING', 'Fiscal & Periods',   'PAGE', '/mfin/administration/fiscal-periods',     'mfin.administration.fiscal_periods',     true, 50),
  ('MFIN_ADMIN', 'MFIN_ADM_TAX_REGIME', 'MFIN_ADM_GRP_TAX',        'Tax Regimes',        'PAGE', '/mfin/administration/tax-regimes',        'mfin.administration.tax_regimes',        true, 10),
  ('MFIN_ADMIN', 'MFIN_ADM_TAX_JURIS',  'MFIN_ADM_GRP_TAX',        'Tax Jurisdictions',  'PAGE', '/mfin/administration/tax-jurisdictions',  'mfin.administration.tax_jurisdictions',  true, 20),
  ('MFIN_ADMIN', 'MFIN_ADM_TAX_CAT',    'MFIN_ADM_GRP_TAX',        'Tax Categories',     'PAGE', '/mfin/administration/tax-categories',     'mfin.administration.tax_categories',     true, 30),
  ('MFIN_ADMIN', 'MFIN_ADM_TAX_RATE',   'MFIN_ADM_GRP_TAX',        'Tax Rates',          'PAGE', '/mfin/administration/tax-rates',          'mfin.administration.tax_rates',          true, 40),
  ('MFIN_ADMIN', 'MFIN_ADM_CURRENCY',   'MFIN_ADM_GRP_FINANCE',    'Currencies',         'PAGE', '/mfin/administration/currencies',         'mfin.administration.currencies',         true, 10),
  ('MFIN_ADMIN', 'MFIN_ADM_PAYTERM',    'MFIN_ADM_GRP_FINANCE',    'Payment Terms',      'PAGE', '/mfin/administration/payment-terms',      'mfin.administration.payment_terms',      true, 20),
  ('MFIN_ADMIN', 'MFIN_ADM_CODELIST',   'MFIN_ADM_GRP_FINANCE',    'Code Lists',         'PAGE', '/mfin/administration/code-lists',         'mfin.administration.code_lists',         true, 30),
  ('MFIN_ADMIN', 'MFIN_ADM_SEQUENCE',   'MFIN_ADM_GRP_FINANCE',    'Document Numbering', 'PAGE', '/mfin/administration/document-numbering', 'mfin.administration.document_numbering', true, 40);

do $$
declare
  v_app_id bigint;
  v_count int;
  v_groups int;
  v_detail text;
  r record;
begin
  select count(*) into v_count from druthion_test.application where application_code = 'MFIN' and status = true;
  if v_count <> 1 then raise exception 'FAIL: expected one active MFIN application, found %.', v_count; end if;
  select application_id into v_app_id from druthion_test.application where application_code = 'MFIN' and status = true;

  -- ============================================================ A. the seven modules
  -- Asserted FIRST. Every later assertion resolves interfaces through these module_ids, so a
  -- missing or duplicated module would make the counts below describe the wrong rows.
  for r in
    select t.module_code, t.module_name, t.display_order,
           (select count(*) from druthion_test.application_module m
             where m.application_id = v_app_id and m.status = true and m.module_code = t.module_code) as n
    from tmp_mfin_module t order by t.display_order
  loop
    if r.n = 0 then
      raise exception 'FAIL: module % was never registered.', r.module_code;
    elsif r.n > 1 then
      raise exception 'FAIL: module % resolves to % active rows -- registration is not idempotent.', r.module_code, r.n;
    end if;
  end loop;
  raise notice 'PASS  all seven canonical MFIN modules resolve to exactly one active row each';

  select count(*), string_agg(format('%s: name=%s (expected %s), display_order=%s (expected %s), is_navigable=%s',
                                     m.module_code, m.module_name, t.module_name,
                                     m.display_order, t.display_order, m.is_navigable), '; ')
    into v_count, v_detail
  from tmp_mfin_module t
  join druthion_test.application_module m
    on m.application_id = v_app_id and m.status = true and m.module_code = t.module_code
  where m.module_name is distinct from t.module_name
     or m.display_order is distinct from t.display_order
     or m.is_navigable is not true;

  if v_count > 0 then
    raise exception 'FAIL: % module(s) carry a wrong name, display_order or navigability: %', v_count, v_detail;
  end if;
  raise notice 'PASS  module names, ordering (10/20/30/40/50/60/70) and navigability are correct';

  -- ============================================================ B. no RENAMED legacy code survives
  -- A leftover MIN00001 alongside MFIN_MONEY_IN would mean the rename did not happen and a
  -- parallel hierarchy was created instead -- the exact outcome the convergence exists to avoid.
  --
  -- ⚠️ COA IS NOT IN THIS LIST. It was never renamed. A live inspection found module_id 5,
  --    'Chart of Accounts', with zero interfaces and zero assignments, and the decision was to
  --    leave it entirely alone -- so its continued existence is the CORRECT state and failing on
  --    it would fail a passing database. MFIN_ACCOUNTING is a separate, newly created module,
  --    which assertion B2 checks is genuinely distinct from it.
  select count(*), string_agg(m.module_code, ', ') into v_count, v_detail
  from druthion_test.application_module m
  where m.application_id = v_app_id and m.status = true
    and m.module_code in ('MIN00001', 'MOUT00001', 'ADMIN');

  if v_count > 0 then
    raise exception 'FAIL: renamed legacy MFIN module code(s) still active after convergence: %. A parallel hierarchy exists.', v_detail;
  end if;
  raise notice 'PASS  no renamed legacy module code (MIN00001/MOUT00001/ADMIN) survives';

  -- ============================================================ B2. COA is untouched and separate
  -- Two distinct claims, because they fail for different reasons: that COA and MFIN_ACCOUNTING
  -- are different rows (a rename would have made them one), and that COA still owns nothing (if
  -- it ever acquires an interface it stops being invisible and starts being a second Accounting
  -- in the sidebar). Absent COA is not a failure -- a fresh database has no legacy modules.
  select count(*) into v_count
  from druthion_test.application_module m
  where m.application_id = v_app_id and m.module_code = 'COA';

  if v_count = 0 then
    raise notice 'NOTE  no legacy COA module in this database -- nothing to leave alone.';
  else
    if exists (
      select 1
      from druthion_test.application_module coa
      join druthion_test.application_module acc on acc.module_id = coa.module_id
      where coa.application_id = v_app_id and coa.module_code = 'COA' and acc.module_code = 'MFIN_ACCOUNTING'
    ) then
      raise exception 'FAIL: COA and MFIN_ACCOUNTING are the same module_id. COA was renamed; it was to be left untouched and MFIN_ACCOUNTING created fresh.';
    end if;

    select count(*) into v_count
    from druthion_test.application_interface ai
    join druthion_test.application_module m on m.module_id = ai.module_id
    where m.application_id = v_app_id and m.module_code = 'COA';

    if v_count > 0 then
      raise exception 'FAIL: legacy COA now owns % interface(s). It was empty and must stay empty -- an empty module is invisible in the sidebar, a populated one is a duplicate Accounting.', v_count;
    end if;
    raise notice 'PASS  legacy COA still exists, is a different module_id from MFIN_ACCOUNTING, and owns no interfaces';
  end if;

  -- ============================================================ C. every expected row resolves, exactly once
  for r in
    select t.interface_code, t.module_code,
           (select count(*) from druthion_test.application_interface ai
             where ai.application_id = v_app_id and ai.module_id = m.module_id
               and ai.interface_code = t.interface_code) as n
    from tmp_mfin_interface t
    join druthion_test.application_module m
      on m.application_id = v_app_id and m.status = true and m.module_code = t.module_code
  loop
    if r.n = 0 then
      raise exception 'FAIL: % is missing under module % -- it was never registered.', r.interface_code, r.module_code;
    elsif r.n > 1 then
      raise exception 'FAIL: % appears % times under module % -- registration is not idempotent.', r.interface_code, r.n, r.module_code;
    end if;
  end loop;
  raise notice 'PASS  each expected (module, code) tuple resolves to exactly one row';

  -- ============================================================ D. the counts
  -- The mapping above is asserted against itself first. A typo that dropped a row from the
  -- declaration would otherwise make every count below agree with a short list and pass.
  select count(*) filter (where t.interface_type = 'PAGE'),
         count(*) filter (where t.interface_type = 'GROUP')
    into v_count, v_groups
  from tmp_mfin_interface t;
  if v_count <> 35 then raise exception 'FAIL: this test file itself declares % pages, not 35.', v_count; end if;
  if v_groups <> 4 then raise exception 'FAIL: this test file itself declares % groups, not 4.', v_groups; end if;

  select count(*) into v_count
  from tmp_mfin_interface t
  join druthion_test.application_module m
    on m.application_id = v_app_id and m.status = true and m.module_code = t.module_code
  join druthion_test.application_interface ai
    on ai.application_id = v_app_id and ai.module_id = m.module_id and ai.interface_code = t.interface_code
  where t.interface_type = 'PAGE' and ai.interface_type = 'PAGE' and ai.status = true;
  if v_count <> 35 then raise exception 'FAIL: expected 35 active canonical PAGE rows, found %.', v_count; end if;
  raise notice 'PASS  exactly 35 canonical PAGE interfaces exist and are active';

  select count(*) into v_count
  from tmp_mfin_interface t
  join druthion_test.application_module m
    on m.application_id = v_app_id and m.status = true and m.module_code = t.module_code
  join druthion_test.application_interface ai
    on ai.application_id = v_app_id and ai.module_id = m.module_id and ai.interface_code = t.interface_code
  where t.interface_type = 'GROUP' and ai.interface_type = 'GROUP' and ai.status = true;
  if v_count <> 4 then raise exception 'FAIL: expected 4 active Administration GROUP rows, found %.', v_count; end if;
  raise notice 'PASS  exactly 4 Administration GROUP rows exist and are active';

  -- ============================================================ E. every field, row by row
  -- Compared per row against the mapping, never as a set: a set comparison of routes still
  -- passes with two screens holding each other's route.
  select count(*), string_agg(format('%s: type=%s/%s name=%s/%s route=%s/%s key=%s/%s order=%s/%s nav=%s/%s status=%s',
                                     ai.interface_code,
                                     ai.interface_type, t.interface_type,
                                     ai.interface_name, t.interface_name,
                                     coalesce(ai.route, '<null>'), coalesce(t.route, '<null>'),
                                     coalesce(ai.component_key, '<null>'), coalesce(t.component_key, '<null>'),
                                     ai.display_order, t.display_order,
                                     ai.is_navigable, t.is_navigable,
                                     ai.status), '; ')
    into v_count, v_detail
  from tmp_mfin_interface t
  join druthion_test.application_module m
    on m.application_id = v_app_id and m.status = true and m.module_code = t.module_code
  join druthion_test.application_interface ai
    on ai.application_id = v_app_id and ai.module_id = m.module_id and ai.interface_code = t.interface_code
  where ai.interface_type is distinct from t.interface_type
     or ai.interface_name  is distinct from t.interface_name
     or ai.route           is distinct from t.route
     or ai.component_key   is distinct from t.component_key
     or ai.display_order   is distinct from t.display_order
     or ai.is_navigable    is distinct from t.is_navigable
     or ai.status          is not true;

  if v_count > 0 then
    raise exception 'FAIL: % interface(s) carry a wrong field (actual/expected): %', v_count, v_detail;
  end if;
  raise notice 'PASS  every interface carries its own expected type, name, route, component_key, order, navigability and status';

  -- ============================================================ E2. each module's exact contents
  -- Not "contains at least" -- EXACTLY. Assertion C proves each expected row is present, and E
  -- proves each carries the right fields; neither notices a row that should not be in a module
  -- at all. MFIN_ACCOUNTING is the one this was written for: it is a NEW module, and a new
  -- module that quietly inherited something would be the visible symptom of the rename this
  -- migration deliberately does not do.
  for r in
    select t.module_code,
           (select string_agg(ai.interface_code, ', ' order by ai.interface_code)
              from druthion_test.application_interface ai
             where ai.application_id = v_app_id and ai.module_id = m.module_id
               and ai.interface_code not in (select interface_code from tmp_mfin_interface)
               and ai.interface_code not in ('CUSTOMERS', 'VENDORS')) as strays
    from (select distinct module_code from tmp_mfin_interface) t
    join druthion_test.application_module m
      on m.application_id = v_app_id and m.status = true and m.module_code = t.module_code
  loop
    if r.strays is not null then
      raise exception 'FAIL: module % holds interface(s) outside the canonical set: %', r.module_code, r.strays;
    end if;
  end loop;

  -- Called out on its own, because "Accounting holds exactly its three pages" is the specific
  -- claim the COA decision rests on.
  select count(*), string_agg(ai.interface_code, ', ' order by ai.interface_code) into v_count, v_detail
  from druthion_test.application_interface ai
  join druthion_test.application_module m on m.module_id = ai.module_id
  where m.application_id = v_app_id and m.module_code = 'MFIN_ACCOUNTING' and m.status = true;

  if v_count <> 3 or v_detail <> 'MFIN_ACC_BATCH, MFIN_ACC_JOURNAL, MFIN_ACC_LEDGER' then
    raise exception 'FAIL: MFIN_ACCOUNTING must hold exactly MFIN_ACC_JOURNAL, MFIN_ACC_BATCH and MFIN_ACC_LEDGER. It holds % row(s): %', v_count, coalesce(v_detail, '<none>');
  end if;
  raise notice 'PASS  MFIN_ACCOUNTING holds exactly its three pages, and no module holds a stray';

  -- ============================================================ F. the GROUP hierarchy
  -- parent_interface_id must point at the RIGHT heading, resolved by id -- not merely be
  -- non-null. A page under the wrong heading renders in the wrong place and this is the only
  -- assertion that would notice.
  select count(*), string_agg(format('%s parent=%s expected=%s', t.interface_code,
                                     coalesce(actual_parent.interface_code, '<null>'),
                                     coalesce(t.parent_code, '<null>')), '; ')
    into v_count, v_detail
  from tmp_mfin_interface t
  join druthion_test.application_module m
    on m.application_id = v_app_id and m.status = true and m.module_code = t.module_code
  join druthion_test.application_interface ai
    on ai.application_id = v_app_id and ai.module_id = m.module_id and ai.interface_code = t.interface_code
  left join druthion_test.application_interface actual_parent
    on actual_parent.interface_id = ai.parent_interface_id
  left join druthion_test.application_interface expected_parent
    on t.parent_code is not null
   and expected_parent.application_id = v_app_id
   and expected_parent.module_id = m.module_id
   and expected_parent.interface_code = t.parent_code
  where ai.parent_interface_id is distinct from expected_parent.interface_id;

  if v_count > 0 then
    raise exception 'FAIL: % interface(s) sit under the wrong parent: %', v_count, v_detail;
  end if;
  raise notice 'PASS  all fourteen Administration pages sit under their expected GROUP heading, and nothing else has a parent';

  -- ============================================================ G. the security anchors
  -- Present, active, non-navigable, and their grants intact. Each clause is a separate failure
  -- because they mean different things: missing means the RLS policies have no anchor, active
  -- means the policies still resolve, navigable means a duplicate Customers appears in the
  -- sidebar, and no grants means nobody can read the customer table at all.
  for r in
    select code from unnest(array['CUSTOMERS', 'VENDORS']) as code
  loop
    select count(*) into v_count
    from druthion_test.application_interface ai
    where ai.application_id = v_app_id and ai.interface_code = r.code;

    if v_count = 0 then
      raise exception 'FAIL: security anchor % no longer exists. The customer/vendor RLS policies reference this interface_code -- every read and write on those tables is now refused.', r.code;
    elsif v_count > 1 then
      raise exception 'FAIL: security anchor % resolves to % rows.', r.code, v_count;
    end if;

    select count(*) into v_count
    from druthion_test.application_interface ai
    where ai.application_id = v_app_id and ai.interface_code = r.code
      and ai.status = true and ai.is_navigable = false;

    if v_count <> 1 then
      raise exception 'FAIL: security anchor % must be status=true AND is_navigable=false. Inactive revokes the RLS grants; navigable puts a duplicate % entry in the Administration sidebar.', r.code, r.code;
    end if;

    select count(*) into v_count
    from druthion_test.role_interface_privilege rip
    join druthion_test.application_interface ai on ai.interface_id = rip.interface_id
    where ai.application_id = v_app_id and ai.interface_code = r.code and rip.status = true;

    if v_count = 0 then
      raise exception 'FAIL: security anchor % has no active role_interface_privilege rows. Its grants were removed.', r.code;
    end if;
    raise notice 'PASS  anchor % present, active, hidden, with % active role grant(s)', r.code, v_count;
  end loop;

  -- ============================================================ H. unexpected navigable rows
  -- A NOTICE for anything extra, a FAILURE only for something that would actually show up in
  -- the sidebar without this file knowing about it -- routed, navigable, active and outside the
  -- canonical set. The anchors are excluded because G already asserts their exact state.
  select count(*), string_agg(format('%s (route=%s)', ai.interface_code, coalesce(ai.route, '<null>')), ', ')
    into v_count, v_detail
  from druthion_test.application_interface ai
  where ai.application_id = v_app_id
    and ai.status = true
    and ai.is_navigable = true
    and ai.route is not null
    and ai.interface_code not in (select interface_code from tmp_mfin_interface)
    and ai.interface_code not in ('CUSTOMERS', 'VENDORS');

  if v_count > 0 then
    raise exception 'FAIL: % MFIN interface(s) outside the canonical 35 are navigable and routed and will appear in the sidebar: %. Either add them here or hide them.', v_count, v_detail;
  end if;

  select count(*), string_agg(ai.interface_code, ', ') into v_count, v_detail
  from druthion_test.application_interface ai
  where ai.application_id = v_app_id
    and ai.interface_code not in (select interface_code from tmp_mfin_interface)
    and ai.interface_code not in ('CUSTOMERS', 'VENDORS');

  if v_count > 0 then
    raise notice 'NOTE  % MFIN interface(s) exist outside the canonical set and the two anchors: %. None is navigable+routed, so none reaches the sidebar.', v_count, v_detail;
  else
    raise notice 'PASS  no MFIN interface exists outside the canonical 35 plus the two hidden anchors';
  end if;

  -- ============================================================ I. ADMIN / FINADMIN grants
  -- Every canonical row must carry an active ALLOW grant for each active administrative role.
  -- Reported per role, and FINADMIN's absence is not a failure -- some environments have only
  -- ADMIN, and the migration says so at apply time.
  for r in
    select role_id, role_code from druthion_test.role
    where role_code in ('ADMIN', 'FINADMIN') and status = true
  loop
    select count(*), string_agg(t.interface_code, ', ') into v_count, v_detail
    from tmp_mfin_interface t
    join druthion_test.application_module m
      on m.application_id = v_app_id and m.status = true and m.module_code = t.module_code
    join druthion_test.application_interface ai
      on ai.application_id = v_app_id and ai.module_id = m.module_id and ai.interface_code = t.interface_code
    where not exists (
      select 1 from druthion_test.role_interface_privilege rip
      where rip.role_id = r.role_id and rip.interface_id = ai.interface_id
        and rip.effect = 'ALLOW' and rip.status = true
    );

    if v_count > 0 then
      raise exception 'FAIL: role % is missing an active ALLOW grant on % canonical interface(s): %', r.role_code, v_count, v_detail;
    end if;
    raise notice 'PASS  role % holds an active ALLOW grant on all 39 canonical rows (35 pages + 4 groups)', r.role_code;
  end loop;

  -- ============================================================ J. the Dashboard is reachable
  -- Called out separately because /mfin depends on it: without an active granted MFIN_DASHBOARD
  -- row the landing route falls back to the first authorized business page, which looks like
  -- the migration worked and is the one symptom nobody reports as a bug.
  select count(*) into v_count
  from druthion_test.application_module m
  join druthion_test.application_interface ai
    on ai.application_id = v_app_id and ai.module_id = m.module_id and ai.interface_code = 'MFIN_DASHBOARD'
  join druthion_test.role_interface_privilege rip on rip.interface_id = ai.interface_id and rip.effect = 'ALLOW' and rip.status = true
  join druthion_test.role rl on rl.role_id = rip.role_id and rl.role_code = 'ADMIN' and rl.status = true
  where m.application_id = v_app_id and m.module_code = 'MFIN_DASHBOARD' and m.status = true
    and ai.status = true and ai.is_navigable = true and ai.route = '/mfin' and ai.component_key = 'mfin.dashboard';

  if v_count <> 1 then
    raise exception 'FAIL: MFIN_DASHBOARD is not registered, routed at /mfin and granted to ADMIN. /mfin will keep using the landing fallback.';
  end if;
  raise notice 'PASS  MFIN_DASHBOARD is registered at /mfin, navigable and granted -- the landing fallback is no longer needed';
end $$;

-- The registered navigation, in the order the sidebar will draw it.
select m.display_order as module_order, m.module_code, m.module_name,
       ai.display_order as page_order, ai.interface_code, ai.interface_name,
       ai.interface_type, coalesce(parent.interface_code, '-') as parent_code,
       coalesce(ai.route, '-') as route, coalesce(ai.component_key, '-') as component_key,
       ai.is_navigable, ai.status
from tmp_mfin_interface t
join druthion_test.application app on app.application_code = 'MFIN' and app.status = true
join druthion_test.application_module m
  on m.application_id = app.application_id and m.module_code = t.module_code and m.status = true
join druthion_test.application_interface ai
  on ai.application_id = app.application_id and ai.module_id = m.module_id and ai.interface_code = t.interface_code
left join druthion_test.application_interface parent on parent.interface_id = ai.parent_interface_id
order by m.display_order, coalesce(parent.display_order, ai.display_order), ai.display_order, ai.interface_code;

-- The hidden anchors, for the record.
select ai.interface_id, ai.interface_code, ai.is_navigable, ai.status,
       (select count(*) from druthion_test.role_interface_privilege rip
         where rip.interface_id = ai.interface_id and rip.status = true) as active_role_grants,
       (select count(*) from druthion_test.user_role ur
         where ur.interface_id = ai.interface_id and ur.status = true) as active_assignments
from druthion_test.application_interface ai
join druthion_test.application app on app.application_id = ai.application_id
where app.application_code = 'MFIN' and ai.interface_code in ('CUSTOMERS', 'VENDORS')
order by ai.interface_code;

do $$ begin raise notice '--- MFIN full navigation registration verified ---'; end $$;

rollback;
