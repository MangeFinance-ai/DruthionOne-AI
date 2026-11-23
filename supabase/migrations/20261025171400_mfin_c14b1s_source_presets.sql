-- Druthion One / MFin C14b-1s — import presets for the common source systems (all COMMUNITY).
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c14b1s_01_source_presets_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c14b1s_01_source_presets_VERIFY.sql
-- Rolled-back test: supabase/ats-adoption/mfin_c14b1s_01_source_presets_TEST.sql
--
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. Reference data only; no business record.
-- ⚠️ Applies after C14b-1 and C14b-3 (opening-tb presets).
--
-- ============================================================================
-- WHAT (owner decision 8)
-- ============================================================================
--   34 rows in mfin.import_preset, every one confidence COMMUNITY (decision 8: "community until real samples arrive"),
--   file formats CSV and XLSX only (no Tally XML yet):
--     TALLY, QBO (QuickBooks Online), QBD (QuickBooks Desktop), NETSUITE, XERO  × customer, vendor, account, open-ar,
--                                                                               open-ap, opening-tb   = 30
--     BILLCOM (Bill.com)                                                        × customer, vendor, open-ar, open-ap = 4
--   Each preset is a column mapping (field → the source's usual column names, first match wins, case-insensitive) and
--   declarative transforms (date format, number format, sign convention, value maps for account types). The shape is
--   checked by C14b-1's trigger (fn_mfin_import_mapping_problems), exactly as a saved mapping is.
--
-- ============================================================================
-- DECISIONS (flagged)
-- ============================================================================
--   D1  Column names are taken from each product's standard list / report exports as commonly documented; none has been
--       checked against a real file of ours, hence COMMUNITY. The screen must show COMMUNITY presets as "check the
--       column match before importing", and the user can save an edited copy as a mapping.
--   D2  Dates: QBO, QBD, NETSUITE, BILLCOM MM/DD/YYYY (US exports); XERO DD/MM/YYYY (AU/NZ/UK default); TALLY D-MMM-YY
--       ("1-Apr-24"). An export in another regional format must be mapped by the user — the ETL refuses a date that does
--       not parse, it never guesses.
--   D3  Numbers: TALLY INDIAN_GROUPED (12,34,567.89); the others COMMA_GROUPED (1,234,567.89).
--   D4  Sign: TALLY open-ar / open-ap / opening-tb DR_CR_SUFFIX ("1,234.00 Dr"); the ETL reads the suffix as the side.
--       For open items the amount imported is the magnitude on the expected side (Dr for receivables, Cr for payables);
--       an opposite-side amount (an advance) is left to the server, which refuses non-positive amounts. Others AS_IS.
--   D5  Account types: valueMaps from each product's account types / Tally's primary groups to MFin's six types. A type
--       not in the map passes through unchanged and the import refuses it by name — nothing is guessed.
--   D6  Products without customer / vendor / account codes (Tally, QBO, Bill.com) map the code to the source's name or
--       account number column first; a name longer than the code limit is refused by the import, row by row.
--   D7  No GENERIC_CSV opening-tb preset: the generic template is fn_mfin_import_template('opening-tb'), and C14b-1's
--       TEST counts exactly six GENERIC_CSV presets.
--   D8  opening-tb presets map accountCode to the source's account number / name column: an opening trial balance is
--       imported by MFin account code, so the user maps old codes to MFin's (or uses the crosswalk for the Compare).
--
-- Schema: mfin. Transactional.

begin;

do $$
begin
  if to_regclass('mfin.import_preset') is null then raise exception 'C14b-1s preflight: C14b-1 is not applied. Nothing was changed.'; end if;
  if to_regprocedure('mfin.fn_mfin_import_tb_check(bigint,uuid,date,jsonb)') is null then raise exception 'C14b-1s preflight: C14b-3 is not applied (opening-tb). Nothing was changed.'; end if;
  if exists (select 1 from mfin.import_preset where source_system <> 'GENERIC_CSV') then
    raise exception 'C14b-1s preflight: source-system presets already exist (already applied?). Nothing was changed.';
  end if;
  if (select count(*) from mfin.import_preset where source_system = 'GENERIC_CSV') <> 6 then
    raise exception 'C14b-1s preflight (drift): expected the six GENERIC_CSV presets of C14b-1. Nothing was changed.';
  end if;
  if (select pg_get_constraintdef(oid) from pg_constraint where conname = 'import_preset_source_system_check') not like '%BILLCOM%' then
    raise exception 'C14b-1s preflight (drift): import_preset.source_system does not allow the source systems. Nothing was changed.';
  end if;
end $$;

with acct_types(src, m) as (values
  ('TALLY', '{"Bank Accounts":"ASSET","Cash-in-Hand":"ASSET","Current Assets":"ASSET","Fixed Assets":"ASSET","Investments":"ASSET","Loans & Advances (Asset)":"ASSET","Deposits (Asset)":"ASSET","Stock-in-Hand":"ASSET","Sundry Debtors":"ASSET","Misc. Expenses (ASSET)":"ASSET","Current Liabilities":"LIABILITY","Duties & Taxes":"LIABILITY","Provisions":"LIABILITY","Sundry Creditors":"LIABILITY","Loans (Liability)":"LIABILITY","Bank OD A/c":"LIABILITY","Secured Loans":"LIABILITY","Unsecured Loans":"LIABILITY","Capital Account":"EQUITY","Reserves & Surplus":"EQUITY","Sales Accounts":"REVENUE","Direct Incomes":"REVENUE","Indirect Incomes":"REVENUE","Purchase Accounts":"COST_OF_REVENUE","Direct Expenses":"COST_OF_REVENUE","Indirect Expenses":"EXPENSE"}'::jsonb),
  ('QBO', '{"Bank":"ASSET","Accounts receivable (A/R)":"ASSET","Other Current Assets":"ASSET","Fixed Assets":"ASSET","Other Assets":"ASSET","Accounts payable (A/P)":"LIABILITY","Credit Card":"LIABILITY","Other Current Liabilities":"LIABILITY","Long Term Liabilities":"LIABILITY","Equity":"EQUITY","Income":"REVENUE","Other Income":"REVENUE","Cost of Goods Sold":"COST_OF_REVENUE","Expenses":"EXPENSE","Other Expense":"EXPENSE"}'::jsonb),
  ('QBD', '{"Bank":"ASSET","Accounts Receivable":"ASSET","Other Current Asset":"ASSET","Fixed Asset":"ASSET","Other Asset":"ASSET","Accounts Payable":"LIABILITY","Credit Card":"LIABILITY","Other Current Liability":"LIABILITY","Long Term Liability":"LIABILITY","Equity":"EQUITY","Income":"REVENUE","Other Income":"REVENUE","Cost of Goods Sold":"COST_OF_REVENUE","Expense":"EXPENSE","Other Expense":"EXPENSE"}'::jsonb),
  ('NETSUITE', '{"Bank":"ASSET","Accounts Receivable":"ASSET","Unbilled Receivable":"ASSET","Other Current Asset":"ASSET","Fixed Asset":"ASSET","Other Asset":"ASSET","Deferred Expense":"ASSET","Accounts Payable":"LIABILITY","Credit Card":"LIABILITY","Other Current Liability":"LIABILITY","Long Term Liability":"LIABILITY","Deferred Revenue":"LIABILITY","Equity":"EQUITY","Income":"REVENUE","Other Income":"REVENUE","Cost of Goods Sold":"COST_OF_REVENUE","Expense":"EXPENSE","Other Expense":"EXPENSE"}'::jsonb),
  ('XERO', '{"Bank":"ASSET","Current Asset":"ASSET","Fixed Asset":"ASSET","Inventory":"ASSET","Non-current Asset":"ASSET","Prepayment":"ASSET","Current Liability":"LIABILITY","Liability":"LIABILITY","Non-current Liability":"LIABILITY","Equity":"EQUITY","Revenue":"REVENUE","Sales":"REVENUE","Other Income":"REVENUE","Direct Costs":"COST_OF_REVENUE","Expense":"EXPENSE","Overhead":"EXPENSE","Depreciation":"EXPENSE"}'::jsonb)),
fmt(src, label, t) as (values
  ('TALLY', 'Tally', '{"dateFormat":"D-MMM-YY","numberFormat":"INDIAN_GROUPED","signConvention":"AS_IS","headerRow":1}'::jsonb),
  ('QBO', 'QuickBooks Online', '{"dateFormat":"MM/DD/YYYY","numberFormat":"COMMA_GROUPED","signConvention":"AS_IS","headerRow":1}'::jsonb),
  ('QBD', 'QuickBooks Desktop', '{"dateFormat":"MM/DD/YYYY","numberFormat":"COMMA_GROUPED","signConvention":"AS_IS","headerRow":1}'::jsonb),
  ('NETSUITE', 'NetSuite', '{"dateFormat":"MM/DD/YYYY","numberFormat":"COMMA_GROUPED","signConvention":"AS_IS","headerRow":1}'::jsonb),
  ('XERO', 'Xero', '{"dateFormat":"DD/MM/YYYY","numberFormat":"COMMA_GROUPED","signConvention":"AS_IS","headerRow":1}'::jsonb),
  ('BILLCOM', 'Bill.com', '{"dateFormat":"MM/DD/YYYY","numberFormat":"COMMA_GROUPED","signConvention":"AS_IS","headerRow":1}'::jsonb)),
p(src, typ, report, mapping, extra) as (values
  -- Tally (ledger masters exported to Excel; Bills Receivable / Bills Payable; Trial Balance)
  ('TALLY', 'customer', 'Sundry Debtors ledgers', '{"code":["Ledger Code","Alias","Name","Ledger Name"],"name":["Name","Ledger Name","Mailing Name"],"legalName":["Mailing Name"],"billingEmail":["E-Mail","Email"],"taxIdentifier":["GSTIN/UIN","GSTIN","PAN/IT No."],"primaryContactName":["Contact Person"],"primaryContactPhone":["Phone No.","Mobile No."],"addressLine1":["Address","Address 1"],"postalCode":["Pincode","PIN Code"]}'::jsonb, '{}'::jsonb),
  ('TALLY', 'vendor', 'Sundry Creditors ledgers', '{"code":["Ledger Code","Alias","Name","Ledger Name"],"name":["Name","Ledger Name","Mailing Name"],"legalName":["Mailing Name"],"vendorEmail":["E-Mail","Email"],"taxIdentifier":["GSTIN/UIN","GSTIN","PAN/IT No."],"primaryContactName":["Contact Person"],"primaryContactPhone":["Phone No.","Mobile No."],"addressLine1":["Address","Address 1"],"postalCode":["Pincode","PIN Code"]}'::jsonb, '{}'::jsonb),
  ('TALLY', 'account', 'List of Ledgers (with group)', '{"code":["Ledger Code","Alias","Name","Ledger Name"],"name":["Name","Ledger Name"],"type":["Under","Group","Primary Group"]}'::jsonb, '{}'::jsonb),
  ('TALLY', 'open-ar', 'Bills Receivable', '{"customerCode":["Party''s Name","Party Name","Ledger Name"],"reference":["Ref. No.","Ref No","Bill No."],"invoiceDate":["Date","Bill Date"],"dueDate":["Due on","Due Date"],"amount":["Pending Amount","Pending","Amount"]}'::jsonb, '{"signConvention":"DR_CR_SUFFIX"}'::jsonb),
  ('TALLY', 'open-ap', 'Bills Payable', '{"vendorCode":["Party''s Name","Party Name","Ledger Name"],"reference":["Ref. No.","Ref No","Bill No."],"invoiceDate":["Date","Bill Date"],"dueDate":["Due on","Due Date"],"amount":["Pending Amount","Pending","Amount"]}'::jsonb, '{"signConvention":"DR_CR_SUFFIX"}'::jsonb),
  ('TALLY', 'opening-tb', 'Trial Balance (closing balance)', '{"accountCode":["Ledger Code","Alias","Particulars","Ledger Name"],"debit":["Debit","Closing Balance Debit","Dr"],"credit":["Credit","Closing Balance Credit","Cr"]}'::jsonb, '{"signConvention":"DR_CR_SUFFIX"}'::jsonb),
  -- QuickBooks Online (Customer / Vendor list exports; Chart of Accounts; Open Invoices; Unpaid Bills; Trial Balance)
  ('QBO', 'customer', 'Customers list', '{"code":["Customer","Display Name","Name"],"name":["Company","Company name","Customer","Display Name"],"billingEmail":["Email"],"taxIdentifier":["Tax ID","Tax Registration Number"],"primaryContactName":["Full name","Contact"],"primaryContactPhone":["Phone","Phone Numbers"],"addressLine1":["Billing Address","Billing Street","Bill Address"],"postalCode":["Billing ZIP","Billing Zip","Billing Postal Code"],"paymentTermCode":["Terms"],"currencyCode":["Currency"]}'::jsonb, '{}'::jsonb),
  ('QBO', 'vendor', 'Vendors list', '{"code":["Vendor","Display Name","Name"],"name":["Company","Company name","Vendor","Display Name"],"vendorEmail":["Email"],"taxIdentifier":["Tax ID","Business ID No."],"primaryContactName":["Full name","Contact"],"primaryContactPhone":["Phone","Phone Numbers"],"addressLine1":["Address","Street"],"postalCode":["ZIP","Zip","Postal Code"],"paymentTermCode":["Terms"],"currencyCode":["Currency"],"is1099":["Track payments for 1099","1099 Tracking"]}'::jsonb, '{}'::jsonb),
  ('QBO', 'account', 'Chart of Accounts', '{"code":["Account #","Number","Account Number"],"name":["Account","Name","Full name"],"type":["Type","Account Type"]}'::jsonb, '{}'::jsonb),
  ('QBO', 'open-ar', 'Open Invoices', '{"customerCode":["Customer","Name","Customer full name"],"reference":["Num","No.","Invoice #"],"invoiceDate":["Date","Invoice Date"],"dueDate":["Due Date","Due date"],"amount":["Open Balance","Open balance","Balance"],"currencyCode":["Currency"]}'::jsonb, '{}'::jsonb),
  ('QBO', 'open-ap', 'Unpaid Bills', '{"vendorCode":["Vendor","Name","Vendor full name"],"reference":["Num","No.","Bill No."],"invoiceDate":["Date","Bill Date"],"dueDate":["Due Date","Due date"],"amount":["Open Balance","Open balance","Balance"],"currencyCode":["Currency"]}'::jsonb, '{}'::jsonb),
  ('QBO', 'opening-tb', 'Trial Balance', '{"accountCode":["Account #","Account Number","Account"],"debit":["Debit"],"credit":["Credit"]}'::jsonb, '{}'::jsonb),
  -- QuickBooks Desktop (Customer / Vendor list exports; Account Listing; Open Invoices; Unpaid Bills Detail; Trial Balance)
  ('QBD', 'customer', 'Customer:Job list', '{"code":["Customer","Name","Customer:Job"],"name":["Company","Company Name","Customer","Name"],"billingEmail":["Main Email","Email"],"taxIdentifier":["Resale Num","Tax ID"],"primaryContactName":["Primary Contact","Contact"],"primaryContactPhone":["Main Phone","Phone"],"addressLine1":["Bill to 1","Bill To 1","Billing Address 1"],"postalCode":["Bill to ZIP","Bill To Zip","Billing Zip"],"paymentTermCode":["Terms"],"currencyCode":["Currency"]}'::jsonb, '{}'::jsonb),
  ('QBD', 'vendor', 'Vendor list', '{"code":["Vendor","Name"],"name":["Company","Company Name","Vendor","Name"],"vendorEmail":["Main Email","Email"],"taxIdentifier":["Tax ID","Vendor Tax ID"],"primaryContactName":["Primary Contact","Contact"],"primaryContactPhone":["Main Phone","Phone"],"addressLine1":["Bill from 1","Bill From 1","Address 1"],"postalCode":["Bill from ZIP","Bill From Zip","Zip"],"paymentTermCode":["Terms"],"currencyCode":["Currency"],"is1099":["Eligible for 1099","1099"]}'::jsonb, '{}'::jsonb),
  ('QBD', 'account', 'Account Listing', '{"code":["Accnt. #","Account Number","Number"],"name":["Account","Name"],"type":["Type","Account Type"]}'::jsonb, '{}'::jsonb),
  ('QBD', 'open-ar', 'Open Invoices', '{"customerCode":["Customer","Name","Customer:Job"],"reference":["Num","No."],"invoiceDate":["Date"],"dueDate":["Due Date"],"amount":["Open Balance","Balance"]}'::jsonb, '{}'::jsonb),
  ('QBD', 'open-ap', 'Unpaid Bills Detail', '{"vendorCode":["Vendor","Name","Source Name"],"reference":["Num","Ref No.","No."],"invoiceDate":["Date"],"dueDate":["Due Date"],"amount":["Open Balance","Balance"]}'::jsonb, '{}'::jsonb),
  ('QBD', 'opening-tb', 'Trial Balance', '{"accountCode":["Accnt. #","Account Number","Account"],"debit":["Debit"],"credit":["Credit"]}'::jsonb, '{}'::jsonb),
  -- NetSuite (saved-search CSV exports)
  ('NETSUITE', 'customer', 'Customers saved search', '{"code":["ID","Customer ID","Entity ID"],"name":["Company Name","Name"],"legalName":["Legal Name"],"billingEmail":["Email"],"taxIdentifier":["Tax Reg. Number","Tax Number"],"primaryContactName":["Primary Contact"],"primaryContactPhone":["Phone"],"addressLine1":["Billing Address 1","Address 1"],"postalCode":["Billing Zip","Zip"],"paymentTermCode":["Terms"],"currencyCode":["Currency"],"legalEntityCode":["Subsidiary"]}'::jsonb, '{}'::jsonb),
  ('NETSUITE', 'vendor', 'Vendors saved search', '{"code":["ID","Vendor ID","Entity ID"],"name":["Company Name","Name"],"legalName":["Legal Name"],"vendorEmail":["Email"],"taxIdentifier":["Tax ID","Tax Reg. Number"],"primaryContactName":["Primary Contact"],"primaryContactPhone":["Phone"],"addressLine1":["Billing Address 1","Address 1"],"postalCode":["Billing Zip","Zip"],"paymentTermCode":["Terms"],"currencyCode":["Currency"],"legalEntityCode":["Subsidiary"],"is1099":["1099 Eligible"]}'::jsonb, '{}'::jsonb),
  ('NETSUITE', 'account', 'Chart of Accounts', '{"code":["Number","Account Number"],"name":["Name","Account Name"],"type":["Account Type","Type"],"parentCode":["Subaccount of","Parent"]}'::jsonb, '{}'::jsonb),
  ('NETSUITE', 'open-ar', 'Open invoices saved search', '{"customerCode":["Customer","Name","Customer ID"],"reference":["Document Number","Invoice #","Number"],"invoiceDate":["Date","Transaction Date"],"dueDate":["Due Date"],"amount":["Amount Remaining","Amount Due","Open Balance"],"currencyCode":["Currency"],"legalEntityCode":["Subsidiary"]}'::jsonb, '{}'::jsonb),
  ('NETSUITE', 'open-ap', 'Open bills saved search', '{"vendorCode":["Vendor","Name","Vendor ID"],"reference":["Reference No.","Document Number","Number"],"invoiceDate":["Date","Transaction Date"],"dueDate":["Due Date"],"amount":["Amount Remaining","Amount Due","Open Balance"],"currencyCode":["Currency"],"legalEntityCode":["Subsidiary"]}'::jsonb, '{}'::jsonb),
  ('NETSUITE', 'opening-tb', 'Trial Balance', '{"accountCode":["Number","Account Number","Account"],"debit":["Debit","Total Debit"],"credit":["Credit","Total Credit"]}'::jsonb, '{}'::jsonb),
  -- Xero (Contacts export; Chart of Accounts export; Aged Receivables / Payables detail; Trial Balance)
  ('XERO', 'customer', 'Contacts (customers)', '{"code":["AccountNumber","Account Number","*ContactName","ContactName"],"name":["*ContactName","ContactName","Contact Name"],"billingEmail":["EmailAddress","Email Address"],"taxIdentifier":["TaxNumber","Tax Number"],"primaryContactName":["FirstName","First Name"],"primaryContactPhone":["PhoneNumber","Phone Number"],"addressLine1":["POAddressLine1","SAAddressLine1"],"postalCode":["POPostalCode","SAPostalCode"],"currencyCode":["DefaultCurrency","Currency"]}'::jsonb, '{}'::jsonb),
  ('XERO', 'vendor', 'Contacts (suppliers)', '{"code":["AccountNumber","Account Number","*ContactName","ContactName"],"name":["*ContactName","ContactName","Contact Name"],"vendorEmail":["EmailAddress","Email Address"],"taxIdentifier":["TaxNumber","Tax Number"],"primaryContactName":["FirstName","First Name"],"primaryContactPhone":["PhoneNumber","Phone Number"],"addressLine1":["POAddressLine1","SAAddressLine1"],"postalCode":["POPostalCode","SAPostalCode"],"currencyCode":["DefaultCurrency","Currency"]}'::jsonb, '{}'::jsonb),
  ('XERO', 'account', 'Chart of Accounts', '{"code":["*Code","Code"],"name":["*Name","Name"],"type":["*Type","Type"]}'::jsonb, '{}'::jsonb),
  ('XERO', 'open-ar', 'Aged Receivables Detail', '{"customerCode":["Contact","ContactName","Contact Name"],"reference":["Invoice Number","InvoiceNumber","Reference"],"invoiceDate":["Invoice Date","InvoiceDate","Date"],"dueDate":["Due Date","DueDate"],"amount":["Due","Amount Due","AmountDue","Total"],"currencyCode":["Currency"]}'::jsonb, '{}'::jsonb),
  ('XERO', 'open-ap', 'Aged Payables Detail', '{"vendorCode":["Contact","ContactName","Contact Name"],"reference":["Invoice Number","InvoiceNumber","Reference"],"invoiceDate":["Invoice Date","InvoiceDate","Date"],"dueDate":["Due Date","DueDate"],"amount":["Due","Amount Due","AmountDue","Total"],"currencyCode":["Currency"]}'::jsonb, '{}'::jsonb),
  ('XERO', 'opening-tb', 'Trial Balance', '{"accountCode":["Account Code","Code","Account"],"debit":["Debit","YTD Debit"],"credit":["Credit","YTD Credit"]}'::jsonb, '{}'::jsonb),
  -- Bill.com (customer / vendor lists; invoices and bills exports)
  ('BILLCOM', 'customer', 'Customers', '{"code":["Account Number","Customer Account Number","Customer Name","Name"],"name":["Customer Name","Name","Company Name"],"billingEmail":["Email","Customer Email"],"primaryContactName":["Contact First Name","Contact Name"],"primaryContactPhone":["Phone"],"addressLine1":["Address 1","Address1","Billing Address 1"],"postalCode":["Zip","Postal Code"],"paymentTermCode":["Terms"]}'::jsonb, '{}'::jsonb),
  ('BILLCOM', 'vendor', 'Vendors', '{"code":["Account Number","Vendor Account Number","Vendor Name","Name"],"name":["Vendor Name","Name","Company Name"],"vendorEmail":["Email","Vendor Email"],"taxIdentifier":["Tax ID","Tax Id"],"primaryContactName":["Contact First Name","Contact Name"],"primaryContactPhone":["Phone"],"addressLine1":["Address 1","Address1"],"postalCode":["Zip","Postal Code"],"paymentTermCode":["Terms"],"is1099":["Track 1099","1099 Eligible"]}'::jsonb, '{}'::jsonb),
  ('BILLCOM', 'open-ar', 'Invoices (unpaid)', '{"customerCode":["Customer","Customer Name"],"reference":["Invoice #","Invoice Number"],"invoiceDate":["Invoice Date","Date"],"dueDate":["Due Date"],"amount":["Amount Due","Balance Due","Open Balance"]}'::jsonb, '{}'::jsonb),
  ('BILLCOM', 'open-ap', 'Bills (unpaid)', '{"vendorCode":["Vendor","Vendor Name"],"reference":["Invoice #","Bill #","Invoice Number"],"invoiceDate":["Invoice Date","Bill Date","Date"],"dueDate":["Due Date"],"amount":["Amount Due","Balance Due","Open Balance"]}'::jsonb, '{}'::jsonb))
insert into mfin.import_preset (preset_code, source_system, import_type, name, description, confidence, mapping, transforms)
select p.src || '_' || upper(replace(p.typ, '-', '_')), p.src, p.typ,
       f.label || ' — ' || p.report,
       'Community preset for a ' || f.label || ' "' || p.report || '" export (CSV or Excel). Not yet checked against a real file: check the column match before importing.',
       'COMMUNITY', p.mapping,
       f.t || p.extra || case when p.typ = 'account' and a.m is not null then jsonb_build_object('valueMaps', jsonb_build_object('type', a.m)) else '{}'::jsonb end
from p join fmt f on f.src = p.src left join acct_types a on a.src = p.src;

do $$
declare v_n int;
begin
  select count(*) into v_n from mfin.import_preset where source_system <> 'GENERIC_CSV';
  if v_n <> 34 then raise exception 'C14b-1s: expected 34 source presets, found %.', v_n; end if;
  if exists (select 1 from mfin.import_preset where source_system <> 'GENERIC_CSV' and (confidence <> 'COMMUNITY' or status <> 'ACTIVE' or file_formats <> array['CSV', 'XLSX'])) then
    raise exception 'C14b-1s: a source preset is not ACTIVE / COMMUNITY / CSV+XLSX.';
  end if;
  if exists (select 1 from mfin.import_preset where source_system <> 'GENERIC_CSV' and coalesce(cardinality(mfin.fn_mfin_import_mapping_problems(import_type, mapping, transforms)), 0) > 0) then
    raise exception 'C14b-1s: a preset fails the mapping shape check.';
  end if;
  if (select count(distinct source_system) from mfin.import_preset where source_system <> 'GENERIC_CSV') <> 6 then raise exception 'C14b-1s: expected six source systems.'; end if;
  raise notice 'C14b-1s applied: 34 COMMUNITY presets (Tally, QuickBooks Online, QuickBooks Desktop, NetSuite, Xero: six types each; Bill.com: four).';
end $$;

notify pgrst, 'reload schema';

commit;
