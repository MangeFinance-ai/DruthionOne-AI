-- Fixture for the Stage 2A DELETE lockdown proof.
--
-- ⚠️ THE TABLE SHAPES HERE ARE PLACEHOLDERS AND DO NOT CLAIM TO BE THE LIVE
--    SCHEMA. The pending audit will supply that. Every column below exists only
--    to give the delete attempts a real row to aim at — the lockdown depends on
--    TABLE NAMES and ACLs, and on nothing else, which is exactly why this half
--    could be proven before the audit landed.
--
--    When the audit arrives these definitions are replaced by the real ones and
--    the tests below do not change, because they assert privileges rather than
--    columns.

create schema if not exists druthion_test;

-- Supabase's three application roles, as they exist in a real project.
do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated; end if;
  -- ⚠️ BYPASSRLS, as Supabase grants it. Test 3 checks service_role can still
  --    genuinely delete, not merely that an ACL row survived — and without
  --    BYPASSRLS a policy-less table would stop it for the wrong reason.
  if not exists (select 1 from pg_roles where rolname = 'service_role') then create role service_role bypassrls; end if;
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon; end if;
end $$;

-- Supabase's `auth` schema and `auth.uid()`, stubbed against a session GUC so a
-- test can "sign in".
create schema if not exists auth;
create or replace function auth.uid() returns uuid language sql stable as $$
  select nullif(current_setting('test.auth_uid', true), '')::uuid;
$$;

-- ── The eight, in placeholder form ──────────────────────────────────────────
create table druthion_test.ar_invoice (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  invoice_number text, status text default 'ACTIVE');
create table druthion_test.ar_invoice_line (
  id uuid primary key default gen_random_uuid(),
  ar_invoice_id uuid not null references druthion_test.ar_invoice(id),
  status text default 'ACTIVE');
create table druthion_test.ap_invoice (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  status text default 'ACTIVE');
create table druthion_test.ap_invoice_line (
  id uuid primary key default gen_random_uuid(),
  ap_invoice_id uuid not null references druthion_test.ap_invoice(id),
  status text default 'ACTIVE');
create table druthion_test.payment (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  status text default 'ACTIVE');
create table druthion_test.payment_allocation (
  id uuid primary key default gen_random_uuid(),
  payment_id uuid not null references druthion_test.payment(id),
  ap_invoice_id uuid references druthion_test.ap_invoice(id),
  status text default 'ACTIVE');
create table druthion_test.receipt (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  status text default 'ACTIVE');
create table druthion_test.receipt_allocation (
  id uuid primary key default gen_random_uuid(),
  receipt_id uuid not null references druthion_test.receipt(id),
  ar_invoice_id uuid references druthion_test.ar_invoice(id),
  status text default 'ACTIVE');

-- ── The audited starting state: RLS on, no policy, application roles granted ─
--
-- ⚠️ `authenticated` IS GIVEN DELETE HERE ON PURPOSE. Starting without it would
--    make the lockdown a no-op and every test below pass vacuously — the
--    fixture has to reproduce the state the revoke is for.
do $$
declare t text;
begin
  foreach t in array array['ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                           'payment','payment_allocation','receipt','receipt_allocation']
  loop
    execute format('alter table druthion_test.%I enable row level security', t);
    execute format('grant select, insert, update, delete on druthion_test.%I to authenticated', t);
    -- The backend role the lockdown must leave alone.
    execute format('grant select, insert, update, delete on druthion_test.%I to service_role', t);
  end loop;
end $$;

grant usage on schema druthion_test, auth to authenticated, service_role, anon;
grant execute on all functions in schema auth to authenticated, service_role, anon;

-- ── One row per table, so a delete attempt has a real target ────────────────
insert into druthion_test.ar_invoice (organization_id, invoice_number) values (1, 'INV-A1');
insert into druthion_test.ap_invoice (organization_id) values (1);
insert into druthion_test.payment (organization_id) values (1);
insert into druthion_test.receipt (organization_id) values (1);
insert into druthion_test.ar_invoice_line (ar_invoice_id) select id from druthion_test.ar_invoice;
insert into druthion_test.ap_invoice_line (ap_invoice_id) select id from druthion_test.ap_invoice;
insert into druthion_test.payment_allocation (payment_id, ap_invoice_id)
  select p.id, i.id from druthion_test.payment p, druthion_test.ap_invoice i;
insert into druthion_test.receipt_allocation (receipt_id, ar_invoice_id)
  select r.id, i.id from druthion_test.receipt r, druthion_test.ar_invoice i;

-- ⚠️ A SELECT policy on each, so `authenticated` can SEE the rows it will fail
--    to delete. Without it the delete would match nothing for a reason that has
--    nothing to do with the grant, and test 2 could not tell ZERO from RAISED
--    honestly.
do $$
declare t text;
begin
  foreach t in array array['ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                           'payment','payment_allocation','receipt','receipt_allocation']
  loop
    execute format('create policy %I on druthion_test.%I for select to authenticated using (true)',
                   'fixture_' || t || '_select', t);
  end loop;
end $$;
