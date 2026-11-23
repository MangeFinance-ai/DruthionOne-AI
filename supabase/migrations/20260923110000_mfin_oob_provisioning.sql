-- ============================================================================
-- MFIN OOB PROVISIONING — the Simple Consulting configuration, per legal entity.
-- Forward-only. Rollback: supabase/rollbacks/20260923110000_mfin_oob_provisioning_rollback.sql
-- Requires: 20260923100000_mfin_oob_foundation.sql
-- ============================================================================
--
-- This carries PART B and PART C of the proposed "Simple Consulting OOB
-- configuration v2", corrected. The shape differs from the draft in four ways
-- that are worth stating before the code:
--
--  1. THE SPEC IS DATA, IN FUNCTIONS OF ITS OWN. `fn_mfin_oob_*_spec()` return
--     the configuration as rows. The draft built it in TEMP TABLES inside the
--     provisioning function, which breaks the moment two legal entities are
--     provisioned in one transaction ('relation "tmp_coa" already exists') and
--     which no test can read without running the whole thing.
--
--  2. EVERY ROW IS GUARDED INDIVIDUALLY. The draft wrapped the entire chart in
--     `IF v_coa_id IS NULL`, so a chart that exists with half its accounts —
--     the exact state a failed first run leaves — could never be completed.
--
--  3. THE ACTOR IS `auth.uid()`. The draft took `p_actor_uuid` from its caller,
--     which lets a browser stamp any uuid it likes into `created_by`. No other
--     write path in MFIN does that: `fn_mfin_create_ar_invoice` takes the
--     organization from `fn_caller_organization_id()`, "never the body".
--
--  4. THERE IS NO TAX PACK. See section 8 — it is blocked on a contract
--     decision, and the draft's workaround wrote a knowingly false location
--     into `tax_jurisdiction` to satisfy a NOT NULL.
--
-- ============================================================================
-- 1. THE SPECIFICATION — ACCOUNTS
-- ============================================================================
--
-- ⚠️ FLAGS ARE PER ACCOUNT, NOT INFERRED BY CATEGORY. The draft derived them
--    with seven blanket UPDATEs, one of which — `control_account = true WHERE
--    allow_posting = false` — labelled the three group headers as control
--    accounts and no actual control account at all. Stating each account's
--    flags on its own row makes every one of them reviewable, and the CHECK
--    constraint from 20260923100000 refuses a combination that cannot be true.

create or replace function mfin.fn_mfin_oob_account_spec()
returns table (
  account_code text, account_name text, account_type_code text,
  normal_balance_code text, parent_code text,
  allow_posting boolean, allow_manual_posting boolean, control_account boolean,
  customer_required boolean, vendor_required boolean, project_required boolean,
  department_required boolean, resource_required boolean,
  tax_code_required boolean, reconciliation_required boolean
)
language sql
immutable
as $$
  select * from (values
    -- code, name, type, normal, parent,           post,  manual, control, cust,  vend,  proj,  dept,  res,   tax,   recon
    ('MONEY_IN','Money In','REVENUE_GROUP','CREDIT',null,                                 false, false, false, false, false, false, false, false, false, false),
    ('MONEY_OUT','Money Out','EXPENSE_GROUP','DEBIT',null,                                false, false, false, false, false, false, false, false, false, false),
    ('BS_CONTROL','Balance Sheet and Control Accounts','BALANCE_SHEET_GROUP','DEBIT',null,false, false, false, false, false, false, false, false, false, false),

    -- ── Balance sheet ────────────────────────────────────────────────────────
    ('1000','Cash and Cash Equivalents','ASSET','DEBIT','BS_CONTROL',                     false, false, false, false, false, false, false, false, false, false),
    ('1010','Operating Bank Account','ASSET','DEBIT','1000',                              true,  true,  false, false, false, false, false, false, false, true ),
    -- ⚠️ Undeposited funds is a CONTROL account: the receipt subledger owns its
    --    balance. Postable (the subledger posts), never by hand.
    ('1040','Undeposited Funds','ASSET','DEBIT','1000',                                   true,  false, true,  false, false, false, false, false, false, true ),
    ('1100','Accounts Receivable','ASSET','DEBIT','BS_CONTROL',                           true,  false, true,  true,  false, false, false, false, false, true ),
    ('1120','Unbilled Receivables / Accrued Revenue','ASSET','DEBIT','BS_CONTROL',        true,  true,  false, true,  false, true,  false, false, false, false),
    ('1140','Reimbursable Expenses Receivable','ASSET','DEBIT','BS_CONTROL',              true,  true,  false, true,  false, true,  false, false, false, false),
    ('1200','Prepaid Expenses','ASSET','DEBIT','BS_CONTROL',                              true,  true,  false, false, false, false, false, false, false, false),
    ('1300','Input Tax Recoverable','ASSET','DEBIT','BS_CONTROL',                         true,  true,  false, false, false, false, false, false, true,  false),
    ('2000','Accounts Payable','LIABILITY','CREDIT','BS_CONTROL',                         true,  false, true,  false, true,  false, false, false, false, true ),
    ('2110','Unearned / Deferred Revenue','LIABILITY','CREDIT','BS_CONTROL',              true,  true,  false, true,  false, true,  false, false, false, false),
    ('2120','Sales Tax Payable','LIABILITY','CREDIT','BS_CONTROL',                        true,  true,  false, false, false, false, false, false, true,  false),
    ('2140','Withholding Tax Payable','LIABILITY','CREDIT','BS_CONTROL',                  true,  true,  false, false, false, false, false, false, true,  false),
    ('2200','Payroll Payable','LIABILITY','CREDIT','BS_CONTROL',                          true,  true,  false, false, false, false, false, false, false, false),
    -- ⚠️ Suspense holds receipts nobody has identified yet — a subledger
    --    balance by definition, and the one account a manual journal must never
    --    "tidy up".
    ('2990','Suspense / Unidentified Receipts','LIABILITY','CREDIT','BS_CONTROL',         true,  false, true,  false, false, false, false, false, false, true ),
    ('3000','Owner Capital / Common Equity','EQUITY','CREDIT','BS_CONTROL',               true,  true,  false, false, false, false, false, false, false, false),
    ('3100','Retained Earnings','EQUITY','CREDIT','BS_CONTROL',                           true,  true,  false, false, false, false, false, false, false, false),
    -- Computed by the close process; nothing posts here directly.
    ('3200','Current-Year Earnings','EQUITY','CREDIT','BS_CONTROL',                       false, false, false, false, false, false, false, false, false, false),

    -- ── Revenue ──────────────────────────────────────────────────────────────
    ('4010','Time & Materials Consulting Revenue','REVENUE','CREDIT','MONEY_IN',          true,  true,  false, true,  false, true,  false, false, false, false),
    ('4020','Fixed-Price Project Revenue','REVENUE','CREDIT','MONEY_IN',                  true,  true,  false, true,  false, true,  false, false, false, false),
    ('4030','Implementation and Configuration Revenue','REVENUE','CREDIT','MONEY_IN',     true,  true,  false, true,  false, true,  false, false, false, false),
    ('4050','Staff Augmentation Revenue','REVENUE','CREDIT','MONEY_IN',                   true,  true,  false, true,  false, true,  false, false, false, false),
    ('4060','Offshore Delivery Services Revenue','REVENUE','CREDIT','MONEY_IN',           true,  true,  false, true,  false, true,  false, false, false, false),
    ('4110','Managed Support and Helpdesk Revenue','REVENUE','CREDIT','MONEY_IN',         true,  true,  false, true,  false, true,  false, false, false, false),
    ('4120','Monitoring and Operations Revenue','REVENUE','CREDIT','MONEY_IN',            true,  true,  false, true,  false, true,  false, false, false, false),
    ('4130','Maintenance and Support Revenue','REVENUE','CREDIT','MONEY_IN',              true,  true,  false, true,  false, true,  false, false, false, false),
    ('4200','Training and Enablement Revenue','REVENUE','CREDIT','MONEY_IN',              true,  true,  false, true,  false, true,  false, false, false, false),
    ('4300','Software License and SaaS Resale Revenue','REVENUE','CREDIT','MONEY_IN',     true,  true,  false, true,  false, true,  false, false, false, false),
    ('4310','Hardware Resale Revenue','REVENUE','CREDIT','MONEY_IN',                      true,  true,  false, true,  false, true,  false, false, false, false),
    ('4320','Cloud Hosting and Usage Resale Revenue','REVENUE','CREDIT','MONEY_IN',       true,  true,  false, true,  false, true,  false, false, false, false),
    ('4400','Client-Reimbursed Expense Revenue','REVENUE','CREDIT','MONEY_IN',            true,  true,  false, true,  false, true,  false, false, false, false),

    -- ── Cost of revenue ──────────────────────────────────────────────────────
    ('5010','Billable Employee Labor','COST_OF_REVENUE','DEBIT','MONEY_OUT',              true,  true,  false, false, false, true,  false, true,  false, false),
    ('5020','Direct Project Payroll Taxes and Benefits','COST_OF_REVENUE','DEBIT','MONEY_OUT', true, true, false, false, false, true, false, true, false, false),
    ('5030','Subcontractor and Freelance Costs','COST_OF_REVENUE','DEBIT','MONEY_OUT',    true,  true,  false, false, true,  true,  false, false, false, false),
    ('5040','Offshore Delivery Partner Costs','COST_OF_REVENUE','DEBIT','MONEY_OUT',      true,  true,  false, false, true,  true,  false, false, false, false),
    ('5100','Billable Third-Party Infrastructure','COST_OF_REVENUE','DEBIT','MONEY_OUT',  true,  true,  false, false, true,  true,  false, false, false, false),
    ('5110','Resold Software and License Costs','COST_OF_REVENUE','DEBIT','MONEY_OUT',    true,  true,  false, false, true,  true,  false, false, false, false),
    ('5120','Resold Hardware Costs','COST_OF_REVENUE','DEBIT','MONEY_OUT',                true,  true,  false, false, true,  true,  false, false, false, false),
    ('5200','Client-Reimbursable Travel and Lodging','COST_OF_REVENUE','DEBIT','MONEY_OUT', true, true, false, false, false, true,  false, false, false, false),
    ('5210','Other Client-Reimbursable Expenses','COST_OF_REVENUE','DEBIT','MONEY_OUT',   true,  true,  false, false, false, true,  false, false, false, false),

    -- ── Operating expense ────────────────────────────────────────────────────
    ('6000','Non-Billable Salaries and Wages','EXPENSE','DEBIT','MONEY_OUT',              true,  true,  false, false, false, false, true,  false, false, false),
    ('6010','Employer Payroll Taxes','EXPENSE','DEBIT','MONEY_OUT',                       true,  true,  false, false, false, false, true,  false, false, false),
    ('6020','Employee Benefits and Insurance','EXPENSE','DEBIT','MONEY_OUT',              true,  true,  false, false, false, false, true,  false, false, false),
    ('6030','Recruiting and Background Checks','EXPENSE','DEBIT','MONEY_OUT',             true,  true,  false, false, false, false, true,  false, false, false),
    ('6040','Training and Certifications','EXPENSE','DEBIT','MONEY_OUT',                  true,  true,  false, false, false, false, true,  false, false, false),
    ('6050','Immigration and Visa Expenses','EXPENSE','DEBIT','MONEY_OUT',                true,  true,  false, false, false, false, true,  false, false, false),
    ('6060','Employee Recognition and Welfare','EXPENSE','DEBIT','MONEY_OUT',             true,  true,  false, false, false, false, true,  false, false, false),
    ('6100','Internal Cloud Hosting and DevOps','EXPENSE','DEBIT','MONEY_OUT',            true,  true,  false, false, false, false, true,  false, false, false),
    ('6110','Internal Software and SaaS Subscriptions','EXPENSE','DEBIT','MONEY_OUT',     true,  true,  false, false, false, false, true,  false, false, false),
    ('6120','IT Equipment and Small Hardware','EXPENSE','DEBIT','MONEY_OUT',              true,  true,  false, false, false, false, true,  false, false, false),
    ('6130','Repairs and Maintenance','EXPENSE','DEBIT','MONEY_OUT',                      true,  true,  false, false, false, false, true,  false, false, false),
    ('6140','Cybersecurity and Compliance Tools','EXPENSE','DEBIT','MONEY_OUT',           true,  true,  false, false, false, false, true,  false, false, false),
    ('6200','Sales Commissions','EXPENSE','DEBIT','MONEY_OUT',                            true,  true,  false, false, false, false, true,  false, false, false),
    ('6210','Marketing and Advertising','EXPENSE','DEBIT','MONEY_OUT',                    true,  true,  false, false, false, false, true,  false, false, false),
    ('6300','Professional Fees (Legal, Accounting, Consulting)','EXPENSE','DEBIT','MONEY_OUT', true, true, false, false, false, false, true, false, false, false),
    ('6330','Insurance - General and Professional Liability','EXPENSE','DEBIT','MONEY_OUT', true, true, false, false, false, false, true, false, false, false),
    ('6400','Rent, Utilities and Facilities','EXPENSE','DEBIT','MONEY_OUT',               true,  true,  false, false, false, false, true,  false, false, false),
    ('6500','Non-Billable Travel and Meals','EXPENSE','DEBIT','MONEY_OUT',                true,  true,  false, false, false, false, true,  false, false, false),
    ('6600','Bank and Wire Fees','EXPENSE','DEBIT','MONEY_OUT',                           true,  true,  false, false, false, false, true,  false, false, false),
    ('6900','Miscellaneous Operating Expense','EXPENSE','DEBIT','MONEY_OUT',              true,  true,  false, false, false, false, true,  false, false, false)
  ) as t(account_code, account_name, account_type_code, normal_balance_code, parent_code,
         allow_posting, allow_manual_posting, control_account,
         customer_required, vendor_required, project_required,
         department_required, resource_required, tax_code_required, reconciliation_required)
$$;

-- ============================================================================
-- 2. THE SPECIFICATION — SERVICE ITEMS
-- ============================================================================
create or replace function mfin.fn_mfin_oob_service_item_spec()
returns table (
  item_code text, item_name text, unit_code text, billing_model_code text,
  revenue_code text, cogs_code text, project_required boolean
)
language sql
immutable
as $$
  select * from (values
    ('SVC-CONSULT-HR','Consulting Services - Hourly','HOUR','TM','4010','5010',true),
    ('SVC-FIXED','Fixed-Price Consulting Project','PROJECT','FIXED','4020','5010',true),
    ('SVC-IMPLEMENT','Implementation / Configuration','PROJECT','FIXED','4030','5010',true),
    ('TRN-DAY','Instructor-Led Training','DAY','FIXED','4200','5010',false),
    ('SVC-STAFF-AUG','Staff Augmentation','MONTH','TM','4050','5010',true),
    ('MSP-BASIC','Managed Services - Basic','MONTH','RECURRING','4110','5030',true),
    ('SVC-MONITOR','Monitoring / Operations Service','MONTH','RECURRING','4120','5030',true),
    ('SVC-MAINT','Application Maintenance','MONTH','RECURRING','4130','5030',true),
    ('LIC-MONTH','SaaS / Software License - Monthly','LICENSE-MONTH','RESALE','4300','5110',false),
    ('HW-RESALE','Hardware Resale','EACH','RESALE','4310','5120',false),
    ('CLOUD-PASS','Cloud Usage Pass-Through','ACTUAL','USAGE','4320','5100',true),
    ('EXP-REIMB','Reimbursable Project Expense','ACTUAL','PASS_THROUGH','4400','5200',true)
  ) as t(item_code, item_name, unit_code, billing_model_code, revenue_code, cogs_code, project_required)
$$;

-- ============================================================================
-- 3. THE SPECIFICATION — CODE LISTS AND VALUES
-- ============================================================================
--
-- ⚠️ `country_code` NULL MEANS UNIVERSAL. It is resolved to `country_id` at
--    apply time, so a pack whose country has not been created yet is refused
--    by name rather than silently seeded as universal.
--
-- ⚠️ DOCUMENT_TYPE CARRIES THE FOUR CANONICAL CODES AND NOTHING ELSE. The draft
--    seeded RECEIPT / PAYMENT / JOURNAL_ENTRY. The canonical settlement RPCs
--    ask `fn_mfin_issue_document_number` for 'AR_RECEIPT' and 'AP_PAYMENT'
--    (20260916100000:559 and :659); a sequence typed RECEIPT numbers nothing
--    while a receipt fails with "No AR_RECEIPT numbering sequence is
--    configured". JOURNAL_ENTRY has no writer at all — the journal screen is
--    read-only by contract.
create or replace function mfin.fn_mfin_oob_code_value_spec()
returns table (
  list_code text, list_name text, value_code text, value_label text,
  display_order integer, country_code text
)
language sql
immutable
as $$
  select * from (values
    ('DEPARTMENT','Department / Cost Center','CC-EXEC','Executive / Leadership',10,null),
    ('DEPARTMENT','Department / Cost Center','CC-DELIVERY','Consulting Delivery',20,null),
    ('DEPARTMENT','Department / Cost Center','CC-PMO','Project / Program Management Office',30,null),
    ('DEPARTMENT','Department / Cost Center','CC-SALES','Sales and Business Development',40,null),
    ('DEPARTMENT','Department / Cost Center','CC-MKTG','Marketing',50,null),
    ('DEPARTMENT','Department / Cost Center','CC-SUPPORT','Customer Support / Managed Services',60,null),
    ('DEPARTMENT','Department / Cost Center','CC-FINADMIN','Finance and Administration',70,null),
    ('DEPARTMENT','Department / Cost Center','CC-HR','HR / People Operations',80,null),
    ('DEPARTMENT','Department / Cost Center','CC-IT','Internal IT and Security',90,null),

    ('PROJECT_TYPE','Project Type','TM','Time & Materials',10,null),
    ('PROJECT_TYPE','Project Type','FIXED','Fixed Price',20,null),
    ('PROJECT_TYPE','Project Type','MILESTONE','Milestone-Based',30,null),
    ('PROJECT_TYPE','Project Type','MSP','Managed Services / Retainer',40,null),
    ('PROJECT_TYPE','Project Type','STAFFAUG','Staff Augmentation',50,null),
    ('PROJECT_TYPE','Project Type','SUPPORT','Support and Maintenance',60,null),
    ('PROJECT_TYPE','Project Type','PRESALES','Presales / Proof of Concept',70,null),

    ('PROJECT_STATUS','Project Lifecycle Status','DRAFT','Draft',10,null),
    ('PROJECT_STATUS','Project Lifecycle Status','PROPOSED','Proposed',20,null),
    ('PROJECT_STATUS','Project Lifecycle Status','APPROVED','Approved',30,null),
    ('PROJECT_STATUS','Project Lifecycle Status','PLANNED','Planned',40,null),
    ('PROJECT_STATUS','Project Lifecycle Status','ACTIVE','Active',50,null),
    ('PROJECT_STATUS','Project Lifecycle Status','ON_HOLD','On Hold',60,null),
    ('PROJECT_STATUS','Project Lifecycle Status','COMPLETED','Completed',70,null),
    ('PROJECT_STATUS','Project Lifecycle Status','CANCELLED','Cancelled',80,null),
    ('PROJECT_STATUS','Project Lifecycle Status','ARCHIVED','Archived',90,null),

    ('PROJECT_PHASE','Project Phase','DISCOVERY','Discovery',10,null),
    ('PROJECT_PHASE','Project Phase','REQUIREMENTS','Requirements',20,null),
    ('PROJECT_PHASE','Project Phase','DESIGN','Design',30,null),
    ('PROJECT_PHASE','Project Phase','BUILD','Build / Configure',40,null),
    ('PROJECT_PHASE','Project Phase','TEST','Test / UAT',50,null),
    ('PROJECT_PHASE','Project Phase','DEPLOY','Deploy / Go-Live',60,null),
    ('PROJECT_PHASE','Project Phase','HYPERCARE','Hypercare',70,null),
    ('PROJECT_PHASE','Project Phase','CLOSEOUT','Closeout',80,null),

    ('BILLING_SCHEDULE','Billing Schedule','WEEKLY','Weekly',10,null),
    ('BILLING_SCHEDULE','Billing Schedule','BIWEEKLY','Biweekly',20,null),
    ('BILLING_SCHEDULE','Billing Schedule','MONTHLY','Monthly',30,null),
    ('BILLING_SCHEDULE','Billing Schedule','QUARTERLY','Quarterly',40,null),
    ('BILLING_SCHEDULE','Billing Schedule','MILESTONE','Milestone',50,null),
    ('BILLING_SCHEDULE','Billing Schedule','ON_COMPLETION','On Completion',60,null),
    ('BILLING_SCHEDULE','Billing Schedule','USAGE','Usage-Based',70,null),
    ('BILLING_SCHEDULE','Billing Schedule','MANUAL','Manual / Ad Hoc',80,null),

    ('CUSTOMER_TYPE','Customer Type','DIRECT','Direct Client',10,null),
    ('CUSTOMER_TYPE','Customer Type','PARTNER','Partner / Prime Contractor',20,null),
    ('CUSTOMER_TYPE','Customer Type','RESELLER','Reseller / Channel Partner',30,null),
    ('CUSTOMER_TYPE','Customer Type','GOVT','Government / Public Sector',40,null),
    ('CUSTOMER_TYPE','Customer Type','NONPROFIT','Nonprofit',50,null),
    ('CUSTOMER_TYPE','Customer Type','INTERCO','Internal / Intercompany',60,null),

    ('CUSTOMER_CREDIT_STATUS','Customer Credit Status','NOT_ASSESSED','Not Assessed',10,null),
    ('CUSTOMER_CREDIT_STATUS','Customer Credit Status','GOOD_STANDING','Good Standing',20,null),
    ('CUSTOMER_CREDIT_STATUS','Customer Credit Status','WATCH','Watch List',30,null),
    ('CUSTOMER_CREDIT_STATUS','Customer Credit Status','CREDIT_HOLD','Credit Hold',40,null),

    ('CONTACT_ROLE','Contact Role','BILLING','Billing Contact',10,null),
    ('CONTACT_ROLE','Contact Role','PRIMARY','Primary Contact',20,null),
    ('CONTACT_ROLE','Contact Role','TECHNICAL','Technical Contact',30,null),
    ('CONTACT_ROLE','Contact Role','PROCUREMENT','Procurement Contact',40,null),

    ('BILLING_MODEL','Billing Model','TM','Time & Materials',10,null),
    ('BILLING_MODEL','Billing Model','FIXED','Fixed Price',20,null),
    ('BILLING_MODEL','Billing Model','RECURRING','Recurring',30,null),
    ('BILLING_MODEL','Billing Model','USAGE','Usage-Based',40,null),
    ('BILLING_MODEL','Billing Model','RESALE','Resale',50,null),
    ('BILLING_MODEL','Billing Model','PASS_THROUGH','Pass-Through',60,null),

    ('VENDOR_TYPE','Vendor Type','SUBCONTRACTOR','Subcontractor / Freelancer',10,null),
    ('VENDOR_TYPE','Vendor Type','OFFSHORE','Offshore Delivery Partner',20,null),
    ('VENDOR_TYPE','Vendor Type','SOFTWARE','Software / SaaS Vendor',30,null),
    ('VENDOR_TYPE','Vendor Type','HARDWARE','Hardware Vendor',40,null),
    ('VENDOR_TYPE','Vendor Type','CLOUD','Cloud / Infrastructure Vendor',50,null),
    ('VENDOR_TYPE','Vendor Type','PROFSERV','Professional Services Vendor',60,null),
    ('VENDOR_TYPE','Vendor Type','LANDLORD','Landlord / Facilities',70,null),

    ('VENDOR_STATUS','Vendor Status','ONBOARDING','Onboarding',10,null),
    ('VENDOR_STATUS','Vendor Status','ACTIVE','Active',20,null),
    ('VENDOR_STATUS','Vendor Status','ON_HOLD','On Hold',30,null),
    ('VENDOR_STATUS','Vendor Status','INACTIVE','Inactive',40,null),

    ('TAX_CLASSIFICATION','Tax Classification','TAXABLE','Taxable',10,null),
    ('TAX_CLASSIFICATION','Tax Classification','EXEMPT','Exempt',20,null),
    ('TAX_CLASSIFICATION','Tax Classification','OUT_OF_SCOPE','Out of Scope',30,null),
    ('TAX_CLASSIFICATION','Tax Classification','ZERO_RATED','Zero-Rated / Export',40,null),

    ('UNIT_OF_MEASURE','Unit of Measure','HOUR','Hour',10,null),
    ('UNIT_OF_MEASURE','Unit of Measure','DAY','Day',20,null),
    ('UNIT_OF_MEASURE','Unit of Measure','MONTH','Month',30,null),
    ('UNIT_OF_MEASURE','Unit of Measure','PROJECT','Project',40,null),
    ('UNIT_OF_MEASURE','Unit of Measure','EACH','Each',50,null),
    ('UNIT_OF_MEASURE','Unit of Measure','LICENSE-MONTH','License-Month',60,null),
    ('UNIT_OF_MEASURE','Unit of Measure','ACTUAL','Actual / As Incurred',70,null),

    -- ⚠️ THE FOUR CANONICAL CODES. See the note above section 3.
    ('DOCUMENT_TYPE','Document Type','AR_INVOICE','Customer Invoice',10,null),
    ('DOCUMENT_TYPE','Document Type','AP_INVOICE','Vendor Bill',20,null),
    ('DOCUMENT_TYPE','Document Type','AR_RECEIPT','Customer Receipt',30,null),
    ('DOCUMENT_TYPE','Document Type','AP_PAYMENT','Vendor Payment',40,null),

    ('DIMENSION_TYPE','Accounting Dimension Type','LEGAL_ENTITY','Legal Entity',10,null),
    ('DIMENSION_TYPE','Accounting Dimension Type','DEPARTMENT','Department / Cost Center',20,null),
    ('DIMENSION_TYPE','Accounting Dimension Type','CUSTOMER','Customer',30,null),
    ('DIMENSION_TYPE','Accounting Dimension Type','VENDOR','Vendor',40,null),
    ('DIMENSION_TYPE','Accounting Dimension Type','PROJECT','Project',50,null),
    ('DIMENSION_TYPE','Accounting Dimension Type','PROJECT_PHASE','Project Phase',60,null),

    ('PAYMENT_METHOD','Payment Method','WIRE','Wire Transfer',10,null),
    ('PAYMENT_METHOD','Payment Method','CHECK','Check',20,null),
    ('PAYMENT_METHOD','Payment Method','CREDIT_CARD','Credit Card',30,null),
    ('PAYMENT_METHOD','Payment Method','CASH','Cash',40,null),
    ('PAYMENT_METHOD','Payment Method','ACH','ACH Transfer',50,'US'),
    ('PAYMENT_METHOD','Payment Method','UPI','UPI',50,'IN'),
    ('PAYMENT_METHOD','Payment Method','NEFT','NEFT',60,'IN'),
    ('PAYMENT_METHOD','Payment Method','RTGS','RTGS',70,'IN'),
    ('PAYMENT_METHOD','Payment Method','IMPS','IMPS',80,'IN')
  ) as t(list_code, list_name, value_code, value_label, display_order, country_code)
$$;

-- ============================================================================
-- 4. THE SPECIFICATION — PAYMENT TERMS AND DOCUMENT SEQUENCES
-- ============================================================================
create or replace function mfin.fn_mfin_oob_payment_term_spec()
returns table (term_code text, term_name text, due_days integer)
language sql
immutable
as $$
  select * from (values
    ('DUE_ON_RECEIPT','Due on Receipt',0),
    ('NET7','Net 7 Days',7),
    ('NET15','Net 15 Days',15),
    ('NET30','Net 30 Days',30),
    ('NET45','Net 45 Days',45),
    ('NET60','Net 60 Days',60),
    ('NET90','Net 90 Days',90)
  ) as t(term_code, term_name, due_days)
$$;

-- ⚠️ FOUR ROWS, AND THE CODES ARE NOT NEGOTIABLE. They are the literals the
--    canonical RPCs pass to `fn_mfin_issue_document_number`.
create or replace function mfin.fn_mfin_oob_document_type_spec()
returns table (document_type_code text, prefix text)
language sql
immutable
as $$
  select * from (values
    ('AR_INVOICE','INV-'), ('AP_INVOICE','BILL-'),
    ('AR_RECEIPT','RCPT-'), ('AP_PAYMENT','PMT-')
  ) as t(document_type_code, prefix)
$$;

-- ============================================================================
-- 5. THE PROVISIONING FUNCTION
-- ============================================================================
--
-- ⚠️ SECURITY DEFINER, AND EVERY REASON IT IS SAFE IS WRITTEN OUT BELOW. The
--    draft left it INVOKER and said "do not make it DEFINER blind". It could
--    not have worked as INVOKER: `code_list` grants `authenticated` SELECT and
--    nothing else (live probe, section 11), so the list definitions this
--    configuration needs cannot be created by any frontend session.
--
--    The four properties that make DEFINER defensible here are the same four
--    `fn_mfin_create_ar_invoice` relies on:
--      1. `search_path` pinned to mfin, pg_temp;
--      2. the caller must be authenticated AND an active app user;
--      3. the ORGANIZATION is derived from the legal entity and checked against
--         `fn_caller_organization_id()` — a caller cannot name another tenant;
--      4. the caller must hold CREATE on every interface this function writes
--         through. It is not enough to be signed in.
--
-- ⚠️ IT TAKES NO ACTOR AND NO ORGANIZATION. Both are derived. The draft's
--    `p_actor_uuid` would have let a browser stamp any uuid into `created_by`
--    on every row it wrote.
--
-- ⚠️ IT TAKES NO ACCOUNTING BOOK EITHER. The draft validated
--    `p_accounting_book_id` and then never used it.
create or replace function mfin.fn_mfin_provision_simple_consulting(
  p_legal_entity_id uuid,
  p_country_code    text default 'US'
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = mfin, pg_temp
as $$
declare
  v_actor       uuid;
  v_org         bigint;
  v_country_id  bigint;
  v_coa_id      uuid;
  v_created     jsonb := '{}'::jsonb;
  v_n_accounts  int := 0;
  v_n_terms     int := 0;
  v_n_items     int := 0;
  v_n_values    int := 0;
  v_n_lists     int := 0;
  v_n_seq       int := 0;
  v_n_ccy       int := 0;
  v_missing     text;
begin
  -- ── Identity ──────────────────────────────────────────────────────────────
  v_actor := auth.uid();
  if v_actor is null then
    raise exception 'Not authenticated.' using errcode = '28000';
  end if;
  if not mfin.fn_mfin_is_active_app_user() then
    raise exception 'This account is not an active application user.' using errcode = '42501';
  end if;

  -- ── Tenancy ───────────────────────────────────────────────────────────────
  select le.organization_id into v_org
  from mfin.legal_entity le
  where le.id = p_legal_entity_id;

  if v_org is null then
    raise exception 'That legal entity does not exist.' using errcode = 'no_data_found';
  end if;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That legal entity belongs to another organization.' using errcode = '42501';
  end if;

  -- ── Authorization: every interface this function writes through ───────────
  -- ⚠️ ALL FIVE, NOT ONE. Provisioning creates a chart and accounts, payment
  --    terms, code values, currencies for a legal entity and numbering
  --    sequences. A caller who may do only some of that must not be able to do
  --    the rest of it through this door.
  select string_agg(code, ', ' order by code) into v_missing
  from (values ('MFIN_ADM_COA'), ('MFIN_ADM_PAYTERM'), ('MFIN_ADM_CODELIST'),
               ('MFIN_ADM_ENTITY'), ('MFIN_ADM_SEQUENCE')) as t(code)
  where not admin.fn_has_interface_privilege_in_org(v_org, array[t.code], 'CREATE');

  if v_missing is not null then
    raise exception
      'You do not have permission to configure this organization. Missing CREATE on: %.', v_missing
      using errcode = '42501';
  end if;

  -- ── The country pack ──────────────────────────────────────────────────────
  select c.country_id into v_country_id
  from admin.country c
  where upper(c.country_code) = upper(btrim(p_country_code));

  if v_country_id is null then
    raise exception
      'Country % is not configured. An operator must add it before its pack can be seeded.', p_country_code
      using errcode = 'no_data_found';
  end if;

  -- ── 1. Chart of accounts ─────────────────────────────────────────────────
  -- ⚠️ ADOPTED IF PRESENT, NEVER MODIFIED. A chart the customer created and
  --    renamed keeps its name; this only ensures one exists under the agreed
  --    code and then fills in accounts that are missing from it.
  select id into v_coa_id
  from mfin.chart_of_accounts
  where legal_entity_id = p_legal_entity_id and coa_code = 'SIMPLE-IT-CONSULTING';

  if v_coa_id is null then
    insert into mfin.chart_of_accounts (
      organization_id, legal_entity_id, coa_code, coa_name, status, created_by, updated_by)
    values (v_org, p_legal_entity_id, 'SIMPLE-IT-CONSULTING',
            'Simple IT Consulting Chart of Accounts', 'ACTIVE', v_actor, v_actor)
    returning id into v_coa_id;
    v_created := v_created || jsonb_build_object('chart_of_accounts', 'created');
  else
    v_created := v_created || jsonb_build_object('chart_of_accounts', 'already present');
  end if;

  -- ── 2. Accounts ──────────────────────────────────────────────────────────
  -- ⚠️ ROW BY ROW, NOT ALL-OR-NOTHING. The draft seeded accounts only when it
  --    had just created the chart, so a chart left behind by a failed run could
  --    never be completed. This inserts exactly the accounts that are absent.
  with inserted as (
    insert into mfin.account (
      chart_of_accounts_id, account_code, account_name, account_type_code,
      normal_balance_code, allow_posting, allow_manual_posting, control_account,
      customer_required, vendor_required, project_required, department_required,
      resource_required, tax_code_required, reconciliation_required,
      status, created_by, updated_by)
    select v_coa_id, s.account_code, s.account_name, s.account_type_code,
           s.normal_balance_code, s.allow_posting, s.allow_manual_posting, s.control_account,
           s.customer_required, s.vendor_required, s.project_required, s.department_required,
           s.resource_required, s.tax_code_required, s.reconciliation_required,
           'ACTIVE', v_actor, v_actor
    from mfin.fn_mfin_oob_account_spec() s
    where not exists (
      select 1 from mfin.account a
      where a.chart_of_accounts_id = v_coa_id and a.account_code = s.account_code)
    returning 1)
  select count(*) into v_n_accounts from inserted;

  -- ⚠️ PARENTS ARE WIRED ONLY WHERE NONE IS SET. Re-parenting an account a
  --    customer has moved would be this function overwriting their decision.
  update mfin.account a
     set parent_account_id = p.id, updated_at = now(), updated_by = v_actor
  from mfin.fn_mfin_oob_account_spec() s
  join mfin.account p on p.chart_of_accounts_id = v_coa_id and p.account_code = s.parent_code
  where a.chart_of_accounts_id = v_coa_id
    and a.account_code = s.account_code
    and s.parent_code is not null
    and a.parent_account_id is null;

  -- ── 3. Payment terms ─────────────────────────────────────────────────────
  with inserted as (
    insert into mfin.payment_term (
      organization_id, term_code, term_name, due_days, status, created_by, updated_by)
    select v_org, s.term_code, s.term_name, s.due_days, 'ACTIVE', v_actor, v_actor
    from mfin.fn_mfin_oob_payment_term_spec() s
    where not exists (
      select 1 from mfin.payment_term pt
      where pt.organization_id = v_org and upper(pt.term_code::text) = upper(s.term_code))
    returning 1)
  select count(*) into v_n_terms from inserted;

  -- ── 4. Service items ─────────────────────────────────────────────────────
  -- ⚠️ SCOPED TO THIS CHART, so a second legal entity gets its own items
  --    pointing at its own accounts. Under the draft's (organization, code)
  --    uniqueness the second entity got none at all and fell back to the
  --    first entity's revenue accounts.
  with inserted as (
    insert into mfin.service_item (
      chart_of_accounts_id, item_code, item_name, unit_code, billing_model_code,
      default_revenue_account_id, default_cogs_account_id, project_required,
      status, created_by, updated_by)
    select v_coa_id, s.item_code, s.item_name, s.unit_code, s.billing_model_code,
           rev.id, cogs.id, s.project_required, 'ACTIVE', v_actor, v_actor
    from mfin.fn_mfin_oob_service_item_spec() s
    join mfin.account rev
      on rev.chart_of_accounts_id = v_coa_id and rev.account_code = s.revenue_code
    join mfin.account cogs
      on cogs.chart_of_accounts_id = v_coa_id and cogs.account_code = s.cogs_code
    where not exists (
      select 1 from mfin.service_item si
      where si.chart_of_accounts_id = v_coa_id and upper(si.item_code) = upper(s.item_code))
    returning 1)
  select count(*) into v_n_items from inserted;

  -- ── 5. Code lists, then values ───────────────────────────────────────────
  -- ⚠️ THE DEFINITIONS ARE CREATED HERE, not in a migration that would have to
  --    invent an actor for `created_by`, and not by the caller — `code_list`
  --    grants `authenticated` SELECT only. Running as definer is what makes
  --    this reachable at all, and the actor is still the real caller.
  with inserted as (
    insert into admin.code_list (list_code, list_name, status, created_by, updated_by)
    select distinct s.list_code, s.list_name, 'ACTIVE', v_actor, v_actor
    from mfin.fn_mfin_oob_code_value_spec() s
    where not exists (
      select 1 from admin.code_list cl
      where upper(cl.list_code::text) = upper(s.list_code))
    returning 1)
  select count(*) into v_n_lists from inserted;

  -- ⚠️ THE COUNTRY PACK IS FILTERED HERE, so calling again with 'IN' layers the
  --    India methods on without touching the universal ones or the US pack.
  with inserted as (
    insert into admin.code_value (
      code_list_id, organization_id, value_code, value_label, display_order,
      country_id, status, created_by, updated_by)
    select cl.id, v_org, s.value_code, s.value_label, s.display_order,
           case when s.country_code is null then null else v_country_id end,
           'ACTIVE', v_actor, v_actor
    from mfin.fn_mfin_oob_code_value_spec() s
    join admin.code_list cl on upper(cl.list_code::text) = upper(s.list_code)
    where (s.country_code is null or upper(s.country_code) = upper(btrim(p_country_code)))
      and not exists (
        select 1 from admin.code_value cv
        where cv.code_list_id = cl.id
          and cv.organization_id = v_org
          and upper(cv.value_code::text) = upper(s.value_code))
    returning 1)
  select count(*) into v_n_values from inserted;

  -- ── 6. Currencies this legal entity may transact in ──────────────────────
  -- ⚠️ THE FUNCTIONAL ROW IS DERIVED FROM `legal_entity`, never assumed to be
  --    USD. The draft also inserted USD and INR as non-functional for every
  --    entity; that is a business decision, not a foundation, so only the
  --    entity's own functional currency is activated here.
  with inserted as (
    insert into mfin.legal_entity_currency (
      legal_entity_id, currency_code, is_functional, status, created_by, updated_by)
    select le.id, le.functional_currency_code, true, 'ACTIVE', v_actor, v_actor
    from mfin.legal_entity le
    where le.id = p_legal_entity_id
      and not exists (
        select 1 from mfin.legal_entity_currency lec
        where lec.legal_entity_id = le.id and lec.is_functional)
    returning 1)
  select count(*) into v_n_ccy from inserted;

  -- ── 7. Document sequences, one per fiscal year ───────────────────────────
  with inserted as (
    insert into mfin.document_sequence (
      organization_id, legal_entity_id, document_type_code, fiscal_year_id,
      prefix, next_number, padding_length, reset_frequency, status, created_by, updated_by)
    select v_org, p_legal_entity_id, s.document_type_code, fy.id,
           s.prefix, 1, 6, 'YEARLY', 'ACTIVE', v_actor, v_actor
    from mfin.fiscal_year fy
    join mfin.fiscal_calendar fc
      on fc.id = fy.fiscal_calendar_id and fc.legal_entity_id = p_legal_entity_id
    cross join mfin.fn_mfin_oob_document_type_spec() s
    where not exists (
      select 1 from mfin.document_sequence ds
      where ds.legal_entity_id = p_legal_entity_id
        and ds.document_type_code = s.document_type_code
        and ds.fiscal_year_id = fy.id)
    returning 1)
  select count(*) into v_n_seq from inserted;

  -- ── 8. Tax pack — DELIBERATELY NOT SEEDED ────────────────────────────────
  -- ⚠️ `tax_jurisdiction` requires state_id and city_id NOT NULL, and a
  --    COUNTRY-level jurisdiction has neither. The draft filled them with the
  --    ORGANIZATION's own state and city, which records a false fact: it says
  --    "US sales tax applies in <the city the company happens to sit in>".
  --    Every downstream tax calculation would inherit that. Recorded as blocked
  --    rather than papered over; see the DB-1 report.
  return jsonb_build_object(
    'legal_entity_id',   p_legal_entity_id,
    'organization_id',   v_org,
    'country_pack',      upper(btrim(p_country_code)),
    'chart_of_accounts', v_created->'chart_of_accounts',
    'accounts_created',  v_n_accounts,
    'payment_terms_created', v_n_terms,
    'service_items_created', v_n_items,
    'code_lists_created',    v_n_lists,
    'code_values_created',   v_n_values,
    'entity_currencies_created', v_n_ccy,
    'document_sequences_created', v_n_seq,
    'tax_pack', 'BLOCKED — tax_jurisdiction requires state_id/city_id, which a COUNTRY-level jurisdiction does not have. No tax rows were written.'
  );
end $$;

-- ⚠️ NARROW EXECUTE. PUBLIC and anon get nothing; the function checks the
--    caller's privileges itself, so `authenticated` holding EXECUTE is not the
--    same as `authenticated` being able to run it.
revoke all on function mfin.fn_mfin_provision_simple_consulting(uuid, text) from public;
revoke all on function mfin.fn_mfin_provision_simple_consulting(uuid, text) from anon;
grant execute on function mfin.fn_mfin_provision_simple_consulting(uuid, text) to authenticated, service_role;

revoke all on function mfin.fn_mfin_oob_account_spec() from public;
revoke all on function mfin.fn_mfin_oob_service_item_spec() from public;
revoke all on function mfin.fn_mfin_oob_code_value_spec() from public;
revoke all on function mfin.fn_mfin_oob_payment_term_spec() from public;
revoke all on function mfin.fn_mfin_oob_document_type_spec() from public;
grant execute on function mfin.fn_mfin_oob_account_spec() to authenticated, service_role;
grant execute on function mfin.fn_mfin_oob_service_item_spec() to authenticated, service_role;
grant execute on function mfin.fn_mfin_oob_code_value_spec() to authenticated, service_role;
grant execute on function mfin.fn_mfin_oob_payment_term_spec() to authenticated, service_role;
grant execute on function mfin.fn_mfin_oob_document_type_spec() to authenticated, service_role;

comment on function mfin.fn_mfin_provision_simple_consulting(uuid, text) is
  'Seeds the Simple Consulting configuration for one legal entity. Idempotent: fills what is missing, never updates, reactivates or re-parents what exists. Actor is auth.uid(); organization is derived from the legal entity; requires CREATE on MFIN_ADM_COA, PAYTERM, CODELIST, ENTITY and SEQUENCE.';
