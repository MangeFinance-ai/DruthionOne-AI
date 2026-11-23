-- Fixture for proving 20260917100000_mfin_fiscal_status_code_nullable.sql
-- against a real PostgreSQL.
--
-- ============================================================================
-- WHAT THIS IS FOR
-- ============================================================================
-- `fiscal_year` and `accounting_period` are created outside this repository, so
-- the migration cannot be tested against anything version control contains.
-- This file builds the two tables with the SHAPE THE LIVE AUDIT REPORTED, so
-- the migration then runs against it unmodified.
--
-- The live definitions, verbatim from the audit:
--
--     fiscal_year
--       id                  uuid        NOT NULL default gen_random_uuid()
--       fiscal_calendar_id  uuid        NOT NULL   -> fiscal_calendar(id)
--       fiscal_year_name    citext      NOT NULL
--       start_date          date        NOT NULL
--       end_date            date        NOT NULL
--       status_code         text        NOT NULL   -- NO DEFAULT   <- the subject
--       opened_at           timestamptz NULL
--       closed_at           timestamptz NULL
--       status              text        NOT NULL default 'ACTIVE'
--       created_at          timestamptz NOT NULL default now()
--       created_by          uuid        NOT NULL
--       updated_at          timestamptz NOT NULL default now()
--       updated_by          uuid        NOT NULL
--
--     accounting_period: the same four state columns, parented by fiscal_year_id.
--
-- ⚠️ THE NULLABILITY OF EVERY COLUMN IS PART OF THE FIXTURE, NOT A DETAIL.
--    The migration's closing assertion compares the WHOLE column/nullability
--    map before and after and demands that only the two `status_code` entries
--    moved. A fixture that got any other column's NOT NULL wrong would make
--    that assertion prove something other than what it claims.
--
-- ⚠️ NO CHECK CONSTRAINT ON `status_code`, DELIBERATELY. Its absence is the
--    migration's entire premise and its PART 1c preflight refuses if one
--    appears. A fixture that added one "for realism" would invent the very
--    vocabulary this work exists to avoid inventing -- and would turn the
--    preflight test into a test of the fixture.
--
-- ⚠️ ZERO ROWS, matching the live audit. The verify harness inserts rows itself
--    where a test needs them, so each test states its own preconditions.
--
-- Destructive: drops and rebuilds schema `druthion_test`.

drop schema if exists druthion_test cascade;
create schema druthion_test;

create extension if not exists citext;
create extension if not exists pgcrypto;

-- The parent. Only the columns the two tables under test actually reference;
-- this table is not the subject and a fuller copy would add nothing.
create table druthion_test.fiscal_calendar (
  id              uuid primary key default gen_random_uuid(),
  organization_id bigint      not null,
  calendar_code   text,
  calendar_name   text,
  status          text        not null default 'ACTIVE',
  created_at      timestamptz not null default now(),
  created_by      uuid        not null,
  updated_at      timestamptz not null default now(),
  updated_by      uuid        not null
);

create table druthion_test.fiscal_year (
  id                 uuid        primary key default gen_random_uuid(),
  fiscal_calendar_id uuid        not null references druthion_test.fiscal_calendar(id),
  fiscal_year_name   citext      not null,
  start_date         date        not null,
  end_date           date        not null,
  -- ⚠️ THE SUBJECT. NOT NULL, no default, no CHECK -- exactly as deployed.
  status_code        text        not null,
  opened_at          timestamptz,
  closed_at          timestamptz,
  status             text        not null default 'ACTIVE',
  created_at         timestamptz not null default now(),
  created_by         uuid        not null,
  updated_at         timestamptz not null default now(),
  updated_by         uuid        not null
);

create table druthion_test.accounting_period (
  id             uuid        primary key default gen_random_uuid(),
  fiscal_year_id uuid        not null references druthion_test.fiscal_year(id),
  period_number  integer,
  period_name    citext      not null,
  start_date     date        not null,
  end_date       date        not null,
  -- ⚠️ THE SUBJECT, the second copy.
  status_code    text        not null,
  opened_at      timestamptz,
  closed_at      timestamptz,
  status         text        not null default 'ACTIVE',
  created_at     timestamptz not null default now(),
  created_by     uuid        not null,
  updated_at     timestamptz not null default now(),
  updated_by     uuid        not null
);

-- One calendar, so a test that needs a year has a parent to hang it on. The two
-- tables under test stay EMPTY, matching the live row counts.
insert into druthion_test.fiscal_calendar
  (id, organization_id, calendar_code, calendar_name, created_by, updated_by)
values
  ('11111111-1111-4111-8111-111111111111', 1, 'STD', 'Standard Calendar',
   '00000000-0000-4000-8000-0000000000aa', '00000000-0000-4000-8000-0000000000aa');
