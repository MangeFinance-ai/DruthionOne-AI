-- STUB ONLY — never apply to a real project; it is not a migration. Loaded right after 00_stub_platform.sql, and only
-- on the Gate 1 scratch databases (run_all.sh: ${DB}_g1, ${DB}_g1ro). 00_stub_platform.sql is left untouched.
-- The toy mfin.vendor has only (id, organization_id, vendor_name). 90_ats_vendor_list reads vendor_code, and its
-- VERIFY/test must prove that nothing else leaves the table, so the toy gets the live columns that matter:
-- vendor_code and status (live: NOT NULL), plus two sensitive stand-ins (tax_identifier, bank_account_number).
alter table mfin.vendor
  add column if not exists vendor_code text not null default ('V-' || substr(gen_random_uuid()::text, 1, 8)),
  add column if not exists status text not null default 'ACTIVE',
  add column if not exists tax_identifier text,
  add column if not exists bank_account_number text;
