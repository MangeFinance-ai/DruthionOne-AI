-- Fixture for proving 20260918100000_mfin_project_billing_type_nullable.sql
-- against a real PostgreSQL.
--
-- ============================================================================
-- WHAT THIS IS FOR
-- ============================================================================
-- `project` is created outside this repository, so the migration cannot be
-- tested against anything version control contains. This file builds it with the
-- SHAPE THE LIVE AUDIT REPORTED -- all ten NOT NULL columns with no default --
-- so the migration then runs against it unmodified.
--
-- ⚠️ THE NULLABILITY OF EVERY COLUMN IS PART OF THE FIXTURE, NOT A DETAIL. The
--    migration's closing assertion compares the WHOLE column/nullability map
--    before and after and demands that only `billing_type_code` moved, and its
--    preflight refuses if any of the other nine is already nullable. A fixture
--    that got one wrong would make both checks prove something other than what
--    they claim.
--
-- ⚠️ NO CHECK CONSTRAINT AND NO FK ON `billing_type_code`, DELIBERATELY. Their
--    absence is the migration's entire premise, and preflights 1c and 1d refuse
--    if either appears. A fixture that added one "for realism" would invent the
--    very vocabulary this work exists to avoid inventing -- and would turn those
--    preflights into tests of the fixture.
--
-- ⚠️ `ar_invoice_line` IS INCLUDED because the ROLLBACK counts the invoice lines
--    that reference an affected project, to show the operator the cost of
--    deleting rows rather than letting them guess at it.
--
-- ⚠️ ZERO PROJECT ROWS, matching the live audit. The verify harness inserts rows
--    itself where a test needs them, so each test states its own preconditions.
--
-- Destructive: drops and rebuilds schema `druthion_test`.

drop schema if exists druthion_test cascade;
create schema druthion_test;

create extension if not exists citext;
create extension if not exists pgcrypto;

-- Parents. Only what `project` references; these are not the subject.
create table druthion_test.legal_entity (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  legal_name text not null);

create table druthion_test.customer (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  customer_name text not null);

create table druthion_test.payment_term (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  term_name text not null);

create table druthion_test.currency (
  currency_code char(3) primary key,
  currency_name text not null);

-- ⚠️ THE SUBJECT. Ten NOT NULL columns with no default, exactly as the live
--    audit reported them, in declaration order.
create table druthion_test.project (
  id                    uuid        primary key default gen_random_uuid(),
  organization_id       bigint      not null,
  legal_entity_id       uuid        not null references druthion_test.legal_entity(id),
  customer_id           uuid        not null references druthion_test.customer(id),
  project_code          citext      not null,
  project_name          text        not null,
  -- ⚠️ THE COLUMN UNDER TEST. NOT NULL, no default, no CHECK, no FK.
  billing_type_code     text        not null,
  payment_term_id       uuid        not null references druthion_test.payment_term(id),
  billing_currency_code char(3)     not null references druthion_test.currency(currency_code),
  -- Nullable, and stays that way: no screen renders them and nothing reads them.
  customer_bill_rate    numeric(19,4),
  total_hours           numeric(19,4),
  billable_hours        numeric(19,4),
  budget_amount         numeric(19,4),
  start_date            date,
  end_date              date,
  status                text        not null default 'ACTIVE',
  created_at            timestamptz not null default now(),
  created_by            uuid        not null,
  updated_at            timestamptz not null default now(),
  updated_by            uuid        not null,
  -- ⚠️ TWO IDENTICAL UNIQUE CONSTRAINTS, as the live schema carries them. Not a
  --    copy-paste slip in this file: `druthion-one-mfin-backend-gap.md` records
  --    the duplication and says not to reproduce it in new tables.
  constraint uq_project_org_code  unique (organization_id, project_code),
  constraint uq_project_org_code2 unique (organization_id, project_code),
  constraint chk_project_status   check (status in ('ACTIVE','INACTIVE')));

-- ⚠️ The inbound reference the rollback counts. A project is not a free-standing
--    row: deleting one to satisfy a column constraint breaks invoice lines.
create table druthion_test.ar_invoice_line (
  id         uuid primary key default gen_random_uuid(),
  project_id uuid references druthion_test.project(id),
  line_amount numeric(19,4));

-- The parents a test needs to insert a project. `project` itself stays EMPTY,
-- matching the live row count.
insert into druthion_test.legal_entity (id, organization_id, legal_name)
values ('44444444-4444-4444-8444-444444444444', 1, 'Northstar Ltd');
insert into druthion_test.customer (id, organization_id, customer_name)
values ('11111111-1111-4111-8111-111111111111', 1, 'Meridian Health');
insert into druthion_test.payment_term (id, organization_id, term_name)
values ('77777777-7777-4777-8777-777777777777', 1, 'Net 30');
insert into druthion_test.currency (currency_code, currency_name)
values ('USD', 'US Dollar');
