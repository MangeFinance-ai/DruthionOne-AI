-- Fixture for 20260914100000_mfin_invoice_write_contract.sql
--
-- ============================================================================
-- ⚠️ THE COLUMN SHAPE HERE IS THE CONTRACT'S DECLARED SHAPE.
-- ============================================================================
-- The live column list was supplied by the owner; this repository has never
-- seen it. So the fixture builds what the contract DECLARES, and the migration's
-- PART 1 preflight checks that declaration against whatever database it is
-- applied to. If a real column is named differently, the migration aborts naming
-- it rather than failing obscurely at first use.
--
-- ============================================================================
-- ⚠️ MONETARY SCALES ARE PRODUCTION'S, NOT A ROUND NUMBER.
-- ============================================================================
-- Confirmed by the live column audit and now declared here:
--
--   totals, tax, paid, outstanding, func     numeric(19,4)
--   exchange_rate                            numeric(19,9)
--
-- This fixture previously said numeric(18,2) / numeric(18,6), so every green
-- result it produced was measured against a shape production does not have. At
-- (18,2) a line of 3 x 100.3333 stored 301.00 and a tax of 0.0001 VANISHED --
-- measured, not hypothesised. Nothing in the migration changed to fix that: the
-- contract never rounds explicitly, it assigns unrounded values and lets the
-- column's own scale decide, which is exactly why widening the fixture changes
-- results without changing a line of the contract.
--
-- ⚠️ THE LINE-LEVEL COLUMNS ARE NOW CONFIRMED TOO (audit 20, against live):
--
--   line_amount, tax_amount, unit_price      numeric(19,4)
--   quantity                                 numeric(19,6)   <- SIX decimals
--
-- The earlier inference -- that lines must be (19,4) because a (19,4) header
-- fed by (18,2) lines could never hold a four-decimal value -- was right, and
-- is now evidence rather than argument. Nothing in the contract changed.
--
-- ⚠️ QUANTITY CARRIES SIX DECIMALS AND THAT IS NOT A TYPO.
--    `quantity * unit_price` is therefore a SIX-by-FOUR multiplication, whose
--    exact product can run to ten decimal places, assigned to a four-decimal
--    column. 3.333333 x 3.0000 = 9.999999 exactly, which becomes 10.0000 on
--    storage.
--
--    ⚠️ This is NOT a reason to add explicit rounding. The contract computes
--       from the unrounded inputs and lets assignment to the destination column
--       establish the persisted representation -- and because the header is
--       summed from the STORED lines, the header agrees with its body whatever
--       the product looked like before storage. A round(x, 4) inserted "to be
--       safe" would round twice and could disagree with the column by a unit in
--       the last place.
--
-- Nullability below mirrors the corrections received:
--   ar_invoice.legal_entity_id       NOT NULL      ap_invoice.legal_entity_id    NOT NULL
--   *_invoice.payment_term_id        NOT NULL
--   *_invoice_line.line_number       NOT NULL
--   ar_invoice_line                  HAS NO line_purpose
--   ap_invoice_line.line_purpose     NOT NULL, no DEFAULT
--   headers have NO description column
--
-- ⚠️ Every privilege function is a VERBATIM copy from its applied migration.
--    Re-implementing them "equivalently" would test a different authorization
--    system than production runs.
--
-- ⚠️ Dropped and rebuilt on every run — the harness applies and rolls back
--    repeatedly, and a topped-up schema would measure each run against a
--    baseline the previous one left behind.

drop schema if exists druthion_test cascade;
drop schema if exists auth cascade;

do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated; end if;
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon; end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then create role service_role bypassrls; end if;
end $$;

create schema druthion_test;
create schema auth;
create or replace function auth.uid() returns uuid language sql stable as $$
  select nullif(current_setting('test.auth_uid', true), '')::uuid;
$$;
grant usage on schema druthion_test to anon, authenticated, service_role;

-- ── Platform / access-control tables ────────────────────────────────────────
create table druthion_test.organization (
  organization_id bigserial primary key, organization_name text, status boolean default true);
create table druthion_test.app_user (
  user_id bigserial primary key, auth_user_id uuid, organization_id bigint, status boolean default true);
create table druthion_test.role (
  role_id bigserial primary key, role_code text, status boolean default true, organization_id bigint);
create table druthion_test.privilege (privilege_id bigserial primary key, privilege_code text);
create table druthion_test.application (application_id bigserial primary key, application_code text);
create table druthion_test.application_module (module_id bigserial primary key, application_id bigint);
create table druthion_test.application_interface (
  interface_id bigserial primary key, application_id bigint, module_id bigint,
  interface_code text, status boolean default true);
create table druthion_test.role_interface_privilege (
  role_interface_privilege_id bigserial primary key, role_id bigint, interface_id bigint,
  privilege_id bigint, effect text default 'ALLOW', status boolean default true);
create table druthion_test.user_role (
  user_role_id bigserial primary key, user_id bigint, role_id bigint, organization_id bigint,
  application_id bigint, module_id bigint, interface_id bigint, status boolean default true);

-- ── MFIN master data (Stage 1 shapes) ───────────────────────────────────────
create table druthion_test.legal_entity (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  entity_code text, entity_name text, status text default 'ACTIVE');
create table druthion_test.currency (
  currency_code text primary key, currency_name text, status boolean default true);
create table druthion_test.fiscal_calendar (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  legal_entity_id uuid, calendar_code text, status text default 'ACTIVE');
create table druthion_test.fiscal_year (
  id uuid primary key default gen_random_uuid(), fiscal_calendar_id uuid not null,
  fiscal_year_name text, start_date date, end_date date,
  status_code text, opened_at timestamptz, closed_at timestamptz, status text default 'ACTIVE');
create table druthion_test.accounting_period (
  id uuid primary key default gen_random_uuid(), fiscal_year_id uuid not null,
  period_number int, period_name text, start_date date, end_date date,
  status_code text, opened_at timestamptz, closed_at timestamptz, status text default 'ACTIVE');
create table druthion_test.accounting_book (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  legal_entity_id uuid, book_code text, book_name text, book_type text,
  functional_currency_code text, fiscal_calendar_id uuid, status text default 'ACTIVE');
create table druthion_test.payment_term (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  term_code text, term_name text, status text default 'ACTIVE');
create table druthion_test.project (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  project_code text, project_name text, status text default 'ACTIVE');
create table druthion_test.chart_of_accounts (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  legal_entity_id uuid, coa_code text, coa_name text, status text default 'ACTIVE');
create table druthion_test.account (
  id uuid primary key default gen_random_uuid(), chart_of_accounts_id uuid not null,
  parent_account_id uuid, account_code text, account_name text,
  account_type_code text, normal_balance_code text, allow_posting boolean default true,
  status text default 'ACTIVE');
create table druthion_test.customer (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  customer_code text, customer_name text, status text default 'ACTIVE');
create table druthion_test.vendor (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  vendor_code text, vendor_name text, status text default 'ACTIVE');
create table druthion_test.document_sequence (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  legal_entity_id uuid, document_type_code text, fiscal_year_id uuid,
  prefix text, suffix text, next_number int, padding_length int,
  reset_frequency text, status text default 'ACTIVE');

-- ── The four invoice tables, as the contract declares them ───────────────────
create table druthion_test.ar_invoice (
  id uuid primary key default gen_random_uuid(),
  organization_id       bigint        not null,
  legal_entity_id       uuid          not null,          -- live: NOT NULL
  customer_id           uuid          not null,          -- live: uuid, not bigint
  accounting_book_id    uuid          not null,
  accounting_period_id  uuid          not null,
  payment_term_id       uuid          not null,          -- live: NOT NULL
  invoice_number        text,
  invoice_date          date          not null,
  due_date              date          not null,
  transaction_currency_code text,
  functional_currency_code text,
  exchange_rate         numeric(19,9),
  exchange_rate_date    date,
  exchange_rate_source  text,
  subtotal_txn_amount   numeric(19,4) not null default 0,
  tax_txn_amount        numeric(19,4) not null default 0,
  total_txn_amount      numeric(19,4) not null default 0,
  total_func_amount     numeric(19,4) not null default 0,
  paid_txn_amount       numeric(19,4) not null default 0,
  outstanding_txn_amount numeric(19,4) not null default 0,
  status_code           text,
  posted_journal_entry_id bigint,
  source_document_id    uuid,
  status                text          default 'ACTIVE',
  created_at timestamptz, created_by uuid, updated_at timestamptz, updated_by uuid);

-- ⚠️ NO line_purpose column on the AR line. Confirmed live.
--
-- ═══════════════════════════════════════════════════════════════════════════
-- ⚠️ THE FOUR AUDIT COLUMNS BELOW WERE MISSING FROM THIS FIXTURE, AND THAT IS
--    WHY SIXTY-THREE BEHAVIOUR CHECKS PASSED OVER A BROKEN FUNCTION.
-- ═══════════════════════════════════════════════════════════════════════════
--
-- The live table has them. This fixture did not. An INSERT that omits a column
-- the fixture does not have is not an omission -- it is correct SQL -- so the
-- harness could not fail, and the defect surfaced only on the first real
-- submission, as:
--
--     null value in column "created_by" of relation "ar_invoice_line"
--
-- This is the Administration screens' defect one level down: a form built from
-- a subset of its table became a FIXTURE built from a subset of its table.
--
-- ⚠️ `created_by` AND `updated_by` ARE NOT NULL HERE ON PURPOSE. `created_by`
--    is NOT NULL live -- the 23502 above proves it. `updated_by` is modelled
--    the same way because a 23502 names only the FIRST offending column, so the
--    live error says nothing about the second; the strict fixture makes the
--    harness refuse a fix that stamps one and forgets the other. A fixture
--    stricter than live cannot produce a false PASS, only a false FAIL, and a
--    false FAIL is the one that gets investigated.
--    `supabase/audits/invoice_audit_matrix.sql` reads the live truth.
create table druthion_test.ar_invoice_line (
  id uuid primary key default gen_random_uuid(),
  ar_invoice_id         uuid          not null references druthion_test.ar_invoice(id) on delete cascade,
  line_number           int           not null,          -- live: NOT NULL
  description           text          not null,
  quantity              numeric(19,6) not null,   -- ⚠️ SIX decimals, live-confirmed
  unit_price            numeric(19,4) not null,
  line_amount           numeric(19,4) not null,
  tax_amount            numeric(19,4) not null default 0,
  project_id            uuid          not null,          -- live: NOT NULL
  revenue_account_id    uuid          not null,          -- live: NOT NULL
  tax_category_id       uuid,
  tax_rate_id           uuid,
  status                text          default 'ACTIVE',
  -- ⚠️ NO DEFAULTS. A default on created_by would let the harness pass while
  --    the function still omitted the column -- which is precisely the failure
  --    being fixed, reintroduced in the place it would never be looked for.
  --
  -- ⚠️ DECLARATION ORDER IS PART OF THE FIXTURE, NOT COSMETIC. A 23502 names
  --    the FIRST offending column in declaration order, and the live error
  --    named `created_by`. With the timestamps declared first this fixture
  --    reproduces a 23502 on `created_at` instead -- the same defect wearing
  --    a different name, which reads as a different bug. (Measured: it did.)
  --    Audit uuids first, so the harness reproduces the live message exactly.
  created_by uuid        not null,
  updated_by uuid        not null,
  created_at timestamptz not null,
  updated_at timestamptz not null);

create table druthion_test.ap_invoice (
  id uuid primary key default gen_random_uuid(),
  organization_id       bigint        not null,
  legal_entity_id       uuid          not null,
  vendor_id             uuid          not null,
  accounting_book_id    uuid          not null,
  accounting_period_id  uuid          not null,
  payment_term_id       uuid          not null,
  vendor_invoice_number text          not null,
  internal_document_number text,
  invoice_date          date          not null,
  due_date              date          not null,
  transaction_currency_code text,
  functional_currency_code text,
  exchange_rate         numeric(19,9),
  exchange_rate_date    date,
  exchange_rate_source  text,
  subtotal_txn_amount   numeric(19,4) not null default 0,
  tax_txn_amount        numeric(19,4) not null default 0,
  total_txn_amount      numeric(19,4) not null default 0,
  total_func_amount     numeric(19,4) not null default 0,
  paid_txn_amount       numeric(19,4) not null default 0,
  outstanding_txn_amount numeric(19,4) not null default 0,
  status_code           text,
  approval_status       text,
  match_status          text,
  posted_journal_entry_id bigint,
  source_document_id    uuid,
  status                text          default 'ACTIVE',
  created_at timestamptz, created_by uuid, updated_at timestamptz, updated_by uuid);

-- ⚠️ line_purpose IS NOT NULL AND HAS NO DEFAULT. That is the live state, and it
--    is what makes migration PART 3 mandatory: without it every AP insert fails.
create table druthion_test.ap_invoice_line (
  id uuid primary key default gen_random_uuid(),
  ap_invoice_id         uuid          not null references druthion_test.ap_invoice(id) on delete cascade,
  line_number           int           not null,
  description           text          not null,
  quantity              numeric(19,6) not null,   -- ⚠️ SIX decimals, live-confirmed
  unit_price            numeric(19,4) not null,
  line_amount           numeric(19,4) not null,
  tax_amount            numeric(19,4) not null default 0,
  project_id            uuid          not null,
  expense_or_asset_account_id uuid    not null,
  tax_category_id       uuid,
  tax_rate_id           uuid,
  line_purpose          text          not null,
  status                text          default 'ACTIVE',
  -- ⚠️ The AR twin's four, for the same reason. See the note above
  --    ar_invoice_line. The AP line insert has the identical omission.
  -- ⚠️ Same order as the AR twin, and for the same reason.
  created_by uuid        not null,
  updated_by uuid        not null,
  created_at timestamptz not null,
  updated_at timestamptz not null);

-- ── Privilege functions, verbatim ───────────────────────────────────────────
create or replace function druthion_test.fn_effective_interface_privileges(
  p_user_id bigint, p_organization_id bigint)
returns table (interface_id bigint, privilege_id bigint)
language sql stable security definer set search_path = druthion_test, pg_temp as $$
  with granted as (
    select distinct ur.interface_id, rip.privilege_id
    from druthion_test.user_role ur
    join druthion_test.role_interface_privilege rip
      on rip.role_id = ur.role_id and rip.interface_id = ur.interface_id
     and rip.status = true and rip.effect = 'ALLOW'
    where ur.user_id = p_user_id and ur.organization_id = p_organization_id and ur.status = true
  )
  select g.interface_id, g.privilege_id from granted g
  join druthion_test.privilege p on p.privilege_id = g.privilege_id
  where p.privilege_code <> 'FULL_ACCESS'
  union
  select g.interface_id, cp.privilege_id from granted g
  join druthion_test.privilege p on p.privilege_id = g.privilege_id
  join druthion_test.privilege cp on cp.privilege_code in ('CREATE','READ','UPDATE','DELETE')
  where p.privilege_code = 'FULL_ACCESS';
$$;

create or replace function druthion_test.fn_has_interface_privilege_in_org(
  p_organization_id bigint, p_interface_codes text[], p_privilege_code text default 'READ')
returns boolean language sql stable security definer set search_path = druthion_test, pg_temp as $$
  select exists (
    select 1 from druthion_test.app_user au
    join druthion_test.fn_effective_interface_privileges(au.user_id, p_organization_id) fp on true
    join druthion_test.application_interface ai on ai.interface_id = fp.interface_id
    join druthion_test.privilege pr on pr.privilege_id = fp.privilege_id
    where au.auth_user_id = auth.uid() and au.status = true
      and ai.interface_code = any(p_interface_codes)
      and pr.privilege_code = p_privilege_code);
$$;

create or replace function druthion_test.fn_caller_organization_id()
returns bigint language sql stable security definer set search_path = druthion_test, pg_temp as $$
  select organization_id from druthion_test.app_user
  where auth_user_id = auth.uid() and status = true limit 1;
$$;

create or replace function druthion_test.fn_mfin_is_active_app_user()
returns boolean language sql stable security definer set search_path = druthion_test, pg_temp as $$
  select exists (select 1 from druthion_test.app_user
                 where auth_user_id = auth.uid() and status = true);
$$;

create or replace function druthion_test.fn_mfin_org_of_chart_of_accounts(p_chart_of_accounts_id uuid)
returns bigint language sql stable security definer set search_path = druthion_test, pg_temp as $$
  select organization_id from druthion_test.chart_of_accounts where id = p_chart_of_accounts_id;
$$;

create or replace function druthion_test.fn_mfin_org_of_fiscal_year(p_fiscal_year_id uuid)
returns bigint language sql stable security definer set search_path = druthion_test, pg_temp as $$
  select fc.organization_id
  from druthion_test.fiscal_year fy
  join druthion_test.fiscal_calendar fc on fc.id = fy.fiscal_calendar_id
  where fy.id = p_fiscal_year_id;
$$;

create or replace function druthion_test.fn_mfin_org_of_ar_invoice(p_ar_invoice_id uuid)
returns bigint language sql stable security definer set search_path = druthion_test, pg_temp as $$
  select organization_id from druthion_test.ar_invoice where id = p_ar_invoice_id;
$$;

create or replace function druthion_test.fn_mfin_org_of_ap_invoice(p_ap_invoice_id uuid)
returns bigint language sql stable security definer set search_path = druthion_test, pg_temp as $$
  select organization_id from druthion_test.ap_invoice where id = p_ap_invoice_id;
$$;

-- ── Stage 2A: RLS and the twelve policies on the four tables ────────────────
-- ⚠️ Reproduced so the lockdown test is meaningful. The migration under test
--    MUST NOT touch these.
alter table druthion_test.ar_invoice        enable row level security;
alter table druthion_test.ar_invoice_line   enable row level security;
alter table druthion_test.ap_invoice        enable row level security;
alter table druthion_test.ap_invoice_line   enable row level security;

create policy mfin_ar_invoice_select on druthion_test.ar_invoice for select to authenticated
using (druthion_test.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MI_INVOICE'], 'READ'));
create policy mfin_ar_invoice_insert on druthion_test.ar_invoice for insert to authenticated
with check (druthion_test.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MI_INVOICE'], 'CREATE'));
create policy mfin_ar_invoice_update on druthion_test.ar_invoice for update to authenticated
using (druthion_test.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MI_INVOICE'], 'UPDATE'));

create policy mfin_ar_invoice_line_select on druthion_test.ar_invoice_line for select to authenticated
using (druthion_test.fn_has_interface_privilege_in_org(druthion_test.fn_mfin_org_of_ar_invoice(ar_invoice_id), array['MFIN_MI_INVOICE'], 'READ'));
create policy mfin_ar_invoice_line_insert on druthion_test.ar_invoice_line for insert to authenticated
with check (druthion_test.fn_has_interface_privilege_in_org(druthion_test.fn_mfin_org_of_ar_invoice(ar_invoice_id), array['MFIN_MI_INVOICE'], 'CREATE'));
create policy mfin_ar_invoice_line_update on druthion_test.ar_invoice_line for update to authenticated
using (druthion_test.fn_has_interface_privilege_in_org(druthion_test.fn_mfin_org_of_ar_invoice(ar_invoice_id), array['MFIN_MI_INVOICE'], 'UPDATE'));

create policy mfin_ap_invoice_select on druthion_test.ap_invoice for select to authenticated
using (druthion_test.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MO_INVOICE'], 'READ'));
create policy mfin_ap_invoice_insert on druthion_test.ap_invoice for insert to authenticated
with check (druthion_test.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MO_INVOICE'], 'CREATE'));
create policy mfin_ap_invoice_update on druthion_test.ap_invoice for update to authenticated
using (druthion_test.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MO_INVOICE'], 'UPDATE'));

create policy mfin_ap_invoice_line_select on druthion_test.ap_invoice_line for select to authenticated
using (druthion_test.fn_has_interface_privilege_in_org(druthion_test.fn_mfin_org_of_ap_invoice(ap_invoice_id), array['MFIN_MO_INVOICE'], 'READ'));
create policy mfin_ap_invoice_line_insert on druthion_test.ap_invoice_line for insert to authenticated
with check (druthion_test.fn_has_interface_privilege_in_org(druthion_test.fn_mfin_org_of_ap_invoice(ap_invoice_id), array['MFIN_MO_INVOICE'], 'CREATE'));
create policy mfin_ap_invoice_line_update on druthion_test.ap_invoice_line for update to authenticated
using (druthion_test.fn_has_interface_privilege_in_org(druthion_test.fn_mfin_org_of_ap_invoice(ap_invoice_id), array['MFIN_MO_INVOICE'], 'UPDATE'));

-- ⚠️ Stage 2A's grants, including DELETE already revoked.
grant select, insert, update on druthion_test.ar_invoice, druthion_test.ar_invoice_line,
                                druthion_test.ap_invoice, druthion_test.ap_invoice_line to authenticated;

-- ============================================================================
-- TWO TENANTS
--   org 1 "Alpha"  -- alice  (FULL_ACCESS on both invoice interfaces)
--                  -- reader (READ only)
--   org 2 "Beta"   -- bob    (FULL_ACCESS on both)
-- Every master-data row exists in BOTH organizations so a cross-tenant payload
-- is always constructible.
-- ============================================================================
insert into druthion_test.organization (organization_id, organization_name) values (1,'Alpha'),(2,'Beta');
insert into druthion_test.application (application_id, application_code) values (1,'MFIN');
insert into druthion_test.application_module (module_id, application_id) values (1,1);
insert into druthion_test.privilege (privilege_id, privilege_code) values
  (1,'READ'),(2,'CREATE'),(3,'UPDATE'),(4,'DELETE'),(5,'FULL_ACCESS');
insert into druthion_test.application_interface (interface_id, application_id, module_id, interface_code) values
  (10,1,1,'MFIN_MI_INVOICE'), (11,1,1,'MFIN_MO_INVOICE');
insert into druthion_test.role (role_id, role_code) values (1,'MFIN_FULL'),(2,'MFIN_READER');
insert into druthion_test.role_interface_privilege (role_id, interface_id, privilege_id) values
  (1,10,5), (1,11,5),      -- FULL_ACCESS on both
  (2,10,1), (2,11,1);      -- READ only

insert into druthion_test.app_user (user_id, auth_user_id, organization_id) values
  (100,'aaaaaaaa-0000-4000-8000-00000000000a',1),   -- alice, Alpha, full
  (200,'bbbbbbbb-0000-4000-8000-00000000000b',2),   -- bob,   Beta,  full
  (300,'cccccccc-0000-4000-8000-00000000000c',1);   -- reader, Alpha, read-only
insert into druthion_test.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id) values
  (100,1,1,1,1,10), (100,1,1,1,1,11),
  (200,1,2,1,1,10), (200,1,2,1,1,11),
  (300,2,1,1,1,10), (300,2,1,1,1,11);

insert into druthion_test.currency (currency_code, currency_name) values ('USD','US Dollar'),('EUR','Euro');

-- Master data, mirrored across both organizations with fixed uuids for readability.
do $$
declare o bigint; le uuid; fc uuid; fy uuid; ap_ uuid; bk uuid; pt uuid; pj uuid; coa uuid; acct uuid;
begin
  foreach o in array array[1,2] loop
    le  := ('00000000-0000-4000-8000-00000000000' || o)::uuid;
    fc  := ('00000000-0000-4000-8000-00000000001' || o)::uuid;
    fy  := ('00000000-0000-4000-8000-00000000002' || o)::uuid;
    ap_ := ('00000000-0000-4000-8000-00000000003' || o)::uuid;
    bk  := ('00000000-0000-4000-8000-00000000004' || o)::uuid;
    pt  := ('00000000-0000-4000-8000-00000000005' || o)::uuid;
    pj  := ('00000000-0000-4000-8000-00000000006' || o)::uuid;
    coa := ('00000000-0000-4000-8000-00000000007' || o)::uuid;
    acct:= ('00000000-0000-4000-8000-00000000008' || o)::uuid;

    insert into druthion_test.legal_entity (id, organization_id, entity_code, entity_name)
      values (le, o, 'LE'||o, 'Entity '||o);
    insert into druthion_test.fiscal_calendar (id, organization_id, legal_entity_id, calendar_code)
      values (fc, o, le, 'CAL'||o);
    insert into druthion_test.fiscal_year (id, fiscal_calendar_id, fiscal_year_name, start_date, end_date, status_code)
      values (fy, fc, 'FY2026', date '2026-01-01', date '2026-12-31', 'OPEN');
    insert into druthion_test.accounting_period (id, fiscal_year_id, period_number, period_name, start_date, end_date, status_code)
      values (ap_, fy, 1, 'Jan 2026', date '2026-01-01', date '2026-01-31', 'OPEN');
    insert into druthion_test.accounting_book (id, organization_id, legal_entity_id, book_code, functional_currency_code, fiscal_calendar_id)
      values (bk, o, le, 'BK'||o, 'USD', fc);
    insert into druthion_test.payment_term (id, organization_id, term_code, term_name)
      values (pt, o, 'NET30', 'Net 30');
    insert into druthion_test.project (id, organization_id, project_code, project_name)
      values (pj, o, 'PRJ'||o, 'Project '||o);
    insert into druthion_test.chart_of_accounts (id, organization_id, legal_entity_id, coa_code)
      values (coa, o, le, 'COA'||o);
    insert into druthion_test.account (id, chart_of_accounts_id, account_code, account_name)
      values (acct, coa, '4000', 'Revenue '||o);
    insert into druthion_test.customer (id, organization_id, customer_code, customer_name)
      values (('00000000-0000-4000-8000-00000000009' || o)::uuid, o, 'CUST'||o, 'Customer '||o);
    insert into druthion_test.vendor (id, organization_id, vendor_code, vendor_name)
      values (('00000000-0000-4000-8000-0000000000a' || o)::uuid, o, 'VEND'||o, 'Vendor '||o);

    -- Numbering: YEARLY for AR, NEVER for AP internal, so both branches are live.
    insert into druthion_test.document_sequence
      (organization_id, legal_entity_id, document_type_code, fiscal_year_id, prefix, suffix, next_number, padding_length, reset_frequency)
      values (o, le, 'AR_INVOICE', fy, 'INV', null, 1001, 6, 'YEARLY');
    insert into druthion_test.document_sequence
      (organization_id, legal_entity_id, document_type_code, fiscal_year_id, prefix, suffix, next_number, padding_length, reset_frequency)
      values (o, le, 'AP_INVOICE', fy, 'BILL', null, 500, 5, 'NEVER');
  end loop;
end $$;

-- service_role, as 20260908180000 grants it.
grant all on all tables in schema druthion_test to service_role;
grant all on all sequences in schema druthion_test to service_role;
grant all on all routines in schema druthion_test to service_role;
grant usage, select on all sequences in schema druthion_test to authenticated;
