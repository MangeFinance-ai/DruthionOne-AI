-- Fixture for proving 20260915090000_mfin_settlement_write_lockdown.
--
-- ⚠️ DERIVED FROM tests/mfin_transaction_rls_fixture.sql, WITH ONE CHANGE THAT
--    MATTERS: the four settlement tables now carry their REAL live columns.
--
--    The Stage 2A fixture said outright that its non-key columns were
--    placeholders, and it was right to -- Stage 2A was about who can see whose
--    rows, and it never asserted on an amount. The live audit has since
--    returned the actual shape, so this fixture uses it:
--
--      payment / receipt              legal_entity_id NOT NULL,
--                                     transaction_amount, functional_amount  numeric(19,4)
--      invoices                       total_txn_amount, paid_txn_amount,
--                                     outstanding_txn_amount  numeric(19,4)
--      exchange_rate                  numeric(19,9)
--      payment_allocation /           allocated_txn_amount, allocated_func_amount
--      receipt_allocation             numeric(19,4)
--
--    `allocated_amount` -- the fixture name this pack inherited -- DOES NOT
--    EXIST and is gone from here. A lockdown fixture that probed a column the
--    database does not have would fail for the wrong reason and prove nothing
--    about privileges.
--
-- Original header follows.
--
-- Fixture for proving 20260913200000 against a real Postgres.
--
-- ============================================================================
-- ⚠️ THE NON-KEY COLUMNS ARE PLACEHOLDERS. THE PATHS ARE NOT.
-- ============================================================================
-- Every id, every `organization_id` and every foreign key below is exactly the
-- live model the audit established:
--
--   payment.vendor_id            -> vendor            (Money Out only)
--   receipt.customer_id          -> customer          (Money In only)
--   payment_allocation.payment_id     -> payment
--   payment_allocation.ap_invoice_id  -> ap_invoice
--   receipt_allocation.receipt_id     -> receipt
--   receipt_allocation.ar_invoice_id  -> ar_invoice
--
-- Amounts, numbers and dates are placeholders and are never asserted on. The
-- tests are about WHO CAN SEE WHICH TENANT'S ROWS, and nothing else.
--
-- ⚠️ The privilege functions are VERBATIM copies from the applied migrations.
--    Re-implementing them "equivalently" would test a different privilege system
--    than the one production runs.

-- ⚠️ DROPPED AND REBUILT, not `create if not exists`. The counterfactuals at the
--    end of the verify harness deliberately leave the ACL in states no real
--    database is in ("authenticated holds none of the four"). A fixture that
--    merely topped up an existing schema would inherit that, and the next run's
--    ACL round-trip would be measured against a baseline the previous run
--    invented. Every run starts from the same ground.
drop schema if exists druthion_test cascade;
create schema druthion_test;

do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated; end if;
  -- ⚠️ BYPASSRLS, as Supabase grants it — so test 14 proves service_role can
  --    genuinely still delete, not merely that an ACL row survived.
  if not exists (select 1 from pg_roles where rolname = 'service_role') then create role service_role bypassrls; end if;
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon; end if;
end $$;

create schema if not exists auth;
create or replace function auth.uid() returns uuid language sql stable as $$
  select nullif(current_setting('test.auth_uid', true), '')::uuid;
$$;

-- ── Platform tables ─────────────────────────────────────────────────────────
create table druthion_test.application (
  application_id bigserial primary key, application_code text, application_name text, status boolean default true);
create table druthion_test.application_module (
  module_id bigserial primary key, application_id bigint, module_code text, module_name text,
  display_order int default 0, is_navigable boolean default true, status boolean default true);
create table druthion_test.application_interface (
  interface_id bigserial primary key, application_id bigint, module_id bigint,
  parent_interface_id bigint, interface_code text, interface_name text, interface_type text,
  route text, component_key text, is_navigable boolean default true, display_order int default 0,
  status boolean default true);
create table druthion_test.organization (
  organization_id bigserial primary key, organization_name text, status boolean default true);
create table druthion_test.app_user (
  user_id bigserial primary key, auth_user_id uuid, organization_id bigint, email text,
  display_name text, status boolean default true);
create table druthion_test.role (
  role_id bigserial primary key, application_id bigint, role_code text, role_name text, status boolean default true);
create table druthion_test.privilege (
  privilege_id bigserial primary key, privilege_code text, privilege_name text, status boolean default true);
create table druthion_test.role_interface_privilege (
  role_id bigint, interface_id bigint, privilege_id bigint, effect text default 'ALLOW',
  status boolean default true, primary key (role_id, interface_id, privilege_id));
create table druthion_test.user_role (
  user_role_id bigserial primary key, user_id bigint, role_id bigint, organization_id bigint,
  application_id bigint, module_id bigint, interface_id bigint, status boolean default true);

-- ── The REAL privilege functions, verbatim ──────────────────────────────────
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
returns boolean language sql stable security definer
set search_path = druthion_test, pg_temp as $$
  select exists (
    select 1 from druthion_test.app_user au
    join druthion_test.fn_effective_interface_privileges(au.user_id, p_organization_id) fp on true
    join druthion_test.application_interface ai on ai.interface_id = fp.interface_id
    join druthion_test.privilege pr on pr.privilege_id = fp.privilege_id
    where au.auth_user_id = auth.uid()
      and ai.interface_code = any(p_interface_codes)
      and pr.privilege_code = p_privilege_code
  );
$$;

-- ── The parties the two directions reach ────────────────────────────────────
create table druthion_test.customer (
  id uuid primary key default gen_random_uuid(), organization_id bigint, customer_name text,
  status text default 'ACTIVE');
create table druthion_test.vendor (
  id uuid primary key default gen_random_uuid(), organization_id bigint, vendor_name text,
  status text default 'ACTIVE');
alter table druthion_test.customer enable row level security;
alter table druthion_test.vendor   enable row level security;
-- The 8 policies 20260911133000 created, so "Stage 1 untouched" is a real claim.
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

-- ── AR / Money In ───────────────────────────────────────────────────────────
create table druthion_test.ar_invoice (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  customer_id uuid references druthion_test.customer(id),
  invoice_number text, invoice_date date,
  legal_entity_id uuid,
  total_txn_amount numeric(19,4), paid_txn_amount numeric(19,4) default 0,
  outstanding_txn_amount numeric(19,4) default 0,
  status_code text, status text default 'ACTIVE');

create table druthion_test.ar_invoice_line (
  id uuid primary key default gen_random_uuid(),
  -- ⚠️ No organization_id. The tenant is the invoice's.
  ar_invoice_id uuid not null references druthion_test.ar_invoice(id),
  line_number int, line_amount numeric(19,4), status text default 'ACTIVE');

create table druthion_test.receipt (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  -- ⚠️ Live: NOT NULL. This is what makes the legal-entity settlement boundary
  --    enforceable at all -- see the Stage 2C locked decisions.
  legal_entity_id uuid not null,
  -- ⚠️ customer_id and NO vendor_id. This table is Money In only, which is why
  --    its policy names MFIN_MI_RECEIPT and nothing else.
  customer_id uuid references druthion_test.customer(id),
  receipt_number text, receipt_date date,
  transaction_amount numeric(19,4), functional_amount numeric(19,4),
  transaction_currency_code text, functional_currency_code text,
  exchange_rate numeric(19,9), exchange_rate_date date, exchange_rate_source text,
  status_code text, status text default 'ACTIVE');

create table druthion_test.receipt_allocation (
  id uuid primary key default gen_random_uuid(),
  -- ⚠️ TWO parents, no organization_id AND no legal_entity_id. Both must agree
  --    on both -- the allocation does not HAVE a tenant or an entity, it
  --    asserts that its two parents share them.
  receipt_id uuid not null references druthion_test.receipt(id),
  ar_invoice_id uuid not null references druthion_test.ar_invoice(id),
  allocated_txn_amount numeric(19,4), allocated_func_amount numeric(19,4),
  status text default 'ACTIVE');

-- ── AP / Money Out ──────────────────────────────────────────────────────────
create table druthion_test.ap_invoice (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  vendor_id uuid references druthion_test.vendor(id),
  invoice_number text, invoice_date date,
  legal_entity_id uuid,
  total_txn_amount numeric(19,4), paid_txn_amount numeric(19,4) default 0,
  outstanding_txn_amount numeric(19,4) default 0,
  status_code text, status text default 'ACTIVE');

create table druthion_test.ap_invoice_line (
  id uuid primary key default gen_random_uuid(),
  ap_invoice_id uuid not null references druthion_test.ap_invoice(id),
  line_number int, line_amount numeric(19,4), status text default 'ACTIVE');

create table druthion_test.payment (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  legal_entity_id uuid not null,                       -- live: NOT NULL
  -- ⚠️ vendor_id and NO customer_id. Money Out only.
  vendor_id uuid references druthion_test.vendor(id),
  payment_number text, payment_date date,
  transaction_amount numeric(19,4), functional_amount numeric(19,4),
  transaction_currency_code text, functional_currency_code text,
  exchange_rate numeric(19,9), exchange_rate_date date, exchange_rate_source text,
  status_code text, status text default 'ACTIVE');

create table druthion_test.payment_allocation (
  id uuid primary key default gen_random_uuid(),
  payment_id uuid not null references druthion_test.payment(id),
  ap_invoice_id uuid not null references druthion_test.ap_invoice(id),
  allocated_txn_amount numeric(19,4), allocated_func_amount numeric(19,4),
  status text default 'ACTIVE');

-- ── The ledger: present, and it must STAY policy-free ───────────────────────
create table druthion_test.journal_entry (id uuid primary key default gen_random_uuid(), organization_id bigint);
create table druthion_test.journal_entry_line (id uuid primary key default gen_random_uuid(), journal_entry_id uuid);
create table druthion_test.posting_batch (id uuid primary key default gen_random_uuid(), organization_id bigint);
alter table druthion_test.journal_entry      enable row level security;
alter table druthion_test.journal_entry_line enable row level security;
alter table druthion_test.posting_batch      enable row level security;

-- ── The audited starting state: RLS on, no policy, DELETE granted ───────────
--
-- ⚠️ `authenticated` IS GIVEN DELETE ON PURPOSE. Starting without it would make
--    the lockdown a no-op and tests 13-15 pass vacuously — the fixture has to
--    reproduce the state the revoke is for.
do $$
declare t text;
begin
  foreach t in array array['ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                           'payment','payment_allocation','receipt','receipt_allocation']
  loop
    execute format('alter table druthion_test.%I enable row level security', t);
    execute format('grant select, insert, update, delete on druthion_test.%I to authenticated', t);
    execute format('grant select, insert, update, delete on druthion_test.%I to service_role', t);
  end loop;
end $$;

grant usage on schema druthion_test, auth to authenticated, service_role, anon;
grant execute on all functions in schema auth to authenticated, service_role, anon;
grant select on druthion_test.customer, druthion_test.vendor to authenticated, service_role;

-- ============================================================================
-- SEED
-- ============================================================================
insert into druthion_test.application (application_code, application_name) values ('MFIN','MFIN');
insert into druthion_test.application_module (application_id, module_code, module_name)
  select application_id, 'MFIN_MONEY', 'Money' from druthion_test.application;
insert into druthion_test.privilege (privilege_code, privilege_name) values
  ('FULL_ACCESS','Full'),('CREATE','Create'),('READ','Read'),('UPDATE','Update'),('DELETE','Delete');
insert into druthion_test.organization (organization_name) values ('Tenant A'), ('Tenant B');

-- ⚠️ All SIX codes are registered, including the two this migration maps to
--    NOTHING. Tests 6 and 8 grant those two and prove they open no table — which
--    is only meaningful if the codes exist and can genuinely be held.
insert into druthion_test.application_interface (application_id, module_id, interface_code, interface_name, interface_type, status)
select a.application_id, m.module_id, c.code, c.code, 'PAGE', true
from druthion_test.application a join druthion_test.application_module m on true,
     (values ('MFIN_MI_INVOICE'),('MFIN_MO_INVOICE'),
             ('MFIN_MO_PAYMENT'),('MFIN_MI_RECEIPT'),
             ('MFIN_MI_PAYMENT'),('MFIN_MO_RECEIPT')) as c(code);

-- ── Roles: one per access shape the tests need ──────────────────────────────
insert into druthion_test.role (application_id, role_code, role_name)
select application_id, r.code, r.code from druthion_test.application,
  (values ('FINALL'),       -- FULL_ACCESS on all six
          ('FINREAD'),      -- READ only on all six
          ('ROLE_MO_PAY'),  -- FULL_ACCESS on MFIN_MO_PAYMENT only
          ('ROLE_MI_REC'),  -- FULL_ACCESS on MFIN_MI_RECEIPT only
          ('ROLE_MI_PAY'),  -- FULL_ACCESS on MFIN_MI_PAYMENT only  (test 6)
          ('ROLE_MO_REC'),  -- FULL_ACCESS on MFIN_MO_RECEIPT only  (test 8)
          ('ROLE_MI_INV')   -- FULL_ACCESS on MFIN_MI_INVOICE only
   ) as r(code);

insert into druthion_test.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from druthion_test.role r, druthion_test.application_interface ai, druthion_test.privilege p
where (r.role_code = 'FINALL'      and p.privilege_code = 'FULL_ACCESS')
   or (r.role_code = 'FINREAD'     and p.privilege_code = 'READ')
   or (r.role_code = 'ROLE_MO_PAY' and p.privilege_code = 'FULL_ACCESS' and ai.interface_code = 'MFIN_MO_PAYMENT')
   or (r.role_code = 'ROLE_MI_REC' and p.privilege_code = 'FULL_ACCESS' and ai.interface_code = 'MFIN_MI_RECEIPT')
   or (r.role_code = 'ROLE_MI_PAY' and p.privilege_code = 'FULL_ACCESS' and ai.interface_code = 'MFIN_MI_PAYMENT')
   or (r.role_code = 'ROLE_MO_REC' and p.privilege_code = 'FULL_ACCESS' and ai.interface_code = 'MFIN_MO_RECEIPT')
   or (r.role_code = 'ROLE_MI_INV' and p.privilege_code = 'FULL_ACCESS' and ai.interface_code = 'MFIN_MI_INVOICE');

/**
 * The users.
 *   alice   Tenant A, everything          the baseline
 *   bob     Tenant B, everything          the leak probe
 *   carol   Tenant A, READ only           the action split
 *   dave    Tenant A, no grants           the default is closed
 *   payer   Tenant A, MFIN_MO_PAYMENT     test 5
 *   receiver Tenant A, MFIN_MI_RECEIPT    test 7
 *   mipay   Tenant A, MFIN_MI_PAYMENT     ⚠️ test 6 — must see NO payment
 *   morec   Tenant A, MFIN_MO_RECEIPT     ⚠️ test 8 — must see NO receipt
 *   inv     Tenant A, MFIN_MI_INVOICE     lines inherit the invoice's code
 */
insert into druthion_test.app_user (auth_user_id, organization_id, email, display_name, status) values
  ('aaaaaaaa-0000-4000-8000-00000000000a', 1, 'alice@t.invalid',    'Alice',    true),
  ('bbbbbbbb-0000-4000-8000-00000000000b', 2, 'bob@t.invalid',      'Bob',      true),
  ('cccccccc-0000-4000-8000-00000000000c', 1, 'carol@t.invalid',    'Carol',    true),
  ('dddddddd-0000-4000-8000-00000000000d', 1, 'dave@t.invalid',     'Dave',     true),
  ('11111111-0000-4000-8000-000000000001', 1, 'payer@t.invalid',    'Payer',    true),
  ('22222222-0000-4000-8000-000000000002', 1, 'receiver@t.invalid', 'Receiver', true),
  ('33333333-0000-4000-8000-000000000003', 1, 'mipay@t.invalid',    'MiPay',    true),
  ('44444444-0000-4000-8000-000000000004', 1, 'morec@t.invalid',    'MoRec',    true),
  ('55555555-0000-4000-8000-000000000005', 1, 'inv@t.invalid',      'Inv',      true);

insert into druthion_test.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
select u.user_id, r.role_id, o.organization_id, ai.application_id, ai.module_id, ai.interface_id, true
from druthion_test.app_user u
join druthion_test.role r on true
join druthion_test.organization o on true
join druthion_test.application_interface ai on true
where (u.display_name = 'Alice'    and r.role_code = 'FINALL'      and o.organization_id = 1)
   or (u.display_name = 'Bob'      and r.role_code = 'FINALL'      and o.organization_id = 2)
   or (u.display_name = 'Carol'    and r.role_code = 'FINREAD'     and o.organization_id = 1)
   or (u.display_name = 'Payer'    and r.role_code = 'ROLE_MO_PAY' and o.organization_id = 1 and ai.interface_code = 'MFIN_MO_PAYMENT')
   or (u.display_name = 'Receiver' and r.role_code = 'ROLE_MI_REC' and o.organization_id = 1 and ai.interface_code = 'MFIN_MI_RECEIPT')
   or (u.display_name = 'MiPay'    and r.role_code = 'ROLE_MI_PAY' and o.organization_id = 1 and ai.interface_code = 'MFIN_MI_PAYMENT')
   or (u.display_name = 'MoRec'    and r.role_code = 'ROLE_MO_REC' and o.organization_id = 1 and ai.interface_code = 'MFIN_MO_RECEIPT')
   or (u.display_name = 'Inv'      and r.role_code = 'ROLE_MI_INV' and o.organization_id = 1 and ai.interface_code = 'MFIN_MI_INVOICE');

-- ── Rows in both tenants, inserted as the owner before RLS matters ──────────
insert into druthion_test.customer (organization_id, customer_name) values (1,'Cust A'), (2,'Cust B');
insert into druthion_test.vendor   (organization_id, vendor_name)   values (1,'Vend A'), (2,'Vend B');

insert into druthion_test.ar_invoice (organization_id, legal_entity_id, customer_id, invoice_number,
                                      total_txn_amount, outstanding_txn_amount, status_code)
select o.organization_id, ('00000000-0000-4000-8000-00000000000' || o.organization_id)::uuid, c.id, 'AR-' || o.organization_id, 100.0000, 100.0000, 'OPEN'
from druthion_test.organization o join druthion_test.customer c on c.organization_id = o.organization_id;

insert into druthion_test.ap_invoice (organization_id, legal_entity_id, vendor_id, invoice_number,
                                      total_txn_amount, outstanding_txn_amount, status_code)
select o.organization_id, ('00000000-0000-4000-8000-00000000000' || o.organization_id)::uuid, v.id, 'AP-' || o.organization_id, 200.0000, 200.0000, 'OPEN'
from druthion_test.organization o join druthion_test.vendor v on v.organization_id = o.organization_id;

insert into druthion_test.ar_invoice_line (ar_invoice_id, line_number, line_amount)
select id, 1, 100 from druthion_test.ar_invoice;
insert into druthion_test.ap_invoice_line (ap_invoice_id, line_number, line_amount)
select id, 1, 200 from druthion_test.ap_invoice;

-- ⚠️ legal_entity_id is seeded per organization. The lockdown itself does not
--    care about it, but the fixture must satisfy NOT NULL, and Stage 2C's
--    legal-entity boundary will be proved against these same rows.
insert into druthion_test.receipt (organization_id, legal_entity_id, customer_id, receipt_number,
                                   transaction_amount, functional_amount,
                                   transaction_currency_code, functional_currency_code,
                                   exchange_rate, exchange_rate_source, status_code)
select o.organization_id,
       ('00000000-0000-4000-8000-00000000000' || o.organization_id)::uuid,
       c.id, 'RC-' || o.organization_id, 100.0000, 100.0000, 'USD', 'USD', 1, 'SAME_CURRENCY', 'IDENTIFIED'
from druthion_test.organization o join druthion_test.customer c on c.organization_id = o.organization_id;

insert into druthion_test.payment (organization_id, legal_entity_id, vendor_id, payment_number,
                                   transaction_amount, functional_amount,
                                   transaction_currency_code, functional_currency_code,
                                   exchange_rate, exchange_rate_source, status_code)
select o.organization_id,
       ('00000000-0000-4000-8000-00000000000' || o.organization_id)::uuid,
       v.id, 'PM-' || o.organization_id, 200.0000, 200.0000, 'USD', 'USD', 1, 'SAME_CURRENCY', 'SENT'
from druthion_test.organization o join druthion_test.vendor v on v.organization_id = o.organization_id;

-- ⚠️ CONSISTENT allocations only. A mismatched one would make the migration's
--    PART 3 data gate ABORT — which is the correct behaviour and is proved
--    separately by the harness, not by poisoning the main fixture.
insert into druthion_test.receipt_allocation (receipt_id, ar_invoice_id, allocated_txn_amount, allocated_func_amount)
select r.id, i.id, 100.0000, 100.0000
from druthion_test.receipt r join druthion_test.ar_invoice i
  on i.organization_id = r.organization_id;

insert into druthion_test.payment_allocation (payment_id, ap_invoice_id, allocated_txn_amount, allocated_func_amount)
select p.id, i.id, 200.0000, 200.0000
from druthion_test.payment p join druthion_test.ap_invoice i
  on i.organization_id = p.organization_id;
