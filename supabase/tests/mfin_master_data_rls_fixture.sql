-- Fixture for proving 20260913100000 against a real Postgres.
--
-- ============================================================================
-- WHAT THIS IS FOR
-- ============================================================================
-- The master-data tables are created outside this repository, so the security
-- test cannot run against anything version control contains. This file builds a
-- database with the SAME SHAPES the migration declares: the ten direct tables,
-- the six inheritance chains including tax_rate's two, and the two global
-- tables. The migration then runs against it unmodified, and the test asks real
-- users what they can really do.
--
-- ⚠️ The privilege functions below are VERBATIM copies from the applied
--    migrations (20260904120000 and 20260906150000). Re-implementing them
--    "equivalently" would be testing a different privilege system than the one
--    production runs -- the whole exercise would prove nothing.
--
-- ⚠️ Every master-data table starts RLS-ENABLED WITH NO POLICY. That is the
--    audited live state, and starting anywhere else would let the migration
--    appear to work while actually inheriting somebody else's policy.
--
-- ============================================================================
-- THE FIVE USERS, AND WHY EACH ONE EXISTS
-- ============================================================================
--   alice  FINADMIN  in Tenant A   full access -- the baseline
--   bob    FINADMIN  in Tenant B   full access, OTHER tenant -- the leak probe
--   carol  FINREAD   in Tenant A   READ only -- proves the action split is real
--   erin   FINTAXCAT in Tenant A   MFIN_ADM_TAX_CAT and NOTHING ELSE
--   dave   (no grants at all)      proves the default is closed
--   frank  FINADMIN in Tenant A but app_user.status = false -- deactivated
--
-- ⚠️ erin is the test for a specific defect. tax_category's ownership runs
--    through tax_regime, and a policy written as a plain subquery would be
--    filtered by tax_regime's OWN policy -- so erin, who holds the categories
--    screen but not the regimes screen, would see zero categories and the grant
--    would look broken. She must see her tenant's categories.
--
-- ⚠️ frank is the test that the global currency/code_list policy is not
--    `using (true)` wearing a disguise. A deactivated user must lose the ISO
--    currency list along with everything else.

create schema if not exists druthion_test;

-- ⚠️ Created FIRST. Policies name `authenticated` as a grantee, and a
--    `create policy ... to authenticated` against a role that does not exist yet
--    fails -- which is how an earlier run of this fixture silently produced zero
--    customer/vendor policies.
do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then
    create role authenticated;
  end if;
end $$;

-- Supabase's auth.uid(), stubbed against a session GUC so a test can "sign in".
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

-- ── The REAL privilege functions, verbatim from the applied migrations ──────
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

-- ============================================================================
-- THE TEN DIRECT TABLES -- each carries organization_id as bigint.
-- ============================================================================
create table druthion_test.legal_entity (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  legal_entity_code text, legal_name text, status text default 'ACTIVE');
create table druthion_test.organization_location (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  location_code text, location_name text, status text default 'ACTIVE');
create table druthion_test.payment_term (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  term_code text, term_name text, due_days int, status text default 'ACTIVE');
create table druthion_test.accounting_book (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  book_code text, book_name text, status text default 'ACTIVE');
create table druthion_test.chart_of_accounts (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  coa_code text, coa_name text, status text default 'ACTIVE');
create table druthion_test.fiscal_calendar (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  calendar_code text, calendar_name text, status text default 'ACTIVE');
create table druthion_test.tax_regime (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  regime_code text, regime_name text, status text default 'ACTIVE');
create table druthion_test.document_sequence (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  sequence_code text, prefix text, next_number bigint default 1, status text default 'ACTIVE');
create table druthion_test.project (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  project_code text, project_name text, status text default 'ACTIVE');

-- ============================================================================
-- THE TWO GLOBAL TABLES -- no organization_id anywhere.
-- ============================================================================
create table druthion_test.currency (
  currency_code text primary key, currency_name text, status text default 'ACTIVE');
create table druthion_test.code_list (
  id uuid primary key default gen_random_uuid(),
  list_code text, list_name text, status text default 'ACTIVE');

-- ⚠️ code_value is DIRECT despite hanging off a global list: the list DEFINITION
--    is shared, the VALUES are each tenant's own. It carries organization_id.
create table druthion_test.code_value (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  code_list_id uuid not null references druthion_test.code_list(id),
  value_code text, value_name text, status text default 'ACTIVE');

-- ============================================================================
-- THE SIX INHERITED TABLES -- tenancy lives on an ancestor.
-- ============================================================================
create table druthion_test.account (
  id uuid primary key default gen_random_uuid(),
  chart_of_accounts_id uuid not null references druthion_test.chart_of_accounts(id),
  account_code text, account_name text, status text default 'ACTIVE');

create table druthion_test.fiscal_year (
  id uuid primary key default gen_random_uuid(),
  fiscal_calendar_id uuid not null references druthion_test.fiscal_calendar(id),
  year_code text, start_date date, end_date date, status text default 'ACTIVE');

-- ⚠️ Two hops from an organization. accounting_period -> fiscal_year ->
--    fiscal_calendar -> organization_id. No shortcut column exists, on purpose.
create table druthion_test.accounting_period (
  id uuid primary key default gen_random_uuid(),
  fiscal_year_id uuid not null references druthion_test.fiscal_year(id),
  period_code text, period_number int, status text default 'ACTIVE');

create table druthion_test.tax_category (
  id uuid primary key default gen_random_uuid(),
  tax_regime_id uuid not null references druthion_test.tax_regime(id),
  category_code text, category_name text, status text default 'ACTIVE');

create table druthion_test.tax_jurisdiction (
  id uuid primary key default gen_random_uuid(),
  tax_regime_id uuid not null references druthion_test.tax_regime(id),
  jurisdiction_code text, jurisdiction_name text, status text default 'ACTIVE');

-- ⚠️ TWO owners. The schema does not require them to agree, which is exactly
--    why the migration's policy does. Note there is no NOT NULL and no CHECK
--    tying these together: an inconsistent row is physically possible, so the
--    seed below creates one and the test proves nobody can see it.
create table druthion_test.tax_rate (
  id uuid primary key default gen_random_uuid(),
  tax_category_id uuid references druthion_test.tax_category(id),
  tax_jurisdiction_id uuid references druthion_test.tax_jurisdiction(id),
  rate_code text, rate_percent numeric, status text default 'ACTIVE');

-- ── Every one starts with RLS on and no policy -- the audited live state. ───
alter table druthion_test.legal_entity          enable row level security;
alter table druthion_test.organization_location enable row level security;
alter table druthion_test.payment_term          enable row level security;
alter table druthion_test.accounting_book       enable row level security;
alter table druthion_test.chart_of_accounts     enable row level security;
alter table druthion_test.fiscal_calendar       enable row level security;
alter table druthion_test.tax_regime            enable row level security;
alter table druthion_test.document_sequence     enable row level security;
alter table druthion_test.project               enable row level security;
alter table druthion_test.code_value            enable row level security;
alter table druthion_test.account               enable row level security;
alter table druthion_test.fiscal_year           enable row level security;
alter table druthion_test.accounting_period     enable row level security;
alter table druthion_test.tax_category          enable row level security;
alter table druthion_test.tax_jurisdiction      enable row level security;
alter table druthion_test.tax_rate              enable row level security;
alter table druthion_test.currency              enable row level security;
alter table druthion_test.code_list             enable row level security;

-- ── customer/vendor, so "the migration did not touch them" is a real claim ──
create table druthion_test.customer (id uuid primary key default gen_random_uuid(), organization_id bigint);
create table druthion_test.vendor   (id uuid primary key default gen_random_uuid(), organization_id bigint);
alter table druthion_test.customer enable row level security;
alter table druthion_test.vendor   enable row level security;
-- ⚠️ INSERT policies take WITH CHECK, never USING. Getting that wrong is how an
--    earlier run of this fixture created zero customer/vendor policies -- which
--    the rollback's own safety assertion then caught, exactly as designed.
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

-- ============================================================================
-- SEED
-- ============================================================================
insert into druthion_test.application (application_code, application_name) values ('MFIN','MFIN');
insert into druthion_test.application_module (application_id, module_code, module_name)
  select application_id, 'MFIN_ADMIN', 'Administration' from druthion_test.application;
insert into druthion_test.privilege (privilege_code, privilege_name) values
  ('FULL_ACCESS','Full'),('CREATE','Create'),('READ','Read'),('UPDATE','Update'),('DELETE','Delete');
insert into druthion_test.organization (organization_name) values ('Tenant A'), ('Tenant B');

insert into druthion_test.application_interface (application_id, module_id, interface_code, interface_name, interface_type, status)
select a.application_id, m.module_id, c.code, c.code, 'PAGE', true
from druthion_test.application a join druthion_test.application_module m on true,
     (values ('MFIN_ADM_ENTITY'),('MFIN_ADM_LOCATION'),('MFIN_ADM_PAYTERM'),('MFIN_ADM_BOOK'),
             ('MFIN_ADM_COA'),('MFIN_ADM_PERIOD'),('MFIN_ADM_TAX_REGIME'),('MFIN_ADM_TAX_JURIS'),
             ('MFIN_ADM_TAX_CAT'),('MFIN_ADM_TAX_RATE'),('MFIN_ADM_CURRENCY'),('MFIN_ADM_CODELIST'),
             ('MFIN_ADM_SEQUENCE'),('MFIN_ADM_PROJECT')) as c(code);

insert into druthion_test.role (application_id, role_code, role_name)
select application_id, r.code, r.code from druthion_test.application,
  (values ('FINADMIN'),('FINREAD'),('FINTAXCAT')) as r(code);

-- FINADMIN  -> FULL_ACCESS on every interface.
-- FINREAD   -> READ only, on every interface.
-- FINTAXCAT -> FULL_ACCESS on MFIN_ADM_TAX_CAT and nothing else.
insert into druthion_test.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from druthion_test.role r, druthion_test.application_interface ai, druthion_test.privilege p
where (r.role_code = 'FINADMIN'  and p.privilege_code = 'FULL_ACCESS')
   or (r.role_code = 'FINREAD'   and p.privilege_code = 'READ')
   or (r.role_code = 'FINTAXCAT' and p.privilege_code = 'FULL_ACCESS'
       and ai.interface_code = 'MFIN_ADM_TAX_CAT');

insert into druthion_test.app_user (auth_user_id, organization_id, email, display_name, status) values
  ('aaaaaaaa-0000-4000-8000-00000000000a', 1, 'alice@t.invalid', 'Alice', true),
  ('bbbbbbbb-0000-4000-8000-00000000000b', 2, 'bob@t.invalid',   'Bob',   true),
  ('cccccccc-0000-4000-8000-00000000000c', 1, 'carol@t.invalid', 'Carol', true),
  ('dddddddd-0000-4000-8000-00000000000d', 1, 'dave@t.invalid',  'Dave',  true),
  ('eeeeeeee-0000-4000-8000-00000000000e', 1, 'erin@t.invalid',  'Erin',  true),
  -- ⚠️ Deactivated. Holds a role row, but app_user.status is false.
  ('ffffffff-0000-4000-8000-00000000000f', 1, 'frank@t.invalid', 'Frank', false);

insert into druthion_test.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
select u.user_id, r.role_id, o.organization_id, ai.application_id, ai.module_id, ai.interface_id, true
from druthion_test.app_user u
join druthion_test.role r on true
join druthion_test.organization o on true
join druthion_test.application_interface ai on true
where (u.display_name = 'Alice' and r.role_code = 'FINADMIN'  and o.organization_id = 1)
   or (u.display_name = 'Bob'   and r.role_code = 'FINADMIN'  and o.organization_id = 2)
   or (u.display_name = 'Carol' and r.role_code = 'FINREAD'   and o.organization_id = 1)
   or (u.display_name = 'Erin'  and r.role_code = 'FINTAXCAT' and o.organization_id = 1
       and ai.interface_code = 'MFIN_ADM_TAX_CAT')
   or (u.display_name = 'Frank' and r.role_code = 'FINADMIN'  and o.organization_id = 1);

-- ── Rows in both tenants, inserted as the table owner, before RLS matters ───
insert into druthion_test.legal_entity (organization_id, legal_entity_code, legal_name) values
  (1, 'LE-A', 'Tenant A Entity'), (2, 'LE-B', 'Tenant B Entity');
insert into druthion_test.organization_location (organization_id, location_code, location_name) values
  (1, 'LOC-A', 'Tenant A HQ'), (2, 'LOC-B', 'Tenant B HQ');
insert into druthion_test.payment_term (organization_id, term_code, term_name, due_days) values
  (1, 'NET30', 'Net 30', 30), (2, 'NET60', 'Net 60', 60);
insert into druthion_test.accounting_book (organization_id, book_code, book_name) values
  (1, 'BK-A', 'Tenant A Book'), (2, 'BK-B', 'Tenant B Book');
insert into druthion_test.chart_of_accounts (organization_id, coa_code, coa_name) values
  (1, 'COA-A', 'Tenant A Chart'), (2, 'COA-B', 'Tenant B Chart');
insert into druthion_test.fiscal_calendar (organization_id, calendar_code, calendar_name) values
  (1, 'CAL-A', 'Tenant A Calendar'), (2, 'CAL-B', 'Tenant B Calendar');
insert into druthion_test.tax_regime (organization_id, regime_code, regime_name) values
  (1, 'TR-A', 'Tenant A Regime'), (2, 'TR-B', 'Tenant B Regime');
insert into druthion_test.document_sequence (organization_id, sequence_code, prefix) values
  (1, 'SEQ-A', 'A-'), (2, 'SEQ-B', 'B-');
insert into druthion_test.project (organization_id, project_code, project_name) values
  (1, 'PRJ-A', 'Tenant A Project'), (2, 'PRJ-B', 'Tenant B Project');

insert into druthion_test.currency (currency_code, currency_name) values
  ('USD','US Dollar'), ('GBP','Pound Sterling'), ('INR','Indian Rupee');
insert into druthion_test.code_list (list_code, list_name) values
  ('PAYMENT_METHOD','Payment Method'), ('COST_CENTRE','Cost Centre');

-- code_value: each tenant's own values, hanging off the SHARED list rows.
insert into druthion_test.code_value (organization_id, code_list_id, value_code, value_name)
select o.organization_id, cl.id, 'V-' || o.organization_id || '-' || cl.list_code,
       'Value for org ' || o.organization_id
from druthion_test.organization o, druthion_test.code_list cl;

-- Inherited rows, one chain per tenant.
insert into druthion_test.account (chart_of_accounts_id, account_code, account_name)
select id, 'ACC-' || coa_code, 'Account in ' || coa_name from druthion_test.chart_of_accounts;

insert into druthion_test.fiscal_year (fiscal_calendar_id, year_code, start_date, end_date)
select id, 'FY26-' || calendar_code, date '2026-01-01', date '2026-12-31'
from druthion_test.fiscal_calendar;

insert into druthion_test.accounting_period (fiscal_year_id, period_code, period_number)
select id, 'P01-' || year_code, 1 from druthion_test.fiscal_year;

insert into druthion_test.tax_category (tax_regime_id, category_code, category_name)
select id, 'CAT-' || regime_code, 'Category in ' || regime_name from druthion_test.tax_regime;

insert into druthion_test.tax_jurisdiction (tax_regime_id, jurisdiction_code, jurisdiction_name)
select id, 'JUR-' || regime_code, 'Jurisdiction in ' || regime_name from druthion_test.tax_regime;

-- ⚠️ THREE tax_rate rows, and the third is the point of this fixture.
--    1. consistent, Tenant A   -- Alice must see it, Bob must not
--    2. consistent, Tenant B   -- Bob must see it, Alice must not
--    3. MISMATCHED: category from Tenant A, jurisdiction from Tenant B.
--       Nothing in the schema forbids it. NOBODY may see it -- not Alice, not
--       Bob. A policy that picked either path alone would expose it to one of
--       them, and that is the defect the dual-path predicate exists to prevent.
insert into druthion_test.tax_rate (tax_category_id, tax_jurisdiction_id, rate_code, rate_percent)
select tc.id, tj.id, 'RATE-CONSISTENT-' || tr.organization_id, 10
from druthion_test.tax_regime tr
join druthion_test.tax_category tc     on tc.tax_regime_id = tr.id
join druthion_test.tax_jurisdiction tj on tj.tax_regime_id = tr.id;

insert into druthion_test.tax_rate (tax_category_id, tax_jurisdiction_id, rate_code, rate_percent)
select tc.id, tj.id, 'RATE-MISMATCHED', 99
from druthion_test.tax_category tc
join druthion_test.tax_regime cr on cr.id = tc.tax_regime_id and cr.organization_id = 1
join druthion_test.tax_jurisdiction tj on true
join druthion_test.tax_regime jr on jr.id = tj.tax_regime_id and jr.organization_id = 2;

grant usage on schema druthion_test, auth to authenticated;
grant execute on all functions in schema auth to authenticated;
