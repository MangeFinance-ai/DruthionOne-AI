-- Fixture for the MFIN OOB migrations (20260923100000 + 20260923110000).
--
-- ⚠️ SCRATCH DATABASES ONLY. It drops and rebuilds `druthion_test` and the
--    `auth` shim. Never run it against anything that holds real rows.
--
-- ⚠️ IT REBUILDS ONLY WHAT THE OOB PATH TOUCHES, and it copies the LIVE column
--    types and nullability reported by
--    supabase/probes/mfin_simple_consulting_oob_probe_live_20260916.txt —
--    `account.allow_posting NOT NULL DEFAULT false`, `account_type_code NOT
--    NULL`, `created_by uuid NOT NULL` everywhere, `payment_term.due_days NOT
--    NULL`, `currency_code character(3)`. A fixture that relaxed any of those
--    would let a migration pass here and fail on apply.
--
-- Usage:
--   psql -f supabase/tests/mfin_oob_fixture.sql
--   psql -f supabase/migrations/20260923100000_mfin_oob_foundation.sql
--   psql -f supabase/migrations/20260923110000_mfin_oob_provisioning.sql
--   psql -f supabase/tests/mfin_oob_test.sql

\set ON_ERROR_STOP on

drop schema if exists druthion_test cascade;
drop schema if exists auth cascade;
create schema druthion_test;
create schema auth;

do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated; end if;
  if not exists (select 1 from pg_roles where rolname = 'anon')          then create role anon;          end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role')  then create role service_role;  end if;
end $$;

grant usage on schema druthion_test to anon, authenticated, service_role;
-- ⚠️ AND ON `auth`. Live Supabase grants it; without it every RLS policy that
--    calls auth.uid() fails with "permission denied for schema auth" the moment
--    it is evaluated as `authenticated` — which looks exactly like a policy
--    defect and is not one.
grant usage on schema auth to anon, authenticated, service_role;

-- ⚠️ The same shim the invoice-contract fixture uses: auth.uid() reads a session
--    GUC, so a test can be a specific signed-in user.
create or replace function auth.uid() returns uuid language sql stable as $$
  select nullif(current_setting('test.auth_uid', true), '')::uuid
$$;

-- ── Core tables ─────────────────────────────────────────────────────────────
create table druthion_test.organization (
  organization_id bigserial primary key, organization_name text not null,
  state_id bigint, city_id bigint);

create table druthion_test.country (
  country_id bigserial primary key, country_code text not null unique,
  country_name text not null, status boolean not null default true);

create table druthion_test.currency (
  currency_code character(3) primary key, currency_name text not null,
  status text not null default 'ACTIVE');

create table druthion_test.app_user (
  user_id bigserial primary key, auth_user_id uuid, organization_id bigint,
  status boolean not null default true);

create table druthion_test.legal_entity (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references druthion_test.organization(organization_id),
  legal_entity_code text not null, legal_name text not null,
  country_id bigint not null references druthion_test.country(country_id),
  functional_currency_code character(3) not null references druthion_test.currency(currency_code),
  parent_legal_entity_id uuid references druthion_test.legal_entity(id),
  status text not null default 'ACTIVE');

create table druthion_test.chart_of_accounts (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references druthion_test.organization(organization_id),
  legal_entity_id uuid not null references druthion_test.legal_entity(id),
  coa_code text not null, coa_name text not null,
  status text not null default 'ACTIVE',
  created_at timestamptz not null default now(), created_by uuid not null,
  updated_at timestamptz not null default now(), updated_by uuid not null,
  unique (legal_entity_id, coa_code));

create table druthion_test.account (
  id uuid primary key default gen_random_uuid(),
  chart_of_accounts_id uuid not null references druthion_test.chart_of_accounts(id),
  parent_account_id uuid references druthion_test.account(id),
  account_code text not null, account_name text not null,
  account_type_code text not null, normal_balance_code text not null,
  allow_posting boolean not null default false,
  status text not null default 'ACTIVE',
  created_at timestamptz not null default now(), created_by uuid not null,
  updated_at timestamptz not null default now(), updated_by uuid not null,
  unique (chart_of_accounts_id, account_code));

create table druthion_test.payment_term (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references druthion_test.organization(organization_id),
  term_code text not null, term_name text not null,
  due_days integer not null, discount_days integer, discount_percent numeric,
  status text not null default 'ACTIVE',
  created_at timestamptz not null default now(), created_by uuid not null,
  updated_at timestamptz not null default now(), updated_by uuid not null,
  unique (organization_id, term_code));

create table druthion_test.code_list (
  id uuid primary key default gen_random_uuid(),
  list_code text not null unique, list_name text not null,
  status text not null default 'ACTIVE',
  created_at timestamptz not null default now(), created_by uuid not null,
  updated_at timestamptz not null default now(), updated_by uuid not null);

create table druthion_test.code_value (
  id uuid primary key default gen_random_uuid(),
  code_list_id uuid not null references druthion_test.code_list(id),
  organization_id bigint not null references druthion_test.organization(organization_id),
  value_code text not null, value_label text not null,
  display_order integer not null,
  status text not null default 'ACTIVE',
  created_at timestamptz not null default now(), created_by uuid not null,
  updated_at timestamptz not null default now(), updated_by uuid not null,
  unique (code_list_id, organization_id, value_code));

create table druthion_test.fiscal_calendar (
  id uuid primary key default gen_random_uuid(),
  legal_entity_id uuid not null references druthion_test.legal_entity(id),
  calendar_code text not null);

create table druthion_test.fiscal_year (
  id uuid primary key default gen_random_uuid(),
  fiscal_calendar_id uuid not null references druthion_test.fiscal_calendar(id),
  fiscal_year_name text not null, start_date date not null);

create table druthion_test.document_sequence (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references druthion_test.organization(organization_id),
  legal_entity_id uuid not null references druthion_test.legal_entity(id),
  document_type_code text not null,
  fiscal_year_id uuid references druthion_test.fiscal_year(id),
  prefix text, suffix text, next_number integer not null default 1,
  padding_length integer not null default 6, reset_frequency text not null default 'YEARLY',
  status text not null default 'ACTIVE',
  created_at timestamptz not null default now(), created_by uuid not null,
  updated_at timestamptz not null default now(), updated_by uuid not null);

-- ── The authorization helpers the policies and the RPC call ────────────────
-- ⚠️ Same shapes as live, not "equivalent" ones: the provisioning function is
--    tested through the real predicates it will meet.
create table druthion_test.test_grant (
  auth_user_id uuid not null, organization_id bigint not null,
  interface_code text not null, action text not null);

create or replace function druthion_test.fn_mfin_is_active_app_user() returns boolean
language sql stable as $$
  select exists (select 1 from druthion_test.app_user au
                 where au.auth_user_id = auth.uid() and au.status)
$$;

create or replace function druthion_test.fn_caller_organization_id() returns bigint
language sql stable as $$
  select au.organization_id from druthion_test.app_user au
  where au.auth_user_id = auth.uid() and au.status limit 1
$$;

create or replace function druthion_test.fn_has_interface_privilege_in_org(
  p_org bigint, p_codes text[], p_action text) returns boolean
language sql stable as $$
  select exists (
    select 1 from druthion_test.test_grant g
    where g.auth_user_id = auth.uid() and g.organization_id = p_org
      and g.interface_code = any(p_codes) and g.action = p_action)
$$;

create or replace function druthion_test.fn_mfin_org_of_chart_of_accounts(p_coa uuid) returns bigint
language sql stable as $$
  select coa.organization_id from druthion_test.chart_of_accounts coa where coa.id = p_coa
$$;

grant select, insert, update, delete on all tables in schema druthion_test to authenticated;
grant usage, select on all sequences in schema druthion_test to authenticated;
grant execute on all functions in schema druthion_test to authenticated;
-- ⚠️ code_list is SELECT-only for `authenticated` on live. The fixture mirrors
--    that, because it is the whole reason provisioning must be SECURITY DEFINER.
revoke insert, update, delete on druthion_test.code_list from authenticated;

-- ── Seed: one organization, two legal entities, a fiscal year each ─────────
insert into druthion_test.organization (organization_id, organization_name, state_id, city_id)
values (1, 'Acme Holdings', 10, 100);
select setval(pg_get_serial_sequence('druthion_test.organization','organization_id'), 1, true);

insert into druthion_test.country (country_id, country_code, country_name)
values (1, 'US', 'United States'), (2, 'IN', 'India');
select setval(pg_get_serial_sequence('druthion_test.country','country_id'), 2, true);

insert into druthion_test.currency (currency_code, currency_name)
values ('USD','US Dollar'), ('INR','Indian Rupee'), ('GBP','Pound Sterling');

-- ALICE may configure; MALLORY is signed in but holds nothing.
insert into druthion_test.app_user (auth_user_id, organization_id) values
  ('11111111-1111-4111-8111-111111111111', 1),
  ('22222222-2222-4222-8222-222222222222', 1);

-- ⚠️ READ AND UPDATE AS WELL AS CREATE. An administrator who may configure a
--    tenant may also correct it, and the UPDATE policies are what the
--    legal-entity-currency invariants are exercised through: with CREATE only,
--    an UPDATE matches no rows, raises nothing, and a test asserting "this is
--    refused" passes for the wrong reason.
insert into druthion_test.test_grant (auth_user_id, organization_id, interface_code, action)
select '11111111-1111-4111-8111-111111111111', 1, code, act
from (values ('MFIN_ADM_COA'),('MFIN_ADM_PAYTERM'),('MFIN_ADM_CODELIST'),
             ('MFIN_ADM_ENTITY'),('MFIN_ADM_SEQUENCE')) as t(code)
cross join (values ('CREATE'),('READ'),('UPDATE')) as a(act);

insert into druthion_test.legal_entity (id, organization_id, legal_entity_code, legal_name, country_id, functional_currency_code)
values
  ('aaaaaaaa-0000-4000-8000-000000000001', 1, 'LE-A', 'Acme US Inc',    1, 'USD'),
  ('bbbbbbbb-0000-4000-8000-000000000002', 1, 'LE-B', 'Acme India Pvt', 2, 'INR');

insert into druthion_test.fiscal_calendar (id, legal_entity_id, calendar_code) values
  ('cccccccc-0000-4000-8000-000000000001', 'aaaaaaaa-0000-4000-8000-000000000001', 'CAL-A'),
  ('cccccccc-0000-4000-8000-000000000002', 'bbbbbbbb-0000-4000-8000-000000000002', 'CAL-B');

insert into druthion_test.fiscal_year (fiscal_calendar_id, fiscal_year_name, start_date) values
  ('cccccccc-0000-4000-8000-000000000001', 'FY2026', '2026-01-01'),
  ('cccccccc-0000-4000-8000-000000000002', 'FY2026', '2026-04-01');
