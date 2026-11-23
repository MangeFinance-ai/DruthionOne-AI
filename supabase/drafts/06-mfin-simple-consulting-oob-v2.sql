-- =====================================================================
-- MFIN — Simple Consulting OOB configuration (v2)
-- Target schema: druthion_test
--
-- This file supersedes/extends 05-mfin-it-consulting-oob-seed.sql.
-- It is split into three parts:
--   PART A — one-time, idempotent SCHEMA MIGRATION (new columns/tables/
--            triggers). Run this once per database, not per organization.
--   PART B — one-time, idempotent GLOBAL reference seed (currencies,
--            code_list definitions, additional countries). Also run once.
--   PART C — a reusable, idempotent PROVISIONING FUNCTION you call once
--            per organization/legal entity that already exist. It clones
--            the Simple Consulting COA into that legal entity's own
--            chart_of_accounts and seeds all org-scoped reference data.
--
-- None of this touches RLS, grants, roles, or user_role — that is the
-- separate multi-org access work already scoped elsewhere. Run on a
-- test clone first.
-- =====================================================================


-- =====================================================================
-- PART A — SCHEMA MIGRATION (idempotent)
-- =====================================================================

-- A1. Posting-rule flags on account. Existing allow_posting is preserved
--     (true = a leaf account transactions can hit at all). New
--     allow_manual_posting = false for accounts that must only be
--     touched by a subledger process (A/R, A/P, Undeposited Funds,
--     Suspense), even though allow_posting may be true for them.
ALTER TABLE druthion_test.account
  ADD COLUMN IF NOT EXISTS allow_manual_posting     boolean NOT NULL DEFAULT true,
  ADD COLUMN IF NOT EXISTS customer_required        boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS vendor_required          boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS project_required         boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS department_required      boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS resource_required        boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS tax_code_required        boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS reconciliation_required  boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS control_account          boolean NOT NULL DEFAULT false;

-- A2. Country-scoping for code_value, so a payment method (or any other
--     list) can be marked universal (NULL) or restricted to one country
--     pack (e.g. UPI/NEFT/RTGS/IMPS only show for India).
ALTER TABLE druthion_test.code_value
  ADD COLUMN IF NOT EXISTS country_id bigint REFERENCES druthion_test.country(country_id);

-- A3. Products/Services catalog — deliberately separate from
--     chart_of_accounts. Each item points at default revenue/COGS
--     accounts but is not itself a ledger account.
CREATE TABLE IF NOT EXISTS druthion_test.service_item (
  id                        uuid NOT NULL DEFAULT gen_random_uuid(),
  organization_id           bigint NOT NULL,
  item_code                 text NOT NULL,
  item_name                 text NOT NULL,
  unit_code                 text NOT NULL,          -- e.g. HOUR, DAY, MONTH, PROJECT, EACH, LICENSE-MONTH
  billing_model_code        text NOT NULL,           -- e.g. TM, FIXED, RECURRING, USAGE, RESALE, PASS_THROUGH
  default_revenue_account_id uuid,
  default_cogs_account_id   uuid,
  project_required          boolean NOT NULL DEFAULT true,
  status                    text NOT NULL DEFAULT 'ACTIVE',
  created_at                timestamptz NOT NULL DEFAULT now(),
  created_by                uuid NOT NULL,
  updated_at                timestamptz NOT NULL DEFAULT now(),
  updated_by                uuid NOT NULL,
  CONSTRAINT service_item_pkey PRIMARY KEY (id),
  CONSTRAINT service_item_org_code_key UNIQUE (organization_id, item_code),
  CONSTRAINT fk_service_item_organization FOREIGN KEY (organization_id) REFERENCES druthion_test.organization(organization_id),
  CONSTRAINT fk_service_item_revenue_account FOREIGN KEY (default_revenue_account_id) REFERENCES druthion_test.account(id),
  CONSTRAINT fk_service_item_cogs_account FOREIGN KEY (default_cogs_account_id) REFERENCES druthion_test.account(id)
);

-- A4. Multi-currency activation per legal entity. legal_entity keeps its
--     single functional_currency_code; this table lists every currency
--     that legal entity is allowed to transact/invoice in.
CREATE TABLE IF NOT EXISTS druthion_test.legal_entity_currency (
  id               uuid NOT NULL DEFAULT gen_random_uuid(),
  legal_entity_id  uuid NOT NULL,
  currency_code    character NOT NULL,
  is_functional    boolean NOT NULL DEFAULT false,
  status           text NOT NULL DEFAULT 'ACTIVE',
  created_at       timestamptz NOT NULL DEFAULT now(),
  created_by       uuid NOT NULL,
  updated_at       timestamptz NOT NULL DEFAULT now(),
  updated_by       uuid NOT NULL,
  CONSTRAINT legal_entity_currency_pkey PRIMARY KEY (id),
  CONSTRAINT legal_entity_currency_key UNIQUE (legal_entity_id, currency_code),
  CONSTRAINT fk_lec_legal_entity FOREIGN KEY (legal_entity_id) REFERENCES druthion_test.legal_entity(id),
  CONSTRAINT fk_lec_currency FOREIGN KEY (currency_code) REFERENCES druthion_test.currency(currency_code)
);

-- A5. Auto-calculate due_date from invoice_date + payment_term.due_days
--     whenever the caller leaves due_date null. Does not override an
--     explicitly supplied due_date (manual overrides stay possible).
CREATE OR REPLACE FUNCTION druthion_test.fn_set_invoice_due_date()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = druthion_test, pg_temp
AS $$
DECLARE
  v_due_days integer;
BEGIN
  IF NEW.due_date IS NULL THEN
    SELECT due_days INTO v_due_days
    FROM druthion_test.payment_term
    WHERE id = NEW.payment_term_id;

    IF v_due_days IS NULL THEN
      RAISE EXCEPTION 'payment_term % not found; cannot derive due_date', NEW.payment_term_id;
    END IF;

    NEW.due_date := NEW.invoice_date + v_due_days;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_ar_invoice_due_date ON druthion_test.ar_invoice;
CREATE TRIGGER trg_ar_invoice_due_date
  BEFORE INSERT ON druthion_test.ar_invoice
  FOR EACH ROW EXECUTE FUNCTION druthion_test.fn_set_invoice_due_date();

DROP TRIGGER IF EXISTS trg_ap_invoice_due_date ON druthion_test.ap_invoice;
CREATE TRIGGER trg_ap_invoice_due_date
  BEFORE INSERT ON druthion_test.ap_invoice
  FOR EACH ROW EXECUTE FUNCTION druthion_test.fn_set_invoice_due_date();

-- A6. Lock down the two new tables the same way user_organization was
--     locked down in your earlier rehearsal — RLS on, no default grants.
--     Add real policies alongside your actual RLS rollout; this only
--     prevents them from being open-by-default in the meantime.
ALTER TABLE druthion_test.service_item ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON druthion_test.service_item FROM PUBLIC, anon, authenticated;

ALTER TABLE druthion_test.legal_entity_currency ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON druthion_test.legal_entity_currency FROM PUBLIC, anon, authenticated;


-- =====================================================================
-- PART B — GLOBAL REFERENCE SEED (idempotent, run once)
-- =====================================================================

DO $$
DECLARE
  v_actor_uuid uuid;
BEGIN
  -- Reuse whichever bootstrapped operator already exists; global rows
  -- still need a non-null created_by.
  SELECT auth_user_id INTO v_actor_uuid
  FROM druthion_test.app_user
  WHERE auth_user_id IS NOT NULL
  ORDER BY user_id
  LIMIT 1;

  IF v_actor_uuid IS NULL THEN
    RAISE EXCEPTION 'No app_user with a linked auth_user_id exists yet. Bootstrap the platform operator first.';
  END IF;

  -- Currencies (platform ISO currencies; activation happens per legal
  -- entity via legal_entity_currency, not here).
  INSERT INTO druthion_test.currency (currency_code, currency_name, currency_symbol, decimal_places, status, created_by, updated_by)
  SELECT 'USD', 'US Dollar', '$', 2, 'ACTIVE', v_actor_uuid, v_actor_uuid
  WHERE NOT EXISTS (SELECT 1 FROM druthion_test.currency WHERE currency_code = 'USD');

  INSERT INTO druthion_test.currency (currency_code, currency_name, currency_symbol, decimal_places, status, created_by, updated_by)
  SELECT 'INR', 'Indian Rupee', '₹', 2, 'ACTIVE', v_actor_uuid, v_actor_uuid
  WHERE NOT EXISTS (SELECT 1 FROM druthion_test.currency WHERE currency_code = 'INR');

  -- India, for tax_regime.country_id / tax_jurisdiction.country_id use.
  INSERT INTO druthion_test.country (country_code, country_name, status)
  SELECT 'IN', 'India', true
  WHERE NOT EXISTS (SELECT 1 FROM druthion_test.country WHERE country_code = 'IN');

  -- code_list definitions — shared list *definitions* only. Values are
  -- seeded per organization in PART C so orgs can extend/hide their own
  -- copies without touching another org's list.
  INSERT INTO druthion_test.code_list (list_code, list_name, status, created_by, updated_by)
  SELECT v.list_code, v.list_name, 'ACTIVE', v_actor_uuid, v_actor_uuid
  FROM (VALUES
    ('DEPARTMENT',        'Department / Cost Center'),
    ('PROJECT_TYPE',      'Project Type'),
    ('PROJECT_STATUS',    'Project Lifecycle Status'),
    ('PROJECT_PHASE',     'Project Phase'),
    ('BILLING_SCHEDULE',  'Billing Schedule'),
    ('CUSTOMER_TYPE',     'Customer Type'),
    ('CUSTOMER_CREDIT_STATUS', 'Customer Credit Status'),
    ('CONTACT_ROLE',      'Contact Role'),
    ('BILLING_MODEL',     'Billing Model'),
    ('VENDOR_TYPE',       'Vendor Type'),
    ('VENDOR_STATUS',     'Vendor Status'),
    ('TAX_CLASSIFICATION','Tax Classification'),
    ('DOCUMENT_TYPE',     'Document Type'),
    ('PAYMENT_METHOD',    'Payment Method'),
    ('DIMENSION_TYPE',    'Accounting Dimension Type')
  ) AS v(list_code, list_name)
  WHERE NOT EXISTS (SELECT 1 FROM druthion_test.code_list c WHERE c.list_code = v.list_code);

  RAISE NOTICE 'Global reference seed complete.';
END $$;


-- =====================================================================
-- PART C — PROVISIONING FUNCTION (idempotent, callable per organization)
-- =====================================================================
-- Assumes the organization, legal_entity, and accounting_book already
-- exist (created via your normal onboarding flow / the earlier
-- 05-...-seed.sql pattern). This function clones the Simple Consulting
-- COA into that legal entity's own chart_of_accounts and seeds all
-- org-scoped reference data. Safe to call again later: it never updates
-- or reactivates a row that already exists, it only fills in what's
-- missing.
--
-- NOTE ON SECURITY DEFINER: left as SECURITY INVOKER below so it runs
-- with the caller's own privileges/RLS. Only mark it SECURITY DEFINER
-- once you've pinned search_path (already done here) and added an
-- explicit caller-authorization check — do not do that blind.
-- =====================================================================

CREATE OR REPLACE FUNCTION druthion_test.fn_provision_mfin_simple_consulting(
  p_organization_id  bigint,
  p_legal_entity_id  uuid,
  p_accounting_book_id uuid,
  p_actor_uuid       uuid,
  p_country_code     text DEFAULT 'US'   -- 'US' or 'IN' — which tax/payment-method pack to also seed
)
RETURNS void
LANGUAGE plpgsql
SET search_path = druthion_test, pg_temp
AS $$
DECLARE
  v_country_id       bigint;
  v_coa_id           uuid;
  v_code_list_id     uuid;
  v_tax_regime_id    uuid;
  v_tax_jurisdiction_id uuid;
BEGIN
  -- Guard: organization, legal entity, accounting book must already exist
  -- and agree with each other.
  IF NOT EXISTS (
    SELECT 1 FROM druthion_test.legal_entity le
    WHERE le.id = p_legal_entity_id AND le.organization_id = p_organization_id
  ) THEN
    RAISE EXCEPTION 'legal_entity % does not belong to organization %', p_legal_entity_id, p_organization_id;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM druthion_test.accounting_book ab
    WHERE ab.id = p_accounting_book_id AND ab.legal_entity_id = p_legal_entity_id
  ) THEN
    RAISE EXCEPTION 'accounting_book % does not belong to legal_entity %', p_accounting_book_id, p_legal_entity_id;
  END IF;

  SELECT country_id INTO v_country_id FROM druthion_test.country WHERE country_code = p_country_code;
  IF v_country_id IS NULL THEN
    RAISE EXCEPTION 'country_code % not found. Seed it first.', p_country_code;
  END IF;

  ----------------------------------------------------------------------
  -- 1. Chart of accounts — clone only if this legal entity has none yet
  ----------------------------------------------------------------------
  SELECT id INTO v_coa_id
  FROM druthion_test.chart_of_accounts
  WHERE legal_entity_id = p_legal_entity_id AND coa_code = 'SIMPLE-IT-CONSULTING';

  IF v_coa_id IS NULL THEN
    INSERT INTO druthion_test.chart_of_accounts (
      organization_id, legal_entity_id, coa_code, coa_name, status, created_by, updated_by
    ) VALUES (
      p_organization_id, p_legal_entity_id, 'SIMPLE-IT-CONSULTING', 'Simple IT Consulting Chart of Accounts',
      'ACTIVE', p_actor_uuid, p_actor_uuid
    )
    RETURNING id INTO v_coa_id;

    CREATE TEMP TABLE tmp_coa (
      account_code text PRIMARY KEY,
      account_name text,
      account_type_code text,
      normal_balance_code text,
      allow_posting boolean,
      parent_code text
    ) ON COMMIT DROP;

    -- Top-level groups
    INSERT INTO tmp_coa VALUES
      ('MONEY_IN',    'Money In',                            'REVENUE_GROUP',      'CREDIT', false, NULL),
      ('MONEY_OUT',   'Money Out',                            'EXPENSE_GROUP',      'DEBIT',  false, NULL),
      ('BS_CONTROL',  'Balance Sheet and Control Accounts',   'BALANCE_SHEET_GROUP','DEBIT',  false, NULL);

    -- ---- Balance sheet / control accounts (under BS_CONTROL) ----
    INSERT INTO tmp_coa VALUES
      ('1000','Cash and Cash Equivalents','ASSET','DEBIT',false,'BS_CONTROL'),
      ('1010','Operating Bank Account','ASSET','DEBIT',true,'1000'),
      ('1040','Undeposited Funds','ASSET','DEBIT',true,'1000'),
      ('1100','Accounts Receivable','ASSET','DEBIT',true,'BS_CONTROL'),
      ('1120','Unbilled Receivables / Accrued Revenue','ASSET','DEBIT',true,'BS_CONTROL'),
      ('1140','Reimbursable Expenses Receivable','ASSET','DEBIT',true,'BS_CONTROL'),
      ('1200','Prepaid Expenses','ASSET','DEBIT',true,'BS_CONTROL'),
      ('1300','Input Tax Recoverable','ASSET','DEBIT',true,'BS_CONTROL'),
      ('2000','Accounts Payable','LIABILITY','CREDIT',true,'BS_CONTROL'),
      ('2110','Unearned / Deferred Revenue','LIABILITY','CREDIT',true,'BS_CONTROL'),
      ('2120','Sales Tax Payable','LIABILITY','CREDIT',true,'BS_CONTROL'),
      ('2140','Withholding Tax Payable','LIABILITY','CREDIT',true,'BS_CONTROL'),
      ('2200','Payroll Payable','LIABILITY','CREDIT',true,'BS_CONTROL'),
      ('2990','Suspense / Unidentified Receipts','LIABILITY','CREDIT',true,'BS_CONTROL'),
      ('3000','Owner Capital / Common Equity','EQUITY','CREDIT',true,'BS_CONTROL'),
      ('3100','Retained Earnings','EQUITY','CREDIT',true,'BS_CONTROL'),
      ('3200','Current-Year Earnings','EQUITY','CREDIT',false,'BS_CONTROL');

    -- ---- Money In / revenue (under MONEY_IN) ----
    INSERT INTO tmp_coa VALUES
      ('4010','Time & Materials Consulting Revenue','REVENUE','CREDIT',true,'MONEY_IN'),
      ('4020','Fixed-Price Project Revenue','REVENUE','CREDIT',true,'MONEY_IN'),
      ('4030','Implementation and Configuration Revenue','REVENUE','CREDIT',true,'MONEY_IN'),
      ('4050','Staff Augmentation Revenue','REVENUE','CREDIT',true,'MONEY_IN'),
      ('4060','Offshore Delivery Services Revenue','REVENUE','CREDIT',true,'MONEY_IN'),
      ('4110','Managed Support and Helpdesk Revenue','REVENUE','CREDIT',true,'MONEY_IN'),
      ('4120','Monitoring and Operations Revenue','REVENUE','CREDIT',true,'MONEY_IN'),
      ('4130','Maintenance and Support Revenue','REVENUE','CREDIT',true,'MONEY_IN'),
      ('4200','Training and Enablement Revenue','REVENUE','CREDIT',true,'MONEY_IN'),
      ('4300','Software License and SaaS Resale Revenue','REVENUE','CREDIT',true,'MONEY_IN'),
      ('4310','Hardware Resale Revenue','REVENUE','CREDIT',true,'MONEY_IN'),
      ('4320','Cloud Hosting and Usage Resale Revenue','REVENUE','CREDIT',true,'MONEY_IN'),
      ('4400','Client-Reimbursed Expense Revenue','REVENUE','CREDIT',true,'MONEY_IN');

    -- ---- Money Out / cost of revenue (under MONEY_OUT) ----
    INSERT INTO tmp_coa VALUES
      ('5010','Billable Employee Labor','COST_OF_REVENUE','DEBIT',true,'MONEY_OUT'),
      ('5020','Direct Project Payroll Taxes and Benefits','COST_OF_REVENUE','DEBIT',true,'MONEY_OUT'),
      ('5030','Subcontractor and Freelance Costs','COST_OF_REVENUE','DEBIT',true,'MONEY_OUT'),
      ('5040','Offshore Delivery Partner Costs','COST_OF_REVENUE','DEBIT',true,'MONEY_OUT'),
      ('5100','Billable Third-Party Infrastructure','COST_OF_REVENUE','DEBIT',true,'MONEY_OUT'),
      ('5110','Resold Software and License Costs','COST_OF_REVENUE','DEBIT',true,'MONEY_OUT'),
      ('5120','Resold Hardware Costs','COST_OF_REVENUE','DEBIT',true,'MONEY_OUT'),
      ('5200','Client-Reimbursable Travel and Lodging','COST_OF_REVENUE','DEBIT',true,'MONEY_OUT'),
      ('5210','Other Client-Reimbursable Expenses','COST_OF_REVENUE','DEBIT',true,'MONEY_OUT');

    -- ---- Money Out / operating expenses (under MONEY_OUT) ----
    INSERT INTO tmp_coa VALUES
      ('6000','Non-Billable Salaries and Wages','EXPENSE','DEBIT',true,'MONEY_OUT'),
      ('6010','Employer Payroll Taxes','EXPENSE','DEBIT',true,'MONEY_OUT'),
      ('6020','Employee Benefits and Insurance','EXPENSE','DEBIT',true,'MONEY_OUT'),
      ('6030','Recruiting and Background Checks','EXPENSE','DEBIT',true,'MONEY_OUT'),
      ('6040','Training and Certifications','EXPENSE','DEBIT',true,'MONEY_OUT'),
      ('6050','Immigration and Visa Expenses','EXPENSE','DEBIT',true,'MONEY_OUT'),
      ('6060','Employee Recognition and Welfare','EXPENSE','DEBIT',true,'MONEY_OUT'),
      ('6100','Internal Cloud Hosting and DevOps','EXPENSE','DEBIT',true,'MONEY_OUT'),
      ('6110','Internal Software and SaaS Subscriptions','EXPENSE','DEBIT',true,'MONEY_OUT'),
      ('6120','IT Equipment and Small Hardware','EXPENSE','DEBIT',true,'MONEY_OUT'),
      ('6130','Repairs and Maintenance','EXPENSE','DEBIT',true,'MONEY_OUT'),
      ('6140','Cybersecurity and Compliance Tools','EXPENSE','DEBIT',true,'MONEY_OUT'),
      ('6200','Sales Commissions','EXPENSE','DEBIT',true,'MONEY_OUT'),
      ('6210','Marketing and Advertising','EXPENSE','DEBIT',true,'MONEY_OUT'),
      ('6300','Professional Fees (Legal, Accounting, Consulting)','EXPENSE','DEBIT',true,'MONEY_OUT'),
      ('6330','Insurance — General and Professional Liability','EXPENSE','DEBIT',true,'MONEY_OUT'),
      ('6400','Rent, Utilities and Facilities','EXPENSE','DEBIT',true,'MONEY_OUT'),
      ('6500','Non-Billable Travel and Meals','EXPENSE','DEBIT',true,'MONEY_OUT'),
      ('6600','Bank and Wire Fees','EXPENSE','DEBIT',true,'MONEY_OUT'),
      ('6900','Miscellaneous Operating Expense','EXPENSE','DEBIT',true,'MONEY_OUT');

    CREATE TEMP TABLE tmp_account_ids (account_code text PRIMARY KEY, id uuid) ON COMMIT DROP;

    WITH ins AS (
      INSERT INTO druthion_test.account (
        chart_of_accounts_id, account_code, account_name, account_type_code,
        normal_balance_code, allow_posting, status, created_by, updated_by
      )
      SELECT v_coa_id, account_code, account_name, account_type_code,
             normal_balance_code, allow_posting, 'ACTIVE', p_actor_uuid, p_actor_uuid
      FROM tmp_coa
      RETURNING account_code, id
    )
    INSERT INTO tmp_account_ids (account_code, id)
    SELECT account_code, id FROM ins;

    UPDATE druthion_test.account a
    SET parent_account_id = parent_ids.id
    FROM tmp_coa c
    JOIN tmp_account_ids child_ids ON child_ids.account_code = c.account_code
    JOIN tmp_account_ids parent_ids ON parent_ids.account_code = c.parent_code
    WHERE a.id = child_ids.id AND c.parent_code IS NOT NULL;

    -- Posting-rule flags, applied by category rather than row-by-row
    UPDATE druthion_test.account SET control_account = true, allow_manual_posting = false
      WHERE chart_of_accounts_id = v_coa_id AND allow_posting = false; -- group headers

    UPDATE druthion_test.account SET control_account = true, allow_manual_posting = false, reconciliation_required = true
      WHERE chart_of_accounts_id = v_coa_id AND account_code IN ('1100','2000','1040','2990');

    UPDATE druthion_test.account SET reconciliation_required = true
      WHERE chart_of_accounts_id = v_coa_id AND account_code = '1010';

    UPDATE druthion_test.account SET customer_required = true
      WHERE chart_of_accounts_id = v_coa_id AND (account_code = '1100' OR (account_type_code = 'REVENUE' AND allow_posting));

    UPDATE druthion_test.account SET vendor_required = true
      WHERE chart_of_accounts_id = v_coa_id AND account_code = '2000';

    UPDATE druthion_test.account SET project_required = true
      WHERE chart_of_accounts_id = v_coa_id AND account_type_code IN ('REVENUE','COST_OF_REVENUE') AND allow_posting;

    UPDATE druthion_test.account SET department_required = true
      WHERE chart_of_accounts_id = v_coa_id AND account_type_code = 'EXPENSE' AND allow_posting;

    UPDATE druthion_test.account SET resource_required = true
      WHERE chart_of_accounts_id = v_coa_id AND account_code IN ('5010','5020');

    UPDATE druthion_test.account SET tax_code_required = true
      WHERE chart_of_accounts_id = v_coa_id AND account_code IN ('1300','2120','2140');

    RAISE NOTICE 'Chart of accounts SIMPLE-IT-CONSULTING created for legal_entity %', p_legal_entity_id;
  ELSE
    RAISE NOTICE 'Chart of accounts SIMPLE-IT-CONSULTING already exists for legal_entity % — skipped, not modified.', p_legal_entity_id;
  END IF;

  ----------------------------------------------------------------------
  -- 2. Payment terms
  ----------------------------------------------------------------------
  INSERT INTO druthion_test.payment_term (organization_id, term_code, term_name, due_days, status, created_by, updated_by)
  SELECT p_organization_id, v.term_code, v.term_name, v.due_days, 'ACTIVE', p_actor_uuid, p_actor_uuid
  FROM (VALUES
    ('DUE_ON_RECEIPT','Due on Receipt',0),
    ('NET7','Net 7 Days',7),
    ('NET15','Net 15 Days',15),
    ('NET30','Net 30 Days',30),
    ('NET45','Net 45 Days',45),
    ('NET60','Net 60 Days',60),
    ('NET90','Net 90 Days',90)
  ) AS v(term_code, term_name, due_days)
  WHERE NOT EXISTS (
    SELECT 1 FROM druthion_test.payment_term pt
    WHERE pt.organization_id = p_organization_id AND pt.term_code = v.term_code
  );

  ----------------------------------------------------------------------
  -- 3. Products/Services catalog — mapped to the COA just created
  ----------------------------------------------------------------------
  INSERT INTO druthion_test.service_item (
    organization_id, item_code, item_name, unit_code, billing_model_code,
    default_revenue_account_id, default_cogs_account_id, project_required, status, created_by, updated_by
  )
  SELECT p_organization_id, v.item_code, v.item_name, v.unit_code, v.billing_model_code,
         rev.id, cogs.id, v.project_required, 'ACTIVE', p_actor_uuid, p_actor_uuid
  FROM (VALUES
    ('SVC-CONSULT-HR','Consulting Services — Hourly','HOUR','TM','4010','5010',true),
    ('SVC-FIXED','Fixed-Price Consulting Project','PROJECT','FIXED','4020','5010',true),
    ('SVC-IMPLEMENT','Implementation / Configuration','PROJECT','FIXED','4030','5010',true),
    ('TRN-DAY','Instructor-Led Training','DAY','FIXED','4200','5010',false),
    ('SVC-STAFF-AUG','Staff Augmentation','MONTH','TM','4050','5010',true),
    ('MSP-BASIC','Managed Services — Basic','MONTH','RECURRING','4110','5030',true),
    ('SVC-MONITOR','Monitoring / Operations Service','MONTH','RECURRING','4120','5030',true),
    ('SVC-MAINT','Application Maintenance','MONTH','RECURRING','4130','5030',true),
    ('LIC-MONTH','SaaS / Software License — Monthly','LICENSE-MONTH','RESALE','4300','5110',false),
    ('HW-RESALE','Hardware Resale','EACH','RESALE','4310','5120',false),
    ('CLOUD-PASS','Cloud Usage Pass-Through','ACTUAL','USAGE','4320','5100',true),
    ('EXP-REIMB','Reimbursable Project Expense','ACTUAL','PASS_THROUGH','4400','5200',true)
  ) AS v(item_code, item_name, unit_code, billing_model_code, revenue_code, cogs_code, project_required)
  JOIN druthion_test.chart_of_accounts coa ON coa.legal_entity_id = p_legal_entity_id AND coa.coa_code = 'SIMPLE-IT-CONSULTING'
  JOIN druthion_test.account rev  ON rev.chart_of_accounts_id = coa.id AND rev.account_code = v.revenue_code
  JOIN druthion_test.account cogs ON cogs.chart_of_accounts_id = coa.id AND cogs.account_code = v.cogs_code
  WHERE NOT EXISTS (
    SELECT 1 FROM druthion_test.service_item si
    WHERE si.organization_id = p_organization_id AND si.item_code = v.item_code
  );

  ----------------------------------------------------------------------
  -- 4. Multi-currency activation for this legal entity
  ----------------------------------------------------------------------
  INSERT INTO druthion_test.legal_entity_currency (legal_entity_id, currency_code, is_functional, status, created_by, updated_by)
  SELECT p_legal_entity_id, le.functional_currency_code, true, 'ACTIVE', p_actor_uuid, p_actor_uuid
  FROM druthion_test.legal_entity le
  WHERE le.id = p_legal_entity_id
    AND NOT EXISTS (
      SELECT 1 FROM druthion_test.legal_entity_currency lec
      WHERE lec.legal_entity_id = p_legal_entity_id AND lec.currency_code = le.functional_currency_code
    );

  INSERT INTO druthion_test.legal_entity_currency (legal_entity_id, currency_code, is_functional, status, created_by, updated_by)
  SELECT p_legal_entity_id, v.currency_code, false, 'ACTIVE', p_actor_uuid, p_actor_uuid
  FROM (VALUES ('USD'), ('INR')) AS v(currency_code)
  WHERE NOT EXISTS (
    SELECT 1 FROM druthion_test.legal_entity_currency lec
    WHERE lec.legal_entity_id = p_legal_entity_id AND lec.currency_code = v.currency_code
  );

  ----------------------------------------------------------------------
  -- 5. Tax pack — universal treatments + one country pack
  ----------------------------------------------------------------------
  IF p_country_code = 'US' THEN
    INSERT INTO druthion_test.tax_regime (organization_id, regime_code, regime_name, country_id, regime_type_code, status, created_by, updated_by)
    SELECT p_organization_id, 'US_SALES_TAX', 'US Sales Tax', v_country_id, 'SALES_TAX', 'ACTIVE', p_actor_uuid, p_actor_uuid
    WHERE NOT EXISTS (SELECT 1 FROM druthion_test.tax_regime WHERE organization_id = p_organization_id AND regime_code = 'US_SALES_TAX')
    RETURNING id INTO v_tax_regime_id;

  ELSIF p_country_code = 'IN' THEN
    INSERT INTO druthion_test.tax_regime (organization_id, regime_code, regime_name, country_id, regime_type_code, status, created_by, updated_by)
    SELECT p_organization_id, 'IN_GST', 'India GST', v_country_id, 'GST', 'ACTIVE', p_actor_uuid, p_actor_uuid
    WHERE NOT EXISTS (SELECT 1 FROM druthion_test.tax_regime WHERE organization_id = p_organization_id AND regime_code = 'IN_GST')
    RETURNING id INTO v_tax_regime_id;
  END IF;

  IF v_tax_regime_id IS NOT NULL THEN
    -- tax_jurisdiction requires state_id/city_id NOT NULL; using the
    -- organization's own location as the jurisdiction root until that
    -- constraint is relaxed (see chat notes).
    INSERT INTO druthion_test.tax_jurisdiction (
      tax_regime_id, jurisdiction_code, jurisdiction_name, jurisdiction_level_code,
      country_id, state_id, city_id, status, created_by, updated_by
    )
    SELECT v_tax_regime_id, p_country_code || '_DEFAULT', p_country_code || ' Default Jurisdiction', 'COUNTRY',
           v_country_id, o.state_id, o.city_id, 'ACTIVE', p_actor_uuid, p_actor_uuid
    FROM druthion_test.organization o
    WHERE o.organization_id = p_organization_id
      AND NOT EXISTS (
        SELECT 1 FROM druthion_test.tax_jurisdiction tj
        WHERE tj.tax_regime_id = v_tax_regime_id AND tj.jurisdiction_code = p_country_code || '_DEFAULT'
      )
    RETURNING id INTO v_tax_jurisdiction_id;

    INSERT INTO druthion_test.tax_category (tax_regime_id, category_code, category_name, recoverable, status, created_by, updated_by)
    SELECT v_tax_regime_id, v.category_code, v.category_name, v.recoverable, 'ACTIVE', p_actor_uuid, p_actor_uuid
    FROM (VALUES
      ('TAXABLE_SERVICES','Taxable Services',false),
      ('EXEMPT_SERVICES','Exempt / Out of Scope',false),
      ('ZERO_RATED','Zero-Rated / Export',true)
    ) AS v(category_code, category_name, recoverable)
    WHERE NOT EXISTS (
      SELECT 1 FROM druthion_test.tax_category tc
      WHERE tc.tax_regime_id = v_tax_regime_id AND tc.category_code = v.category_code
    );
  END IF;

  ----------------------------------------------------------------------
  -- 6. Org-scoped lookup values (code_value), keyed to code_list from PART B
  ----------------------------------------------------------------------

  -- Small helper pattern repeated per list; each block is guarded so a
  -- rerun (or a second call for a second country pack) never duplicates.

  -- DEPARTMENT
  SELECT id INTO v_code_list_id FROM druthion_test.code_list WHERE list_code = 'DEPARTMENT';
  INSERT INTO druthion_test.code_value (code_list_id, organization_id, value_code, value_label, display_order, status, created_by, updated_by)
  SELECT v_code_list_id, p_organization_id, v.code, v.label, v.ord, 'ACTIVE', p_actor_uuid, p_actor_uuid
  FROM (VALUES
    ('CC-EXEC','Executive / Leadership',10),('CC-DELIVERY','Consulting Delivery',20),
    ('CC-PMO','Project / Program Management Office',30),('CC-SALES','Sales and Business Development',40),
    ('CC-MKTG','Marketing',50),('CC-SUPPORT','Customer Support / Managed Services',60),
    ('CC-FINADMIN','Finance and Administration',70),('CC-HR','HR / People Operations',80),
    ('CC-IT','Internal IT and Security',90)
  ) AS v(code, label, ord)
  WHERE NOT EXISTS (SELECT 1 FROM druthion_test.code_value cv WHERE cv.code_list_id = v_code_list_id AND cv.organization_id = p_organization_id AND cv.value_code = v.code);

  -- PROJECT_TYPE
  SELECT id INTO v_code_list_id FROM druthion_test.code_list WHERE list_code = 'PROJECT_TYPE';
  INSERT INTO druthion_test.code_value (code_list_id, organization_id, value_code, value_label, display_order, status, created_by, updated_by)
  SELECT v_code_list_id, p_organization_id, v.code, v.label, v.ord, 'ACTIVE', p_actor_uuid, p_actor_uuid
  FROM (VALUES
    ('TM','Time & Materials',10),('FIXED','Fixed Price',20),('MILESTONE','Milestone-Based',30),
    ('MSP','Managed Services / Retainer',40),('STAFFAUG','Staff Augmentation',50),
    ('SUPPORT','Support and Maintenance',60),('PRESALES','Presales / Proof of Concept',70)
  ) AS v(code, label, ord)
  WHERE NOT EXISTS (SELECT 1 FROM druthion_test.code_value cv WHERE cv.code_list_id = v_code_list_id AND cv.organization_id = p_organization_id AND cv.value_code = v.code);

  -- PROJECT_STATUS
  SELECT id INTO v_code_list_id FROM druthion_test.code_list WHERE list_code = 'PROJECT_STATUS';
  INSERT INTO druthion_test.code_value (code_list_id, organization_id, value_code, value_label, display_order, status, created_by, updated_by)
  SELECT v_code_list_id, p_organization_id, v.code, v.label, v.ord, 'ACTIVE', p_actor_uuid, p_actor_uuid
  FROM (VALUES
    ('DRAFT','Draft',10),('PROPOSED','Proposed',20),('APPROVED','Approved',30),('PLANNED','Planned',40),
    ('ACTIVE','Active',50),('ON_HOLD','On Hold',60),('COMPLETED','Completed',70),
    ('CANCELLED','Cancelled',80),('ARCHIVED','Archived',90)
  ) AS v(code, label, ord)
  WHERE NOT EXISTS (SELECT 1 FROM druthion_test.code_value cv WHERE cv.code_list_id = v_code_list_id AND cv.organization_id = p_organization_id AND cv.value_code = v.code);

  -- PROJECT_PHASE
  SELECT id INTO v_code_list_id FROM druthion_test.code_list WHERE list_code = 'PROJECT_PHASE';
  INSERT INTO druthion_test.code_value (code_list_id, organization_id, value_code, value_label, display_order, status, created_by, updated_by)
  SELECT v_code_list_id, p_organization_id, v.code, v.label, v.ord, 'ACTIVE', p_actor_uuid, p_actor_uuid
  FROM (VALUES
    ('DISCOVERY','Discovery',10),('REQUIREMENTS','Requirements',20),('DESIGN','Design',30),
    ('BUILD','Build / Configure',40),('TEST','Test / UAT',50),('DEPLOY','Deploy / Go-Live',60),
    ('HYPERCARE','Hypercare',70),('CLOSEOUT','Closeout',80)
  ) AS v(code, label, ord)
  WHERE NOT EXISTS (SELECT 1 FROM druthion_test.code_value cv WHERE cv.code_list_id = v_code_list_id AND cv.organization_id = p_organization_id AND cv.value_code = v.code);

  -- BILLING_SCHEDULE
  SELECT id INTO v_code_list_id FROM druthion_test.code_list WHERE list_code = 'BILLING_SCHEDULE';
  INSERT INTO druthion_test.code_value (code_list_id, organization_id, value_code, value_label, display_order, status, created_by, updated_by)
  SELECT v_code_list_id, p_organization_id, v.code, v.label, v.ord, 'ACTIVE', p_actor_uuid, p_actor_uuid
  FROM (VALUES
    ('WEEKLY','Weekly',10),('BIWEEKLY','Biweekly',20),('MONTHLY','Monthly',30),('QUARTERLY','Quarterly',40),
    ('MILESTONE','Milestone',50),('ON_COMPLETION','On Completion',60),('USAGE','Usage-Based',70),('MANUAL','Manual / Ad Hoc',80)
  ) AS v(code, label, ord)
  WHERE NOT EXISTS (SELECT 1 FROM druthion_test.code_value cv WHERE cv.code_list_id = v_code_list_id AND cv.organization_id = p_organization_id AND cv.value_code = v.code);

  -- CUSTOMER_TYPE
  SELECT id INTO v_code_list_id FROM druthion_test.code_list WHERE list_code = 'CUSTOMER_TYPE';
  INSERT INTO druthion_test.code_value (code_list_id, organization_id, value_code, value_label, display_order, status, created_by, updated_by)
  SELECT v_code_list_id, p_organization_id, v.code, v.label, v.ord, 'ACTIVE', p_actor_uuid, p_actor_uuid
  FROM (VALUES
    ('DIRECT','Direct Client',10),('PARTNER','Partner / Prime Contractor',20),('RESELLER','Reseller / Channel Partner',30),
    ('GOVT','Government / Public Sector',40),('NONPROFIT','Nonprofit',50),('INTERCO','Internal / Intercompany',60)
  ) AS v(code, label, ord)
  WHERE NOT EXISTS (SELECT 1 FROM druthion_test.code_value cv WHERE cv.code_list_id = v_code_list_id AND cv.organization_id = p_organization_id AND cv.value_code = v.code);

  -- CUSTOMER_CREDIT_STATUS
  SELECT id INTO v_code_list_id FROM druthion_test.code_list WHERE list_code = 'CUSTOMER_CREDIT_STATUS';
  INSERT INTO druthion_test.code_value (code_list_id, organization_id, value_code, value_label, display_order, status, created_by, updated_by)
  SELECT v_code_list_id, p_organization_id, v.code, v.label, v.ord, 'ACTIVE', p_actor_uuid, p_actor_uuid
  FROM (VALUES
    ('NOT_ASSESSED','Not Assessed',10),('GOOD_STANDING','Good Standing',20),
    ('WATCH','Watch List',30),('CREDIT_HOLD','Credit Hold',40)
  ) AS v(code, label, ord)
  WHERE NOT EXISTS (SELECT 1 FROM druthion_test.code_value cv WHERE cv.code_list_id = v_code_list_id AND cv.organization_id = p_organization_id AND cv.value_code = v.code);

  -- CONTACT_ROLE  (NOTE: no customer_contact table exists yet — this
  -- list is ready for one, seeded ahead of that schema decision)
  SELECT id INTO v_code_list_id FROM druthion_test.code_list WHERE list_code = 'CONTACT_ROLE';
  INSERT INTO druthion_test.code_value (code_list_id, organization_id, value_code, value_label, display_order, status, created_by, updated_by)
  SELECT v_code_list_id, p_organization_id, v.code, v.label, v.ord, 'ACTIVE', p_actor_uuid, p_actor_uuid
  FROM (VALUES
    ('BILLING','Billing Contact',10),('PRIMARY','Primary Contact',20),
    ('TECHNICAL','Technical Contact',30),('PROCUREMENT','Procurement Contact',40)
  ) AS v(code, label, ord)
  WHERE NOT EXISTS (SELECT 1 FROM druthion_test.code_value cv WHERE cv.code_list_id = v_code_list_id AND cv.organization_id = p_organization_id AND cv.value_code = v.code);

  -- BILLING_MODEL
  SELECT id INTO v_code_list_id FROM druthion_test.code_list WHERE list_code = 'BILLING_MODEL';
  INSERT INTO druthion_test.code_value (code_list_id, organization_id, value_code, value_label, display_order, status, created_by, updated_by)
  SELECT v_code_list_id, p_organization_id, v.code, v.label, v.ord, 'ACTIVE', p_actor_uuid, p_actor_uuid
  FROM (VALUES
    ('TM','Time & Materials',10),('FIXED','Fixed Price',20),('RECURRING','Recurring',30),
    ('USAGE','Usage-Based',40),('RESALE','Resale',50),('PASS_THROUGH','Pass-Through',60)
  ) AS v(code, label, ord)
  WHERE NOT EXISTS (SELECT 1 FROM druthion_test.code_value cv WHERE cv.code_list_id = v_code_list_id AND cv.organization_id = p_organization_id AND cv.value_code = v.code);

  -- VENDOR_TYPE
  SELECT id INTO v_code_list_id FROM druthion_test.code_list WHERE list_code = 'VENDOR_TYPE';
  INSERT INTO druthion_test.code_value (code_list_id, organization_id, value_code, value_label, display_order, status, created_by, updated_by)
  SELECT v_code_list_id, p_organization_id, v.code, v.label, v.ord, 'ACTIVE', p_actor_uuid, p_actor_uuid
  FROM (VALUES
    ('SUBCONTRACTOR','Subcontractor / Freelancer',10),('OFFSHORE','Offshore Delivery Partner',20),
    ('SOFTWARE','Software / SaaS Vendor',30),('HARDWARE','Hardware Vendor',40),
    ('CLOUD','Cloud / Infrastructure Vendor',50),('PROFSERV','Professional Services Vendor',60),
    ('LANDLORD','Landlord / Facilities',70)
  ) AS v(code, label, ord)
  WHERE NOT EXISTS (SELECT 1 FROM druthion_test.code_value cv WHERE cv.code_list_id = v_code_list_id AND cv.organization_id = p_organization_id AND cv.value_code = v.code);

  -- VENDOR_STATUS
  SELECT id INTO v_code_list_id FROM druthion_test.code_list WHERE list_code = 'VENDOR_STATUS';
  INSERT INTO druthion_test.code_value (code_list_id, organization_id, value_code, value_label, display_order, status, created_by, updated_by)
  SELECT v_code_list_id, p_organization_id, v.code, v.label, v.ord, 'ACTIVE', p_actor_uuid, p_actor_uuid
  FROM (VALUES
    ('ONBOARDING','Onboarding',10),('ACTIVE','Active',20),('ON_HOLD','On Hold',30),('INACTIVE','Inactive',40)
  ) AS v(code, label, ord)
  WHERE NOT EXISTS (SELECT 1 FROM druthion_test.code_value cv WHERE cv.code_list_id = v_code_list_id AND cv.organization_id = p_organization_id AND cv.value_code = v.code);

  -- TAX_CLASSIFICATION (universal treatments)
  SELECT id INTO v_code_list_id FROM druthion_test.code_list WHERE list_code = 'TAX_CLASSIFICATION';
  INSERT INTO druthion_test.code_value (code_list_id, organization_id, value_code, value_label, display_order, status, created_by, updated_by)
  SELECT v_code_list_id, p_organization_id, v.code, v.label, v.ord, 'ACTIVE', p_actor_uuid, p_actor_uuid
  FROM (VALUES
    ('TAXABLE','Taxable',10),('EXEMPT','Exempt',20),('OUT_OF_SCOPE','Out of Scope',30),('ZERO_RATED','Zero-Rated / Export',40)
  ) AS v(code, label, ord)
  WHERE NOT EXISTS (SELECT 1 FROM druthion_test.code_value cv WHERE cv.code_list_id = v_code_list_id AND cv.organization_id = p_organization_id AND cv.value_code = v.code);

  -- DOCUMENT_TYPE
  SELECT id INTO v_code_list_id FROM druthion_test.code_list WHERE list_code = 'DOCUMENT_TYPE';
  INSERT INTO druthion_test.code_value (code_list_id, organization_id, value_code, value_label, display_order, status, created_by, updated_by)
  SELECT v_code_list_id, p_organization_id, v.code, v.label, v.ord, 'ACTIVE', p_actor_uuid, p_actor_uuid
  FROM (VALUES
    ('AR_INVOICE','Customer Invoice',10),('AP_INVOICE','Vendor Bill',20),('RECEIPT','Customer Receipt',30),
    ('PAYMENT','Vendor Payment',40),('JOURNAL_ENTRY','Journal Entry',50),('CONTRACT','Contract Document',60)
  ) AS v(code, label, ord)
  WHERE NOT EXISTS (SELECT 1 FROM druthion_test.code_value cv WHERE cv.code_list_id = v_code_list_id AND cv.organization_id = p_organization_id AND cv.value_code = v.code);

  -- DIMENSION_TYPE
  SELECT id INTO v_code_list_id FROM druthion_test.code_list WHERE list_code = 'DIMENSION_TYPE';
  INSERT INTO druthion_test.code_value (code_list_id, organization_id, value_code, value_label, display_order, status, created_by, updated_by)
  SELECT v_code_list_id, p_organization_id, v.code, v.label, v.ord, 'ACTIVE', p_actor_uuid, p_actor_uuid
  FROM (VALUES
    ('LEGAL_ENTITY','Legal Entity',10),('DEPARTMENT','Department / Cost Center',20),('CUSTOMER','Customer',30),
    ('VENDOR','Vendor',40),('PROJECT','Project',50),('PROJECT_PHASE','Project Phase',60)
  ) AS v(code, label, ord)
  WHERE NOT EXISTS (SELECT 1 FROM druthion_test.code_value cv WHERE cv.code_list_id = v_code_list_id AND cv.organization_id = p_organization_id AND cv.value_code = v.code);

  -- PAYMENT_METHOD — universal (country_id NULL) + this country's pack
  SELECT id INTO v_code_list_id FROM druthion_test.code_list WHERE list_code = 'PAYMENT_METHOD';
  INSERT INTO druthion_test.code_value (code_list_id, organization_id, value_code, value_label, display_order, country_id, status, created_by, updated_by)
  SELECT v_code_list_id, p_organization_id, v.code, v.label, v.ord, NULL, 'ACTIVE', p_actor_uuid, p_actor_uuid
  FROM (VALUES
    ('WIRE','Wire Transfer',10),('CHECK','Check',20),('CREDIT_CARD','Credit Card',30),('CASH','Cash',40)
  ) AS v(code, label, ord)
  WHERE NOT EXISTS (SELECT 1 FROM druthion_test.code_value cv WHERE cv.code_list_id = v_code_list_id AND cv.organization_id = p_organization_id AND cv.value_code = v.code);

  IF p_country_code = 'US' THEN
    INSERT INTO druthion_test.code_value (code_list_id, organization_id, value_code, value_label, display_order, country_id, status, created_by, updated_by)
    SELECT v_code_list_id, p_organization_id, 'ACH', 'ACH Transfer', 50, v_country_id, 'ACTIVE', p_actor_uuid, p_actor_uuid
    WHERE NOT EXISTS (SELECT 1 FROM druthion_test.code_value cv WHERE cv.code_list_id = v_code_list_id AND cv.organization_id = p_organization_id AND cv.value_code = 'ACH');
  ELSIF p_country_code = 'IN' THEN
    INSERT INTO druthion_test.code_value (code_list_id, organization_id, value_code, value_label, display_order, country_id, status, created_by, updated_by)
    SELECT v_code_list_id, p_organization_id, v.code, v.label, v.ord, v_country_id, 'ACTIVE', p_actor_uuid, p_actor_uuid
    FROM (VALUES
      ('UPI','UPI',50),('NEFT','NEFT',60),('RTGS','RTGS',70),('IMPS','IMPS',80)
    ) AS v(code, label, ord)
    WHERE NOT EXISTS (SELECT 1 FROM druthion_test.code_value cv WHERE cv.code_list_id = v_code_list_id AND cv.organization_id = p_organization_id AND cv.value_code = v.code);
  END IF;

  ----------------------------------------------------------------------
  -- 7. Document sequences — one per fiscal year, per document type
  ----------------------------------------------------------------------
  INSERT INTO druthion_test.document_sequence (
    organization_id, legal_entity_id, document_type_code, fiscal_year_id,
    prefix, next_number, padding_length, reset_frequency, status, created_by, updated_by
  )
  SELECT p_organization_id, p_legal_entity_id, v.doc_type, fy.id, v.prefix, 1, 6, 'YEARLY', 'ACTIVE', p_actor_uuid, p_actor_uuid
  FROM druthion_test.fiscal_year fy
  JOIN druthion_test.fiscal_calendar fc ON fc.id = fy.fiscal_calendar_id AND fc.legal_entity_id = p_legal_entity_id
  CROSS JOIN (VALUES
    ('AR_INVOICE','INV-'), ('AP_INVOICE','BILL-'), ('RECEIPT','RCPT-'),
    ('PAYMENT','PMT-'), ('JOURNAL_ENTRY','JE-')
  ) AS v(doc_type, prefix)
  WHERE NOT EXISTS (
    SELECT 1 FROM druthion_test.document_sequence ds
    WHERE ds.legal_entity_id = p_legal_entity_id AND ds.document_type_code = v.doc_type AND ds.fiscal_year_id = fy.id
  );

  RAISE NOTICE 'MFIN Simple Consulting provisioning complete for organization %, legal_entity %, country pack %',
    p_organization_id, p_legal_entity_id, p_country_code;
END;
$$;

-- Example call (edit the UUIDs/IDs, then uncomment):
-- SELECT druthion_test.fn_provision_mfin_simple_consulting(
--   p_organization_id   := 1,
--   p_legal_entity_id   := '00000000-0000-0000-0000-000000000000'::uuid,
--   p_accounting_book_id:= '00000000-0000-0000-0000-000000000000'::uuid,
--   p_actor_uuid        := '00000000-0000-0000-0000-000000000000'::uuid,
--   p_country_code      := 'US'
-- );
-- Call again with p_country_code := 'IN' to layer the India pack onto
-- the same organization without duplicating anything already seeded.
