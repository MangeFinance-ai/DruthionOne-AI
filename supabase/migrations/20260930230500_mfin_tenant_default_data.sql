-- ═══════════════════════════════════════════════════════════════════════════════
-- 20260930230500  —  MFIN TENANT DEFAULT DATA (automatic on MFIN grant)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- THE DEFECT
--   Live (ftvphmlllttgtpmmgzvp, 2026-09-24, read-only capture): every organization
--   that holds MFIN has ZERO MFIN rows — no legal entity, fiscal calendar, year,
--   period, book, chart of accounts, account, payment term, document sequence,
--   project or currency. The write RPCs exist and are correct, so the product
--   fails on missing DATA: a customer cannot be created (no receivable account,
--   no payment term, no currency), and no invoice can be numbered (no sequence).
--   Nothing creates that data: 20260923110000's provisioner never reached this
--   database, and onboarding writes no MFIN row.
--
-- WHAT THIS MIGRATION DOES
--   1. project.customer_id becomes NULLABLE, so each legal entity can own a
--      "General" project that is not billed to one customer. Every invoice line
--      must name a project (ar/ap_invoice_line.project_id NOT NULL, unchanged);
--      General is what a line uses when the work is not a customer engagement.
--   2. Spec functions — pure IMMUTABLE VALUES lists: 62 accounts (Simple IT
--      Consulting chart), 12 service items, 102 code values, 7 payment terms,
--      4 document types, 16 ISO currencies, and a country → currency map.
--   3. mfin.fn_mfin_provision_organization_defaults(org, actor) — INTERNAL,
--      idempotent, row-by-row. For one organization it ensures:
--        currency (functional) · legal entity (from the organization) ·
--        legal-entity currency · fiscal calendar (calendar year) · the current
--        and next fiscal year with 12 OPEN periods each · primary accounting
--        book · chart of accounts + accounts + parents · payment terms ·
--        service items · code lists / values (country pack) · document
--        sequences per fiscal year · the General project.
--      It ADOPTS what exists and fills gaps; it never modifies or deletes a row
--      a customer created.
--   4. AUTOMATIC: an AFTER trigger on admin.organization_application runs the
--      provisioner whenever MFIN becomes active for an organization (insert, or
--      status false → true). Signup (fn_complete_organization_onboarding),
--      provider creation and the licensing screen all write that table, so every
--      path is covered. The platform provider organization is skipped.
--      ⚠️ A provisioning failure NEVER blocks the grant: it runs in a
--         subtransaction and is reported as a WARNING; the organization can be
--         repaired with the RPC below.
--   5. mfin.fn_mfin_setup_organization() — client "Set up MFIN" / repair RPC for
--      the caller's organization; mfin.fn_mfin_setup_status() — readiness read.
--   6. Seeds the global currencies USD and INR once, and BACKFILLS every
--      organization that already holds effective MFIN entitlement.
--
-- ACTOR (created_by / updated_by are uuid NOT NULL, no FK)
--   auth.uid() when a user is behind the write; otherwise the grant row's
--   provisioned_by / updated_by / created_by; otherwise the earliest active app
--   user of the organization, its tenant root, then the platform provider. A
--   migration has no auth.uid(), so the backfill uses the same chain.
--
-- ⚠️ TAX IS NOT SEEDED. tax_jurisdiction requires state_id and city_id NOT NULL,
--    which a country-level jurisdiction does not have; inventing them would
--    record a false fact. Invoices carry tax as a hand-entered amount.
--
-- APPLY:    supabase/migrations/20260930230500_mfin_tenant_default_data.sql  (as postgres)
-- ROLLBACK: supabase/rollbacks/20260930230500_mfin_tenant_default_data_rollback.sql
-- VERIFY:   supabase/probes/mfin_tenant_default_data_verify.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 0 — PREFLIGHT. Asserted against the live shape; refuses rather than guesses.
-- ═══════════════════════════════════════════════════════════════════════════════
do $pre$
declare v_bad text; v_type text; v_len int;
begin
  if current_user <> 'postgres' then
    raise exception 'PREFLIGHT P0 FAILED: apply as postgres, not %; these are SECURITY DEFINER routines owned by postgres.', current_user;
  end if;

  select string_agg(t.rel, ', ' order by t.rel) into v_bad
  from (values ('mfin.currency'),('mfin.legal_entity'),('mfin.legal_entity_currency'),('mfin.fiscal_calendar'),
               ('mfin.fiscal_year'),('mfin.accounting_period'),('mfin.accounting_book'),('mfin.chart_of_accounts'),
               ('mfin.account'),('mfin.payment_term'),('mfin.service_item'),('mfin.document_sequence'),
               ('mfin.project'),('admin.organization'),('admin.organization_application'),('admin.application'),
               ('admin.country'),('admin.code_list'),('admin.code_value'),('admin.app_user')) as t(rel)
  where to_regclass(t.rel) is null;
  if v_bad is not null then
    raise exception 'PREFLIGHT P1 FAILED: relation(s) not found: %', v_bad;
  end if;

  select data_type, character_maximum_length into v_type, v_len
  from information_schema.columns
  where table_schema = 'mfin' and table_name = 'currency' and column_name = 'currency_code';
  if v_type is distinct from 'character' or coalesce(v_len, 0) <> 3 then
    raise exception 'PREFLIGHT P2 FAILED: mfin.currency.currency_code is %(%), not character(3). Apply 20260930195000_mfin_currency_code_foundation first.',
      coalesce(v_type, '<missing>'), coalesce(v_len::text, 'n/a');
  end if;

  -- Every column the provisioner writes, by name. A drifted column stops here,
  -- not as a 42703 in the middle of a tenant's signup.
  select string_agg(c.t || '.' || c.c, ', ' order by c.t, c.c) into v_bad
  from (values
    ('currency','currency_name'),('currency','currency_symbol'),('currency','decimal_places'),('currency','status'),
    ('currency','created_by'),('currency','updated_by'),
    ('legal_entity','organization_id'),('legal_entity','legal_entity_code'),('legal_entity','legal_name'),
    ('legal_entity','country_id'),('legal_entity','functional_currency_code'),('legal_entity','tax_registration_number'),
    ('legal_entity','incorporation_date'),('legal_entity','status'),
    ('legal_entity_currency','legal_entity_id'),('legal_entity_currency','currency_code'),('legal_entity_currency','is_functional'),
    ('fiscal_calendar','organization_id'),('fiscal_calendar','legal_entity_id'),('fiscal_calendar','calendar_code'),
    ('fiscal_calendar','calendar_name'),('fiscal_calendar','year_start_month'),('fiscal_calendar','year_start_day'),
    ('fiscal_year','fiscal_calendar_id'),('fiscal_year','fiscal_year_name'),('fiscal_year','start_date'),('fiscal_year','end_date'),
    ('fiscal_year','status_code'),('fiscal_year','opened_at'),
    ('accounting_period','fiscal_year_id'),('accounting_period','period_number'),('accounting_period','period_name'),
    ('accounting_period','start_date'),('accounting_period','end_date'),('accounting_period','status_code'),('accounting_period','opened_at'),
    ('accounting_book','organization_id'),('accounting_book','legal_entity_id'),('accounting_book','book_code'),
    ('accounting_book','book_name'),('accounting_book','book_type'),('accounting_book','functional_currency_code'),
    ('accounting_book','fiscal_calendar_id'),
    ('chart_of_accounts','organization_id'),('chart_of_accounts','legal_entity_id'),('chart_of_accounts','coa_code'),('chart_of_accounts','coa_name'),
    ('account','chart_of_accounts_id'),('account','parent_account_id'),('account','account_code'),('account','account_name'),
    ('account','account_type_code'),('account','normal_balance_code'),('account','allow_posting'),('account','allow_manual_posting'),
    ('account','control_account'),('account','customer_required'),('account','vendor_required'),('account','project_required'),
    ('account','department_required'),('account','resource_required'),('account','tax_code_required'),('account','reconciliation_required'),
    ('account','updated_at'),
    ('payment_term','organization_id'),('payment_term','term_code'),('payment_term','term_name'),('payment_term','due_days'),
    ('service_item','chart_of_accounts_id'),('service_item','item_code'),('service_item','item_name'),('service_item','unit_code'),
    ('service_item','billing_model_code'),('service_item','default_revenue_account_id'),('service_item','default_cogs_account_id'),
    ('service_item','project_required'),
    ('document_sequence','organization_id'),('document_sequence','legal_entity_id'),('document_sequence','document_type_code'),
    ('document_sequence','fiscal_year_id'),('document_sequence','prefix'),('document_sequence','next_number'),
    ('document_sequence','padding_length'),('document_sequence','reset_frequency'),
    ('project','organization_id'),('project','legal_entity_id'),('project','customer_id'),('project','project_code'),
    ('project','project_name'),('project','payment_term_id'),('project','billing_currency_code'),('project','start_date')
  ) as c(t, c)
  where not exists (select 1 from information_schema.columns ic
                    where ic.table_schema = 'mfin' and ic.table_name = c.t and ic.column_name = c.c);
  if v_bad is not null then
    raise exception 'PREFLIGHT P3 FAILED: column(s) missing in mfin: %. Nothing has been changed.', v_bad;
  end if;

  select string_agg(c.t || '.' || c.c, ', ' order by c.t, c.c) into v_bad
  from (values ('organization','organization_code'),('organization','organization_name'),('organization','country_id'),
               ('organization','currency_code'),('organization','organization_tax_id'),('organization','establishment_date'),
               ('organization','status'),('organization_application','provisioned_by'),('organization_application','created_by'),
               ('organization_application','updated_by'),('code_list','list_code'),('code_list','list_name'),
               ('code_value','code_list_id'),('code_value','organization_id'),('code_value','value_code'),
               ('code_value','value_label'),('code_value','display_order'),('code_value','country_id'),
               ('country','country_code'),('app_user','auth_user_id'),('app_user','status')) as c(t, c)
  where not exists (select 1 from information_schema.columns ic
                    where ic.table_schema = 'admin' and ic.table_name = c.t and ic.column_name = c.c);
  if v_bad is not null then
    raise exception 'PREFLIGHT P3 FAILED: column(s) missing in admin: %', v_bad;
  end if;

  select string_agg(h.sig, ', ' order by h.sig) into v_bad
  from (values ('admin.fn_caller_organization_id()'),
               ('admin.fn_has_interface_privilege_in_org(bigint,text[],text)'),
               ('admin.fn_provider_organization_id()'),
               ('admin.fn_tenant_root_organization_id(bigint)'),
               ('admin.fn_effective_organization_application(bigint,bigint)'),
               ('mfin.fn_mfin_is_active_app_user()'),
               ('mfin.fn_mfin_issue_document_number(bigint,uuid,text,uuid)')) as h(sig)
  where to_regprocedure(h.sig) is null;
  if v_bad is not null then
    raise exception 'PREFLIGHT P4 FAILED: helper(s) absent: %', v_bad;
  end if;

  if not exists (select 1 from admin.application where application_code = 'MFIN') then
    raise exception 'PREFLIGHT P5 FAILED: application MFIN is not registered.';
  end if;

  select string_agg(i.code, ', ' order by i.code) into v_bad
  from (values ('MFIN_ADM_COA'),('MFIN_ADM_PAYTERM'),('MFIN_ADM_CODELIST'),('MFIN_ADM_ENTITY'),('MFIN_ADM_SEQUENCE')) as i(code)
  where not exists (select 1 from admin.application_interface ai where ai.interface_code = i.code and ai.status = true);
  if v_bad is not null then
    raise exception 'PREFLIGHT P6 FAILED: interface code(s) not registered and active: %', v_bad;
  end if;

  -- ⚠️ THIS MIGRATION OWNS THESE NAMES. A same-named routine with another
  --    signature would survive `create or replace` as a stranded overload.
  select string_agg(p.oid::regprocedure::text, ', ') into v_bad
  from pg_proc p
  where p.pronamespace = 'mfin'::regnamespace
    and p.proname in ('fn_mfin_provision_organization_defaults','fn_mfin_setup_organization','fn_mfin_setup_status',
                      'fn_mfin_system_actor','fn_mfin_ensure_currency','fn_mfin_ensure_fiscal_years',
                      'fn_mfin_on_organization_application_grant')
    and p.oid::regprocedure::text not in (
      'mfin.fn_mfin_provision_organization_defaults(bigint,uuid)','mfin.fn_mfin_setup_organization()',
      'mfin.fn_mfin_setup_status()','mfin.fn_mfin_system_actor(bigint)','mfin.fn_mfin_ensure_currency(text,uuid)',
      'mfin.fn_mfin_ensure_fiscal_years(uuid,date,uuid)','mfin.fn_mfin_on_organization_application_grant()');
  if v_bad is not null then
    raise exception 'PREFLIGHT P7 FAILED: unexpected overload(s) already exist: %', v_bad;
  end if;

  raise notice 'PREFLIGHT PASSED.';
end $pre$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 1 — DDL: the General project is not billed to one customer.
-- ═══════════════════════════════════════════════════════════════════════════════
-- ⚠️ ONLY THE NOT NULL. The foreign key to mfin.customer stays; a project that
--    names a customer still has to name a real one.
alter table mfin.project alter column customer_id drop not null;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 2 — SPEC FUNCTIONS. Reference data in function form; the provisioner reads
--          them and nothing else defines these lists.
-- ═══════════════════════════════════════════════════════════════════════════════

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


-- ISO 4217 reference rows the provisioner may need as a functional currency.
create or replace function mfin.fn_mfin_oob_currency_spec()
returns table (currency_code text, currency_name text, currency_symbol text, decimal_places integer)
language sql
immutable
as $$
  select * from (values
    ('USD','US Dollar','$',2),
    ('INR','Indian Rupee','₹',2),
    ('EUR','Euro','€',2),
    ('GBP','Pound Sterling','£',2),
    ('CAD','Canadian Dollar','CA$',2),
    ('AUD','Australian Dollar','A$',2),
    ('SGD','Singapore Dollar','S$',2),
    ('AED','UAE Dirham','AED',2),
    ('JPY','Japanese Yen','¥',0),
    ('CHF','Swiss Franc','CHF',2),
    ('NZD','New Zealand Dollar','NZ$',2),
    ('ZAR','South African Rand','R',2),
    ('MXN','Mexican Peso','MX$',2),
    ('BRL','Brazilian Real','R$',2),
    ('SAR','Saudi Riyal','SAR',2),
    ('MYR','Malaysian Ringgit','RM',2)
  ) as t(currency_code, currency_name, currency_symbol, decimal_places)
$$;

-- Country (ISO 3166 alpha-2) → default functional currency.
create or replace function mfin.fn_mfin_oob_country_currency_spec()
returns table (country_code text, currency_code text)
language sql
immutable
as $$
  select * from (values
    ('US','USD'),('IN','INR'),('GB','GBP'),('CA','CAD'),('AU','AUD'),('SG','SGD'),('AE','AED'),
    ('JP','JPY'),('CH','CHF'),('NZ','NZD'),('ZA','ZAR'),('MX','MXN'),('BR','BRL'),('SA','SAR'),('MY','MYR'),
    ('DE','EUR'),('FR','EUR'),('ES','EUR'),('IT','EUR'),('NL','EUR'),('IE','EUR'),('BE','EUR'),
    ('AT','EUR'),('PT','EUR'),('FI','EUR'),('GR','EUR'),('LU','EUR')
  ) as t(country_code, currency_code)
$$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 3 — INTERNAL HELPERS
-- ═══════════════════════════════════════════════════════════════════════════════

-- The audit actor when no user is behind the write (a migration, a provider
-- action replayed by an operator): the earliest active app user of the
-- organization, then of its tenant root, then of the platform provider.
create or replace function mfin.fn_mfin_system_actor(p_organization_id bigint)
returns uuid
language sql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
  select au.auth_user_id
  from admin.app_user au
  where au.status = true and au.auth_user_id is not null
    and au.organization_id in (p_organization_id,
                               admin.fn_tenant_root_organization_id(p_organization_id),
                               admin.fn_provider_organization_id())
  order by case au.organization_id
             when p_organization_id then 0
             when admin.fn_tenant_root_organization_id(p_organization_id) then 1
             else 2 end,
           au.user_id
  limit 1
$$;

-- Ensures one ISO currency row exists (global reference data). Returns the code.
create or replace function mfin.fn_mfin_ensure_currency(p_currency_code text, p_actor uuid)
returns text
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_code text := upper(btrim(coalesce(p_currency_code, '')));
begin
  if v_code !~ '^[A-Z]{3}$' then
    raise exception 'Currency code "%" is not an ISO 4217 code.', p_currency_code;
  end if;
  if exists (select 1 from mfin.currency c where c.currency_code = v_code) then
    return v_code;
  end if;
  if p_actor is null then
    raise exception 'Currency % does not exist and no actor is available to create it.', v_code;
  end if;
  insert into mfin.currency (currency_code, currency_name, currency_symbol, decimal_places, status, created_by, updated_by)
  select s.currency_code, s.currency_name, s.currency_symbol, s.decimal_places, 'ACTIVE', p_actor, p_actor
  from mfin.fn_mfin_oob_currency_spec() s where s.currency_code = v_code;
  if not found then
    raise exception 'Currency % is not in the built-in ISO list and does not exist in mfin.currency. An operator must add it first.', v_code;
  end if;
  return v_code;
end $$;

-- Ensures, for one legal entity, a fiscal year (12 OPEN monthly periods) exists
-- for every year from the one containing current_date through p_through, plus the
-- document sequences for each of those years. Adopts the entity's first active
-- calendar. Never touches a year that overlaps one already defined.
create or replace function mfin.fn_mfin_ensure_fiscal_years(p_legal_entity_id uuid, p_through date, p_actor uuid)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_cal uuid; v_month int; v_day int;
  v_date date; v_start date; v_end date; v_fy uuid; v_name text;
  v_years int := 0; v_periods int := 0; v_seq int := 0; v_i int;
begin
  select le.organization_id into v_org from mfin.legal_entity le where le.id = p_legal_entity_id;
  if v_org is null then raise exception 'Legal entity % does not exist.', p_legal_entity_id; end if;

  select fc.id, fc.year_start_month, fc.year_start_day into v_cal, v_month, v_day
  from mfin.fiscal_calendar fc
  where fc.legal_entity_id = p_legal_entity_id and fc.status = 'ACTIVE'
  order by fc.created_at, fc.id limit 1;
  if v_cal is null then
    raise exception 'Legal entity % has no active fiscal calendar.', p_legal_entity_id;
  end if;
  v_month := greatest(1, least(12, coalesce(v_month, 1)));
  v_day   := greatest(1, least(28, coalesce(v_day, 1)));

  v_date := current_date;
  while v_date <= greatest(p_through, current_date) loop
    -- the fiscal year of this calendar that contains v_date
    v_start := make_date(extract(year from v_date)::int, v_month, v_day);
    if v_start > v_date then v_start := (v_start - interval '1 year')::date; end if;
    v_end := (v_start + interval '1 year' - interval '1 day')::date;

    select fy.id into v_fy from mfin.fiscal_year fy
    where fy.fiscal_calendar_id = v_cal and fy.start_date <= v_date and fy.end_date >= v_date
    order by fy.start_date limit 1;

    if v_fy is null and not exists (
         select 1 from mfin.fiscal_year fy
         where fy.fiscal_calendar_id = v_cal and fy.start_date <= v_end and fy.end_date >= v_start) then
      v_name := case when v_month = 1 and v_day = 1 then 'FY' || to_char(v_start, 'YYYY')
                     else 'FY' || to_char(v_start, 'YYYY') || '-' || to_char(v_end, 'YY') end;
      insert into mfin.fiscal_year (fiscal_calendar_id, fiscal_year_name, start_date, end_date, status_code, opened_at,
                                    status, created_by, updated_by)
      values (v_cal, v_name, v_start, v_end, 'OPEN', now(), 'ACTIVE', p_actor, p_actor)
      returning id into v_fy;
      v_years := v_years + 1;
    end if;

    if v_fy is not null then
      -- periods: only the missing period numbers are added
      for v_i in 1..12 loop
        if not exists (select 1 from mfin.accounting_period ap where ap.fiscal_year_id = v_fy and ap.period_number = v_i) then
          insert into mfin.accounting_period (fiscal_year_id, period_number, period_name, start_date, end_date,
                                              status_code, opened_at, status, created_by, updated_by)
          select v_fy, v_i, to_char(fy.start_date + make_interval(months => v_i - 1), 'Mon YYYY'),
                 (fy.start_date + make_interval(months => v_i - 1))::date,
                 least(fy.end_date, (fy.start_date + make_interval(months => v_i) - interval '1 day')::date),
                 'OPEN', now(), 'ACTIVE', p_actor, p_actor
          from mfin.fiscal_year fy
          where fy.id = v_fy and (fy.start_date + make_interval(months => v_i - 1))::date <= fy.end_date;
          if found then v_periods := v_periods + 1; end if;
        end if;
      end loop;

      -- one document sequence per canonical document type, per year
      with inserted as (
        insert into mfin.document_sequence (organization_id, legal_entity_id, document_type_code, fiscal_year_id,
                                            prefix, next_number, padding_length, reset_frequency, status,
                                            created_by, updated_by)
        select v_org, p_legal_entity_id, s.document_type_code, v_fy, rtrim(s.prefix, '-'), 1, 6, 'YEARLY', 'ACTIVE',
               p_actor, p_actor
        from mfin.fn_mfin_oob_document_type_spec() s
        where not exists (select 1 from mfin.document_sequence ds
                          where ds.organization_id = v_org and ds.legal_entity_id = p_legal_entity_id
                            and ds.document_type_code = s.document_type_code and ds.fiscal_year_id = v_fy)
        returning 1)
      select v_seq + count(*) into v_seq from inserted;
    end if;

    v_date := (v_start + interval '1 year')::date;   -- next fiscal year
    v_fy := null;
  end loop;

  return jsonb_build_object('fiscal_years_created', v_years, 'periods_created', v_periods,
                            'document_sequences_created', v_seq);
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 4 — THE PROVISIONER (internal; idempotent; adopts, never overwrites)
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_provision_organization_defaults(p_organization_id bigint, p_actor uuid)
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
  v_out        jsonb := '{}'::jsonb;
begin
  if p_organization_id is null then
    raise exception 'An organization is required.';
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
  select coa.id into v_coa from mfin.chart_of_accounts coa
  where coa.legal_entity_id = v_le and coa.coa_code = 'SIMPLE-IT-CONSULTING';
  if v_coa is null and not exists (select 1 from mfin.chart_of_accounts coa where coa.legal_entity_id = v_le) then
    insert into mfin.chart_of_accounts (organization_id, legal_entity_id, coa_code, coa_name, status, created_by, updated_by)
    values (p_organization_id, v_le, 'SIMPLE-IT-CONSULTING', 'Simple IT Consulting Chart of Accounts', 'ACTIVE', v_actor, v_actor)
    returning id into v_coa;
    v_out := v_out || jsonb_build_object('chart_of_accounts', 'created');
  elsif v_coa is null then
    v_out := v_out || jsonb_build_object('chart_of_accounts', 'custom chart present; not modified');
  else
    v_out := v_out || jsonb_build_object('chart_of_accounts', 'completed');
  end if;

  if v_coa is not null then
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
      where not exists (select 1 from mfin.account a where a.chart_of_accounts_id = v_coa and a.account_code = s.account_code)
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

    -- service items, scoped to this chart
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
    'chart_of_accounts_id', v_coa, 'functional_currency', v_ccy, 'country', v_country);
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 5 — AUTOMATIC ON MFIN GRANT
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_on_organization_application_grant()
returns trigger
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_result jsonb;
begin
  -- Only a row ENTERING the active state for MFIN claims new entitlement.
  if new.status is not true then return null; end if;
  if tg_op = 'UPDATE' and old.status is true
     and old.application_id = new.application_id and old.organization_id = new.organization_id then
    return null;
  end if;
  if not exists (select 1 from admin.application a
                 where a.application_id = new.application_id and a.application_code = 'MFIN') then
    return null;
  end if;
  if new.organization_id = admin.fn_provider_organization_id() then
    return null;
  end if;

  -- ⚠️ A SUBTRANSACTION: provisioning either completes or leaves nothing behind,
  --    and a failure here never refuses the grant itself. Signup must not break
  --    because, say, a currency is unknown; fn_mfin_setup_organization repairs.
  begin
    v_result := mfin.fn_mfin_provision_organization_defaults(
                  new.organization_id,
                  coalesce(auth.uid(), new.provisioned_by, new.updated_by, new.created_by));
  exception when others then
    raise warning 'MFIN default data could not be provisioned for organization %: % (SQLSTATE %). Run mfin.fn_mfin_setup_organization() to repair.',
      new.organization_id, sqlerrm, sqlstate;
  end;
  return null;
end $$;

drop trigger if exists trg_mfin_provision_on_grant on admin.organization_application;
create trigger trg_mfin_provision_on_grant
  after insert or update of status, application_id, organization_id on admin.organization_application
  for each row
  when (new.status is true)
  execute function mfin.fn_mfin_on_organization_application_grant();

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 6 — CLIENT RPCs
-- ═══════════════════════════════════════════════════════════════════════════════

-- "Set up MFIN" / repair, for the caller's current organization.
create or replace function mfin.fn_mfin_setup_organization()
returns jsonb
language plpgsql
volatile
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_actor uuid := auth.uid(); v_org bigint; v_missing text;
begin
  if v_actor is null then raise exception 'Not authenticated.' using errcode = '28000'; end if;
  if not mfin.fn_mfin_is_active_app_user() then
    raise exception 'No active app user for the current session.' using errcode = '42501';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;

  select string_agg(code, ', ' order by code) into v_missing
  from (values ('MFIN_ADM_COA'), ('MFIN_ADM_PAYTERM'), ('MFIN_ADM_CODELIST'),
               ('MFIN_ADM_ENTITY'), ('MFIN_ADM_SEQUENCE')) as t(code)
  where not admin.fn_has_interface_privilege_in_org(v_org, array[t.code], 'CREATE');
  if v_missing is not null then
    raise exception 'You do not have permission to set up MFIN for this organization. Missing CREATE on: %.', v_missing
      using errcode = '42501';
  end if;

  return mfin.fn_mfin_provision_organization_defaults(v_org, v_actor);
end $$;

-- Readiness of the caller's organization. Counts only; no business data.
create or replace function mfin.fn_mfin_setup_status()
returns jsonb
language plpgsql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_app bigint; v_entitled boolean; v_le uuid; v_ccy text;
  v_books int; v_accounts int; v_terms int; v_seq int; v_periods int; v_general boolean;
  v_missing text[] := array[]::text[];
begin
  if auth.uid() is null then raise exception 'Not authenticated.' using errcode = '28000'; end if;
  if not mfin.fn_mfin_is_active_app_user() then
    raise exception 'No active app user for the current session.' using errcode = '42501';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;

  select application_id into v_app from admin.application where application_code = 'MFIN' and status = true;
  v_entitled := v_app is not null and coalesce(admin.fn_effective_organization_application(v_org, v_app), false)
                and v_org is distinct from admin.fn_provider_organization_id();

  select le.id, le.functional_currency_code into v_le, v_ccy from mfin.legal_entity le
  where le.organization_id = v_org and le.status = 'ACTIVE' order by le.created_at, le.id limit 1;

  select count(*) into v_books from mfin.accounting_book ab where ab.organization_id = v_org and ab.status = 'ACTIVE';
  select count(*) into v_accounts from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id
   where c.organization_id = v_org and a.status = 'ACTIVE' and a.allow_posting;
  select count(*) into v_terms from mfin.payment_term pt where pt.organization_id = v_org and pt.status = 'ACTIVE';
  select count(*) into v_seq from mfin.document_sequence ds
    join mfin.fiscal_year fy on fy.id = ds.fiscal_year_id
   where ds.organization_id = v_org and ds.status = 'ACTIVE' and current_date between fy.start_date and fy.end_date;
  select count(*) into v_periods from mfin.accounting_period ap
    join mfin.fiscal_year fy on fy.id = ap.fiscal_year_id
    join mfin.fiscal_calendar fc on fc.id = fy.fiscal_calendar_id
   where fc.organization_id = v_org and current_date between ap.start_date and ap.end_date;
  select exists (select 1 from mfin.project p where p.organization_id = v_org and upper(p.project_code) = 'GENERAL')
    into v_general;

  if v_le is null then v_missing := array_append(v_missing, 'legal entity'::text); end if;
  if v_books = 0 then v_missing := array_append(v_missing, 'accounting book'::text); end if;
  if v_accounts = 0 then v_missing := array_append(v_missing, 'chart of accounts'::text); end if;
  if v_terms = 0 then v_missing := array_append(v_missing, 'payment terms'::text); end if;
  if v_periods = 0 then v_missing := array_append(v_missing, 'open accounting period for today'::text); end if;
  if v_seq < 4 then v_missing := array_append(v_missing, 'document numbering for this fiscal year'::text); end if;
  if not v_general then v_missing := array_append(v_missing, 'General project'::text); end if;

  return jsonb_build_object(
    'organizationId', v_org, 'entitled', v_entitled, 'ready', v_entitled and cardinality(v_missing) = 0,
    'functionalCurrency', v_ccy, 'legalEntityId', v_le, 'books', v_books, 'postableAccounts', v_accounts,
    'paymentTerms', v_terms, 'currentPeriods', v_periods, 'currentSequences', v_seq,
    'generalProject', v_general, 'missing', to_jsonb(v_missing),
    'canSetUp', admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_ADM_ENTITY'], 'CREATE'));
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 7 — ACLs. New routines are PUBLIC-executable until revoked.
-- ═══════════════════════════════════════════════════════════════════════════════
do $acl$
declare v_sig text; v_role text;
begin
  -- internal: nobody but postgres / service_role
  foreach v_sig in array array[
    'mfin.fn_mfin_provision_organization_defaults(bigint,uuid)', 'mfin.fn_mfin_system_actor(bigint)',
    'mfin.fn_mfin_ensure_currency(text,uuid)', 'mfin.fn_mfin_ensure_fiscal_years(uuid,date,uuid)',
    'mfin.fn_mfin_on_organization_application_grant()'] loop
    execute format('revoke all on function %s from public', v_sig);
    foreach v_role in array array['anon','authenticated'] loop
      if exists (select 1 from pg_roles where rolname = v_role) then
        execute format('revoke all on function %s from %I', v_sig, v_role);
      end if;
    end loop;
    if exists (select 1 from pg_roles where rolname = 'service_role') then
      execute format('grant execute on function %s to service_role', v_sig);
    end if;
  end loop;

  -- the product calls these
  foreach v_sig in array array['mfin.fn_mfin_setup_organization()', 'mfin.fn_mfin_setup_status()'] loop
    execute format('revoke all on function %s from public', v_sig);
    if exists (select 1 from pg_roles where rolname = 'anon') then
      execute format('revoke all on function %s from anon', v_sig);
    end if;
    foreach v_role in array array['authenticated','service_role'] loop
      if exists (select 1 from pg_roles where rolname = v_role) then
        execute format('grant execute on function %s to %I', v_sig, v_role);
      end if;
    end loop;
  end loop;

  -- reference-data spec functions: readable, touch no table
  foreach v_sig in array array[
    'mfin.fn_mfin_oob_account_spec()', 'mfin.fn_mfin_oob_service_item_spec()', 'mfin.fn_mfin_oob_code_value_spec()',
    'mfin.fn_mfin_oob_payment_term_spec()', 'mfin.fn_mfin_oob_document_type_spec()',
    'mfin.fn_mfin_oob_currency_spec()', 'mfin.fn_mfin_oob_country_currency_spec()'] loop
    execute format('revoke all on function %s from public', v_sig);
    if exists (select 1 from pg_roles where rolname = 'anon') then
      execute format('revoke all on function %s from anon', v_sig);
    end if;
    foreach v_role in array array['authenticated','service_role'] loop
      if exists (select 1 from pg_roles where rolname = v_role) then
        execute format('grant execute on function %s to %I', v_sig, v_role);
      end if;
    end loop;
  end loop;
end $acl$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 8 — GLOBAL CURRENCIES, THEN BACKFILL EVERY ENTITLED ORGANIZATION
-- ═══════════════════════════════════════════════════════════════════════════════
do $seed$
declare v_actor uuid; v_org record; v_res jsonb; v_app bigint; v_n int := 0;
begin
  v_actor := mfin.fn_mfin_system_actor(admin.fn_provider_organization_id());
  if v_actor is null then
    raise notice 'No platform actor exists yet: USD/INR are not seeded here; the provisioner creates a currency when an organization first needs it.';
  else
    perform mfin.fn_mfin_ensure_currency('USD', v_actor);
    perform mfin.fn_mfin_ensure_currency('INR', v_actor);
  end if;

  select application_id into v_app from admin.application where application_code = 'MFIN' and status = true;
  for v_org in
    select distinct oa.organization_id,
           coalesce(oa.provisioned_by, oa.updated_by, oa.created_by) as actor
    from admin.organization_application oa
    join admin.organization o on o.organization_id = oa.organization_id and o.status = true
    where oa.application_id = v_app and oa.status = true
      and oa.organization_id is distinct from admin.fn_provider_organization_id()
      and admin.fn_effective_organization_application(oa.organization_id, v_app)
    order by oa.organization_id
  loop
    -- ⚠️ NOT swallowed here: a backfill that cannot complete stops the migration
    --    and names the organization, so nothing half-applies silently.
    v_res := mfin.fn_mfin_provision_organization_defaults(v_org.organization_id, v_org.actor);
    v_n := v_n + 1;
    raise notice 'MFIN defaults for organization %: %', v_org.organization_id, v_res;
  end loop;
  raise notice 'BACKFILL: % organization(s) provisioned.', v_n;
end $seed$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 9 — POST-CONDITIONS
-- ═══════════════════════════════════════════════════════════════════════════════
do $post$
declare v_bad text; v_n int; v_app bigint;
begin
  select string_agg(e.sig, ', ') into v_bad
  from (values ('mfin.fn_mfin_provision_organization_defaults(bigint,uuid)'),('mfin.fn_mfin_setup_organization()'),
               ('mfin.fn_mfin_setup_status()'),('mfin.fn_mfin_on_organization_application_grant()'),
               ('mfin.fn_mfin_ensure_fiscal_years(uuid,date,uuid)'),('mfin.fn_mfin_ensure_currency(text,uuid)'),
               ('mfin.fn_mfin_system_actor(bigint)'),('mfin.fn_mfin_oob_account_spec()'),('mfin.fn_mfin_oob_currency_spec()')) as e(sig)
  where to_regprocedure(e.sig) is null;
  if v_bad is not null then raise exception 'POST Q1 FAILED: not created: %', v_bad; end if;

  select count(*) into v_n from mfin.fn_mfin_oob_account_spec();
  if v_n <> 62 then raise exception 'POST Q2 FAILED: account spec returns % rows, not 62.', v_n; end if;
  select count(*) into v_n from mfin.fn_mfin_oob_code_value_spec();
  if v_n <> 102 then raise exception 'POST Q2 FAILED: code value spec returns % rows, not 102.', v_n; end if;

  if not exists (select 1 from pg_trigger where tgrelid = 'admin.organization_application'::regclass
                   and tgname = 'trg_mfin_provision_on_grant' and tgenabled = 'O') then
    raise exception 'POST Q3 FAILED: trg_mfin_provision_on_grant is missing or disabled.';
  end if;

  if exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'project'
               and column_name = 'customer_id' and is_nullable = 'NO') then
    raise exception 'POST Q4 FAILED: mfin.project.customer_id is still NOT NULL.';
  end if;

  select string_agg(p.oid::regprocedure::text, ', ') into v_bad
  from pg_proc p where p.pronamespace = 'mfin'::regnamespace
    and p.proname in ('fn_mfin_provision_organization_defaults','fn_mfin_setup_organization','fn_mfin_setup_status',
                      'fn_mfin_on_organization_application_grant','fn_mfin_ensure_fiscal_years','fn_mfin_ensure_currency',
                      'fn_mfin_system_actor')
    and (not p.prosecdef or pg_get_userbyid(p.proowner) <> 'postgres'
         or not coalesce(array_to_string(p.proconfig, ' ') like '%search_path=mfin, admin, pg_temp%', false)
         or has_function_privilege('public', p.oid, 'EXECUTE'));
  if v_bad is not null then raise exception 'POST Q5 FAILED: posture wrong on %', v_bad; end if;

  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    if has_function_privilege('authenticated', 'mfin.fn_mfin_provision_organization_defaults(bigint,uuid)', 'EXECUTE') then
      raise exception 'POST Q6 FAILED: authenticated can call the internal provisioner directly.';
    end if;
    if not has_function_privilege('authenticated', 'mfin.fn_mfin_setup_organization()', 'EXECUTE') then
      raise exception 'POST Q6 FAILED: authenticated cannot call fn_mfin_setup_organization.';
    end if;
  end if;

  -- Q7. every entitled, non-provider organization now has the core defaults
  select application_id into v_app from admin.application where application_code = 'MFIN' and status = true;
  select string_agg(o.organization_id::text, ', ') into v_bad
  from admin.organization o
  where o.status = true and o.organization_id is distinct from admin.fn_provider_organization_id()
    and admin.fn_effective_organization_application(o.organization_id, v_app)
    and exists (select 1 from admin.organization_application oa
                where oa.organization_id = o.organization_id and oa.application_id = v_app and oa.status)
    and not (exists (select 1 from mfin.legal_entity le where le.organization_id = o.organization_id)
         and exists (select 1 from mfin.accounting_book ab where ab.organization_id = o.organization_id)
         and exists (select 1 from mfin.payment_term pt where pt.organization_id = o.organization_id)
         and exists (select 1 from mfin.document_sequence ds where ds.organization_id = o.organization_id)
         and exists (select 1 from mfin.project p where p.organization_id = o.organization_id and p.project_code = 'GENERAL'));
  if v_bad is not null then raise exception 'POST Q7 FAILED: organization(s) % hold MFIN but are not provisioned.', v_bad; end if;

  raise notice 'POST-CONDITIONS PASSED.';
end $post$;

commit;
