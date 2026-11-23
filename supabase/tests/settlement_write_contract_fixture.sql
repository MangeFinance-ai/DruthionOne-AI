-- Fixture for 20260916100000_mfin_settlement_write_contract.sql (Stage 2C.1).
--
-- ============================================================================
-- ⚠️ THE SETTLEMENT COLUMN SHAPE HERE IS THE LIVE ONE, NOT A PLACEHOLDER.
-- ============================================================================
-- Stage 2A's fixture said outright that its non-key settlement columns were
-- placeholders, and that was honest for a suite that never asserted on an
-- amount. The live `30_settlement_contract_bundle.sql` result has since been
-- supplied, so this fixture builds what the database actually has:
--
--   receipt_number / payment_number          citext        <- case-insensitive
--   transaction_currency_code                char(3)       <- NOT text
--   functional_currency_code                 char(3)
--   exchange_rate                            numeric(19,9) default 1
--   transaction_amount / functional_amount   numeric(19,4) default 0
--   allocated_txn_amount / _func_amount      numeric(19,4) default 0
--   posted_journal_entry_id                  uuid          <- NOT bigint
--   reference_number                         text, optional
--   created_at / updated_at                  default now()
--
-- ⚠️ THREE OF THOSE ARE LOAD-BEARING AND EASY TO GET WRONG:
--
--   1. `citext` receipt numbers mean `receipt_entity_number_uq` is a
--      CASE-INSENSITIVE unique index. A fixture using `text` would report that
--      index green while production rejected a number this one accepted.
--   2. `char(3)` currency on settlement versus `text` currency on the invoice
--      makes the allocation's currency-equality check a CROSS-TYPE comparison.
--      Declaring both as `text` here would never exercise it.
--   3. `posted_journal_entry_id uuid` on settlement versus `bigint` on the
--      invoice. The RPCs write NULL, so the type only shows up if something
--      later tries to copy the invoice's.
--
-- ⚠️ NO `accounting_book_id` ON receipt/payment. Its absence is the live state
--    and the gap Stage 2C.1 closes; adding it here would make PART 2a of the
--    migration a silent no-op and the schema test vacuous.
--
-- ⚠️ NO allocation rows, and no settlement rows of any kind. The migration's
--    preflight 1d refuses to run against a non-empty settlement table, and that
--    refusal is itself tested by the verify harness.
--
-- ⚠️ Every privilege function is a VERBATIM copy from its applied migration.
--    Re-implementing them "equivalently" would test a different authorization
--    system than production runs.
--
-- ⚠️ Dropped and rebuilt on every run. The harness applies, rolls back and
--    re-applies repeatedly, and several counterfactuals deliberately leave the
--    database in a state no real one is in. A topped-up schema would measure
--    each run against the wreckage of the previous one.
--
-- The MIGRATIONS supply everything else: Stage 2A supplies the 24 policies,
-- Stage 2B supplies fn_mfin_assert_tenant_fk / fn_mfin_assert_payload_keys /
-- fn_mfin_issue_document_number, the lockdown supplies the revoke, and Stage
-- 2C.0 supplies the corrected AR interface mapping. This file supplies TABLES,
-- MASTER DATA and IDENTITIES only.

drop schema if exists druthion_test cascade;
drop schema if exists auth cascade;

create extension if not exists citext;

do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated; end if;
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon; end if;
  -- ⚠️ BYPASSRLS, as Supabase grants it, so a service_role check proves the real
  --    thing rather than that an ACL row survived.
  if not exists (select 1 from pg_roles where rolname = 'service_role') then create role service_role bypassrls; end if;
end $$;

create schema druthion_test;
create schema auth;
create or replace function auth.uid() returns uuid language sql stable as $$
  select nullif(current_setting('test.auth_uid', true), '')::uuid;
$$;
grant usage on schema druthion_test to anon, authenticated, service_role;
-- ⚠️ Supabase grants this; without it a signed-in probe cannot call auth.uid()
--    directly and the harness's own sign-in check fails for the wrong reason.
--    (The RPCs are unaffected either way -- SECURITY DEFINER calls it as owner.)
grant usage on schema auth to anon, authenticated, service_role;

-- ── Platform / access-control tables ────────────────────────────────────────
create table druthion_test.organization (
  organization_id bigserial primary key, organization_name text, status boolean default true);
create table druthion_test.app_user (
  user_id bigserial primary key, auth_user_id uuid, organization_id bigint,
  display_name text, email text, status boolean default true);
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
  legal_entity_id uuid references druthion_test.legal_entity(id),
  calendar_code text, status text default 'ACTIVE');
create table druthion_test.fiscal_year (
  id uuid primary key default gen_random_uuid(),
  fiscal_calendar_id uuid not null references druthion_test.fiscal_calendar(id),
  fiscal_year_name text, start_date date, end_date date,
  status_code text, opened_at timestamptz, closed_at timestamptz, status text default 'ACTIVE');
create table druthion_test.accounting_period (
  id uuid primary key default gen_random_uuid(),
  fiscal_year_id uuid not null references druthion_test.fiscal_year(id),
  period_number int, period_name text, start_date date, end_date date,
  status_code text, opened_at timestamptz, closed_at timestamptz, status text default 'ACTIVE');
create table druthion_test.accounting_book (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  legal_entity_id uuid references druthion_test.legal_entity(id),
  book_code text, book_name text, book_type text,
  functional_currency_code text, fiscal_calendar_id uuid, status text default 'ACTIVE');
create table druthion_test.payment_term (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  term_code text, term_name text, status text default 'ACTIVE');
create table druthion_test.project (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  project_code text, project_name text, status text default 'ACTIVE');
create table druthion_test.chart_of_accounts (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  legal_entity_id uuid references druthion_test.legal_entity(id),
  coa_code text, coa_name text, status text default 'ACTIVE');
create table druthion_test.account (
  id uuid primary key default gen_random_uuid(),
  chart_of_accounts_id uuid not null references druthion_test.chart_of_accounts(id),
  parent_account_id uuid, account_code text, account_name text,
  account_type_code text, normal_balance_code text, allow_posting boolean default true,
  status text default 'ACTIVE');

-- ⚠️ `legal_entity_id` IS PRESENT ON BOTH PARTIES AND IS NULLABLE.
--    `src/features/mfin/services/mfin-party.gateway.ts` selects it from the live
--    database and maps it `?? null`, so it exists and real rows may leave it
--    empty. fn_mfin_assert_entity_alignment treats NULL as unverifiable rather
--    than as a mismatch, and the suite tests BOTH halves of that.
create table druthion_test.customer (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  legal_entity_id uuid references druthion_test.legal_entity(id),
  customer_code text, customer_name text, status text default 'ACTIVE');
create table druthion_test.vendor (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  legal_entity_id uuid references druthion_test.legal_entity(id),
  vendor_code text, vendor_name text, status text default 'ACTIVE');

-- ⚠️ Stage 1's EIGHT party policies, reproduced. Stage 2A's closing assertion
--    counts them: it refuses to commit if the Stage 1 layer it is building on
--    is not intact. Without these the whole chain stops at Stage 2A.
alter table druthion_test.customer enable row level security;
alter table druthion_test.vendor   enable row level security;
do $$ declare a text; t text; begin
  foreach t in array array['customer','vendor'] loop
    foreach a in array array['select','update','delete'] loop
      execute format('create policy %I on druthion_test.%I for %s to authenticated using (true)',
        'mfin_'||t||'_'||a, t, a);
    end loop;
    execute format('create policy %I on druthion_test.%I for insert to authenticated with check (true)',
      'mfin_'||t||'_insert', t);
  end loop;
end $$;

create table druthion_test.document_sequence (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  legal_entity_id uuid, document_type_code text, fiscal_year_id uuid,
  prefix text, suffix text, next_number int, padding_length int,
  reset_frequency text, status text default 'ACTIVE');

-- ── The four invoice tables, as Stage 2B declares them ──────────────────────
create table druthion_test.ar_invoice (
  id uuid primary key default gen_random_uuid(),
  organization_id       bigint        not null,
  legal_entity_id       uuid          not null,
  customer_id           uuid          not null,
  accounting_book_id    uuid          not null,
  accounting_period_id  uuid          not null,
  payment_term_id       uuid          not null,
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

create table druthion_test.ar_invoice_line (
  id uuid primary key default gen_random_uuid(),
  ar_invoice_id         uuid          not null references druthion_test.ar_invoice(id) on delete cascade,
  line_number           int           not null,
  description           text          not null,
  quantity              numeric(19,6) not null,
  unit_price            numeric(19,4) not null,
  line_amount           numeric(19,4) not null,
  tax_amount            numeric(19,4) not null default 0,
  project_id            uuid          not null,
  revenue_account_id    uuid          not null,
  tax_category_id       uuid,
  tax_rate_id           uuid,
  status                text          default 'ACTIVE');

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

create table druthion_test.ap_invoice_line (
  id uuid primary key default gen_random_uuid(),
  ap_invoice_id         uuid          not null references druthion_test.ap_invoice(id) on delete cascade,
  line_number           int           not null,
  description           text          not null,
  quantity              numeric(19,6) not null,
  unit_price            numeric(19,4) not null,
  line_amount           numeric(19,4) not null,
  tax_amount            numeric(19,4) not null default 0,
  project_id            uuid          not null,
  expense_or_asset_account_id uuid    not null,
  tax_category_id       uuid,
  tax_rate_id           uuid,
  line_purpose          text          not null,
  status                text          default 'ACTIVE');

-- ── The four settlement tables, in their LIVE shape ─────────────────────────
--
-- ⚠️ `bank_or_cash_account_id` CARRIES A REAL FOREIGN KEY TO `account`. The
--    migration's preflight 1e reads that constraint to confirm the table it
--    validates against is the table the column actually references. Declaring
--    the column without the FK would make the preflight take its "no
--    single-column FK" branch and the assumption would go unchecked.
create table druthion_test.receipt (
  id uuid primary key default gen_random_uuid(),
  organization_id           bigint        not null,
  legal_entity_id           uuid          not null references druthion_test.legal_entity(id),
  customer_id               uuid          not null references druthion_test.customer(id),
  receipt_number            citext        not null,
  receipt_date              date          not null,
  accounting_period_id      uuid          not null references druthion_test.accounting_period(id),
  reference_number          text,
  transaction_currency_code char(3)       not null,
  functional_currency_code  char(3)       not null,
  exchange_rate             numeric(19,9) not null default 1,
  exchange_rate_date        date          not null,
  exchange_rate_source      text          not null,
  transaction_amount        numeric(19,4) not null default 0,
  functional_amount         numeric(19,4) not null default 0,
  payment_method_code       text          not null,
  bank_or_cash_account_id   uuid          not null references druthion_test.account(id),
  status_code               text          not null,
  status                    text          not null default 'ACTIVE',
  posted_journal_entry_id   uuid,
  created_at timestamptz not null default now(), created_by uuid not null,
  updated_at timestamptz not null default now(), updated_by uuid not null);

create table druthion_test.receipt_allocation (
  id uuid primary key default gen_random_uuid(),
  -- ⚠️ TWO parents, no organization_id and no legal_entity_id. The allocation
  --    does not HAVE a tenant or an entity; it asserts that its two parents
  --    share them. That is an invariant the RPC enforces, never a value derived.
  receipt_id            uuid          not null references druthion_test.receipt(id),
  ar_invoice_id         uuid          not null references druthion_test.ar_invoice(id),
  allocated_txn_amount  numeric(19,4) not null default 0,
  allocated_func_amount numeric(19,4) not null default 0,
  allocation_date       date          not null,
  status                text          not null default 'ACTIVE',
  created_at timestamptz not null default now(), created_by uuid not null,
  updated_at timestamptz not null default now(), updated_by uuid not null);

create table druthion_test.payment (
  id uuid primary key default gen_random_uuid(),
  organization_id           bigint        not null,
  legal_entity_id           uuid          not null references druthion_test.legal_entity(id),
  vendor_id                 uuid          not null references druthion_test.vendor(id),
  payment_number            citext        not null,
  payment_date              date          not null,
  accounting_period_id      uuid          not null references druthion_test.accounting_period(id),
  reference_number          text,
  transaction_currency_code char(3)       not null,
  functional_currency_code  char(3)       not null,
  exchange_rate             numeric(19,9) not null default 1,
  exchange_rate_date        date          not null,
  exchange_rate_source      text          not null,
  transaction_amount        numeric(19,4) not null default 0,
  functional_amount         numeric(19,4) not null default 0,
  payment_method_code       text          not null,
  bank_or_cash_account_id   uuid          not null references druthion_test.account(id),
  status_code               text          not null,
  status                    text          not null default 'ACTIVE',
  posted_journal_entry_id   uuid,
  created_at timestamptz not null default now(), created_by uuid not null,
  updated_at timestamptz not null default now(), updated_by uuid not null);

create table druthion_test.payment_allocation (
  id uuid primary key default gen_random_uuid(),
  payment_id            uuid          not null references druthion_test.payment(id),
  ap_invoice_id         uuid          not null references druthion_test.ap_invoice(id),
  allocated_txn_amount  numeric(19,4) not null default 0,
  allocated_func_amount numeric(19,4) not null default 0,
  allocation_date       date          not null,
  status                text          not null default 'ACTIVE',
  created_at timestamptz not null default now(), created_by uuid not null,
  updated_at timestamptz not null default now(), updated_by uuid not null);

-- ── The ledger: present, and it must STAY policy-free ───────────────────────
create table druthion_test.journal_entry (id uuid primary key default gen_random_uuid(), organization_id bigint);
create table druthion_test.journal_entry_line (id uuid primary key default gen_random_uuid(), journal_entry_id uuid);
create table druthion_test.posting_batch (id uuid primary key default gen_random_uuid(), organization_id bigint);
alter table druthion_test.journal_entry      enable row level security;
alter table druthion_test.journal_entry_line enable row level security;
alter table druthion_test.posting_batch      enable row level security;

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

-- ============================================================================
-- THE IDENTITIES
--
--   org 1 "Alpha"
--     alice      FULL_ACCESS on all four MFIN transaction interfaces
--     mipay      FULL_ACCESS on MFIN_MI_PAYMENT ONLY   <- can record customer money
--     mopay      FULL_ACCESS on MFIN_MO_PAYMENT ONLY   <- can record vendor money
--     mirecpt    FULL_ACCESS on MFIN_MI_RECEIPT ONLY   <- ⚠️ MUST NOT be able to
--                                                         record customer money.
--                                                         This identity IS the
--                                                         Stage 2C.0 regression.
--     reader     READ only on all four
--   org 2 "Beta"
--     bob        FULL_ACCESS on all four
--
-- ⚠️ `mirecpt` exists for one reason: to prove that the interface whose NAME
--    matches the table cannot write it. If that user could create a receipt,
--    Stage 2C.0 would have been undone and nothing else in this suite would
--    notice.
-- ============================================================================
insert into druthion_test.organization (organization_id, organization_name) values (1,'Alpha'),(2,'Beta');
insert into druthion_test.application (application_id, application_code) values (1,'MFIN');
insert into druthion_test.application_module (module_id, application_id) values (1,1);
insert into druthion_test.privilege (privilege_id, privilege_code) values
  (1,'READ'),(2,'CREATE'),(3,'UPDATE'),(4,'DELETE'),(5,'FULL_ACCESS');
insert into druthion_test.application_interface (interface_id, application_id, module_id, interface_code) values
  (10,1,1,'MFIN_MI_INVOICE'), (11,1,1,'MFIN_MO_INVOICE'),
  (12,1,1,'MFIN_MI_PAYMENT'), (13,1,1,'MFIN_MO_PAYMENT'),
  (14,1,1,'MFIN_MI_RECEIPT');

insert into druthion_test.role (role_id, role_code) values
  (1,'MFIN_FULL'), (2,'MFIN_READER'),
  (3,'MFIN_MI_PAYMENT_ONLY'), (4,'MFIN_MO_PAYMENT_ONLY'), (5,'MFIN_MI_RECEIPT_ONLY');
insert into druthion_test.role_interface_privilege (role_id, interface_id, privilege_id) values
  (1,10,5),(1,11,5),(1,12,5),(1,13,5),(1,14,5),        -- MFIN_FULL: everything
  (2,10,1),(2,11,1),(2,12,1),(2,13,1),(2,14,1),        -- MFIN_READER: READ only
  (3,12,5),                                            -- MI payment only
  (4,13,5),                                            -- MO payment only
  (5,14,5);                                            -- MI receipt only

insert into druthion_test.app_user (user_id, auth_user_id, organization_id, display_name, email) values
  (100,'aaaaaaaa-0000-4000-8000-00000000000a',1,'Alice','alice@example.test'),
  (200,'bbbbbbbb-0000-4000-8000-00000000000b',2,'Bob','bob@example.test'),
  (300,'cccccccc-0000-4000-8000-00000000000c',1,'Reader','reader@example.test'),
  (400,'dddddddd-0000-4000-8000-00000000000d',1,'MI Payment','mipay@example.test'),
  (500,'eeeeeeee-0000-4000-8000-00000000000e',1,'MO Payment','mopay@example.test'),
  (600,'ffffffff-0000-4000-8000-00000000000f',1,'MI Receipt','mirecpt@example.test');

insert into druthion_test.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id) values
  (100,1,1,1,1,10),(100,1,1,1,1,11),(100,1,1,1,1,12),(100,1,1,1,1,13),(100,1,1,1,1,14),
  (200,1,2,1,1,10),(200,1,2,1,1,11),(200,1,2,1,1,12),(200,1,2,1,1,13),(200,1,2,1,1,14),
  (300,2,1,1,1,10),(300,2,1,1,1,11),(300,2,1,1,1,12),(300,2,1,1,1,13),(300,2,1,1,1,14),
  (400,3,1,1,1,12),
  (500,4,1,1,1,13),
  (600,5,1,1,1,14);

insert into druthion_test.currency (currency_code, currency_name) values ('USD','US Dollar'),('EUR','Euro');

-- ============================================================================
-- MASTER DATA
--
-- ⚠️ ORG 1 HAS TWO LEGAL ENTITIES. That is what makes "same organization, wrong
--    legal entity" constructible at all -- with one entity per tenant, the
--    entity check and the tenant check are indistinguishable and the suite would
--    report the entity rule green without ever exercising it.
--
-- ⚠️ ENTITY 1A HAS TWO USD BOOKS. Same reasoning one level down: the accounting
--    book equality check needs two books that agree on organization, legal
--    entity AND currency, or a failure could be attributed to any of the three.
--
-- ⚠️ ENTITY 1A ALSO HAS A EUR BOOK, which is how "foreign-currency settlement is
--    refused" is reached: currency is derived from the book, never supplied.
--
-- Fixed uuids throughout so a failure message names something legible.
-- ============================================================================
do $$
declare
  le1a uuid := '00000000-0000-4000-8000-0000000001a1';
  le1b uuid := '00000000-0000-4000-8000-0000000001b1';
  le2  uuid := '00000000-0000-4000-8000-000000000201';
begin
  -- ── Legal entities ───────────────────────────────────────────────────────
  insert into druthion_test.legal_entity (id, organization_id, entity_code, entity_name) values
    (le1a, 1, 'LE1A', 'Alpha Entity A'),
    (le1b, 1, 'LE1B', 'Alpha Entity B'),
    (le2,  2, 'LE2',  'Beta Entity');

  -- ── Calendars, years, periods ────────────────────────────────────────────
  insert into druthion_test.fiscal_calendar (id, organization_id, legal_entity_id, calendar_code) values
    ('00000000-0000-4000-8000-0000000002a1', 1, le1a, 'CAL1A'),
    ('00000000-0000-4000-8000-0000000002b1', 1, le1b, 'CAL1B'),
    ('00000000-0000-4000-8000-000000000202', 2, le2,  'CAL2');
  insert into druthion_test.fiscal_year (id, fiscal_calendar_id, fiscal_year_name, start_date, end_date, status_code) values
    ('00000000-0000-4000-8000-0000000003a1','00000000-0000-4000-8000-0000000002a1','FY2026', date '2026-01-01', date '2026-12-31','OPEN'),
    ('00000000-0000-4000-8000-0000000003b1','00000000-0000-4000-8000-0000000002b1','FY2026', date '2026-01-01', date '2026-12-31','OPEN'),
    ('00000000-0000-4000-8000-000000000302','00000000-0000-4000-8000-000000000202','FY2026', date '2026-01-01', date '2026-12-31','OPEN');
  insert into druthion_test.accounting_period (id, fiscal_year_id, period_number, period_name, start_date, end_date, status_code) values
    ('00000000-0000-4000-8000-0000000004a1','00000000-0000-4000-8000-0000000003a1',1,'Jan 2026', date '2026-01-01', date '2026-01-31','OPEN'),
    -- ⚠️ A SECOND period on the SAME entity and year. §PART 4 of the brief asks
    --    whether allocation must be period-aligned; the contract says no, and a
    --    February period is what lets the suite prove a February receipt can
    --    settle a January invoice rather than merely assert that it should.
    ('00000000-0000-4000-8000-0000000004a2','00000000-0000-4000-8000-0000000003a1',2,'Feb 2026', date '2026-02-01', date '2026-02-28','OPEN'),
    ('00000000-0000-4000-8000-0000000004b1','00000000-0000-4000-8000-0000000003b1',1,'Jan 2026', date '2026-01-01', date '2026-01-31','OPEN'),
    ('00000000-0000-4000-8000-000000000402','00000000-0000-4000-8000-000000000302',1,'Jan 2026', date '2026-01-01', date '2026-01-31','OPEN');

  -- ── Books ────────────────────────────────────────────────────────────────
  insert into druthion_test.accounting_book
    (id, organization_id, legal_entity_id, book_code, book_name, functional_currency_code, fiscal_calendar_id) values
    ('00000000-0000-4000-8000-0000000005a1', 1, le1a, 'BK1A',  'Alpha A primary',   'USD', '00000000-0000-4000-8000-0000000002a1'),
    ('00000000-0000-4000-8000-0000000005a2', 1, le1a, 'BK1A2', 'Alpha A secondary', 'USD', '00000000-0000-4000-8000-0000000002a1'),
    ('00000000-0000-4000-8000-0000000005a3', 1, le1a, 'BK1AE', 'Alpha A euro',      'EUR', '00000000-0000-4000-8000-0000000002a1'),
    ('00000000-0000-4000-8000-0000000005b1', 1, le1b, 'BK1B',  'Alpha B primary',   'USD', '00000000-0000-4000-8000-0000000002b1'),
    ('00000000-0000-4000-8000-000000000502', 2, le2,  'BK2',   'Beta primary',      'USD', '00000000-0000-4000-8000-000000000202');

  -- ── Charts and accounts ──────────────────────────────────────────────────
  insert into druthion_test.chart_of_accounts (id, organization_id, legal_entity_id, coa_code) values
    ('00000000-0000-4000-8000-0000000006a1', 1, le1a, 'COA1A'),
    ('00000000-0000-4000-8000-0000000006b1', 1, le1b, 'COA1B'),
    ('00000000-0000-4000-8000-000000000602', 2, le2,  'COA2');
  insert into druthion_test.account (id, chart_of_accounts_id, account_code, account_name) values
    ('00000000-0000-4000-8000-0000000007a1','00000000-0000-4000-8000-0000000006a1','1010','Bank 1A'),
    ('00000000-0000-4000-8000-0000000007a9','00000000-0000-4000-8000-0000000006a1','4000','Revenue 1A'),
    ('00000000-0000-4000-8000-0000000007b1','00000000-0000-4000-8000-0000000006b1','1010','Bank 1B'),
    ('00000000-0000-4000-8000-0000000007b9','00000000-0000-4000-8000-0000000006b1','4000','Revenue 1B'),
    ('00000000-0000-4000-8000-000000000702','00000000-0000-4000-8000-000000000602','1010','Bank 2'),
    ('00000000-0000-4000-8000-000000000709','00000000-0000-4000-8000-000000000602','4000','Revenue 2');

  -- ── Parties ──────────────────────────────────────────────────────────────
  -- ⚠️ CUST1A2 IS A SECOND CUSTOMER OF THE SAME ENTITY. Without it, "one
  --    customer's money cannot settle another customer's invoice" cannot be
  --    tested without also changing the entity or the tenant, and a green result
  --    would not say which rule produced it.
  -- ⚠️ CUST1AN has legal_entity_id NULL on purpose: the alignment helper treats
  --    NULL as unverifiable rather than as a mismatch, and that concession is
  --    tested explicitly rather than left implicit.
  insert into druthion_test.customer (id, organization_id, legal_entity_id, customer_code, customer_name) values
    ('00000000-0000-4000-8000-0000000008a1', 1, le1a, 'CUST1A',  'Customer 1A'),
    ('00000000-0000-4000-8000-0000000008a2', 1, le1a, 'CUST1A2', 'Customer 1A second'),
    ('00000000-0000-4000-8000-0000000008a0', 1, null, 'CUST1AN', 'Customer 1A no entity'),
    ('00000000-0000-4000-8000-0000000008b1', 1, le1b, 'CUST1B',  'Customer 1B'),
    ('00000000-0000-4000-8000-000000000802', 2, le2,  'CUST2',   'Customer 2');
  insert into druthion_test.vendor (id, organization_id, legal_entity_id, vendor_code, vendor_name) values
    ('00000000-0000-4000-8000-0000000009a1', 1, le1a, 'VEND1A',  'Vendor 1A'),
    ('00000000-0000-4000-8000-0000000009a2', 1, le1a, 'VEND1A2', 'Vendor 1A second'),
    ('00000000-0000-4000-8000-0000000009b1', 1, le1b, 'VEND1B',  'Vendor 1B'),
    ('00000000-0000-4000-8000-000000000902', 2, le2,  'VEND2',   'Vendor 2');

  insert into druthion_test.payment_term (id, organization_id, term_code, term_name) values
    ('00000000-0000-4000-8000-00000000000a', 1, 'NET30', 'Net 30'),
    ('00000000-0000-4000-8000-00000000000b', 2, 'NET30', 'Net 30');
  insert into druthion_test.project (id, organization_id, project_code, project_name) values
    ('00000000-0000-4000-8000-00000000000c', 1, 'PRJ1', 'Project 1'),
    ('00000000-0000-4000-8000-00000000000d', 2, 'PRJ2', 'Project 2');
end $$;

-- ── Document numbering ──────────────────────────────────────────────────────
--
-- ⚠️ AR_RECEIPT AND AP_PAYMENT ARE ADMINISTRATOR CONFIGURATION, NOT CODE.
--    `fn_mfin_issue_document_number` matches `document_type_code` as free text
--    against this table -- there is no registry and no enum -- so the settlement
--    types need exactly these rows and no migration.
--
-- ⚠️ ENTITY 1B DELIBERATELY HAS NO AR_RECEIPT SEQUENCE. That is how "an
--    administrator has not configured numbering yet" is reached, and the RPC's
--    refusal for that case is asserted rather than assumed.
insert into druthion_test.document_sequence
  (organization_id, legal_entity_id, document_type_code, fiscal_year_id, prefix, suffix, next_number, padding_length, reset_frequency)
values
  (1,'00000000-0000-4000-8000-0000000001a1','AR_INVOICE','00000000-0000-4000-8000-0000000003a1','INV',  null, 1001, 6, 'YEARLY'),
  (1,'00000000-0000-4000-8000-0000000001a1','AP_INVOICE','00000000-0000-4000-8000-0000000003a1','BILL', null,  500, 5, 'NEVER'),
  (1,'00000000-0000-4000-8000-0000000001a1','AR_RECEIPT','00000000-0000-4000-8000-0000000003a1','RCT',  null,    1, 6, 'YEARLY'),
  (1,'00000000-0000-4000-8000-0000000001a1','AP_PAYMENT','00000000-0000-4000-8000-0000000003a1','PAY',  null,    1, 6, 'NEVER'),
  (1,'00000000-0000-4000-8000-0000000001b1','AR_INVOICE','00000000-0000-4000-8000-0000000003b1','INVB', null, 1001, 6, 'YEARLY'),
  (1,'00000000-0000-4000-8000-0000000001b1','AP_INVOICE','00000000-0000-4000-8000-0000000003b1','BILLB',null,  500, 5, 'NEVER'),
  (1,'00000000-0000-4000-8000-0000000001b1','AP_PAYMENT','00000000-0000-4000-8000-0000000003b1','PAYB', null,    1, 6, 'NEVER'),
  (2,'00000000-0000-4000-8000-000000000201','AR_INVOICE','00000000-0000-4000-8000-000000000302','INV2', null, 1001, 6, 'YEARLY'),
  (2,'00000000-0000-4000-8000-000000000201','AP_INVOICE','00000000-0000-4000-8000-000000000302','BILL2',null,  500, 5, 'NEVER'),
  (2,'00000000-0000-4000-8000-000000000201','AR_RECEIPT','00000000-0000-4000-8000-000000000302','RCT2', null,    1, 6, 'YEARLY'),
  (2,'00000000-0000-4000-8000-000000000201','AP_PAYMENT','00000000-0000-4000-8000-000000000302','PAY2', null,    1, 6, 'NEVER');

-- ── The pre-Stage-2A grant state ────────────────────────────────────────────
--
-- ⚠️ DELETE IS GRANTED ON PURPOSE. Stage 2A's job is to revoke it; starting
--    without it would make that revoke a no-op and every DELETE assertion
--    downstream would pass vacuously.
grant select, insert, update, delete on
  druthion_test.ar_invoice, druthion_test.ar_invoice_line,
  druthion_test.ap_invoice, druthion_test.ap_invoice_line,
  druthion_test.receipt,    druthion_test.receipt_allocation,
  druthion_test.payment,    druthion_test.payment_allocation
to authenticated;

-- Master data stays readable, as Stage 1 leaves it.
grant select on
  druthion_test.legal_entity, druthion_test.customer, druthion_test.vendor,
  druthion_test.accounting_book, druthion_test.accounting_period,
  druthion_test.fiscal_year, druthion_test.fiscal_calendar,
  druthion_test.chart_of_accounts, druthion_test.account,
  druthion_test.payment_term, druthion_test.project, druthion_test.currency
to authenticated;

-- service_role, as 20260908180000 grants it.
grant all on all tables in schema druthion_test to service_role;
grant all on all sequences in schema druthion_test to service_role;
grant all on all routines in schema druthion_test to service_role;
grant usage, select on all sequences in schema druthion_test to authenticated;
