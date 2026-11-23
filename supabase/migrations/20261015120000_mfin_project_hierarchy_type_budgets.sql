-- MFin Sprint 4, Part B + C: project hierarchy/type vocabulary, and versioned quarterly budgets.
-- Independent of Part A (20261014110000) -- these columns/tables live entirely on mfin.project and two new
-- tables; nothing here depends on wfo.wfo_project being resolved or reshaped.
-- NOT APPLIED to any database.
-- ROLLBACK: supabase/rollbacks/20261014120000_mfin_project_hierarchy_type_budgets_rollback.sql
-- TEST: supabase/tests/mfin_project_hierarchy_budgets_20261014120000_test.sql

begin;

do $$
begin
  if to_regclass('mfin.project') is null or to_regclass('mfin.fiscal_year') is null
     or to_regclass('mfin.journal_entry_line') is null then
    raise exception '20261014120000: a table this migration depends on is missing. Nothing was changed.';
  end if;
  raise notice '20261014120000 PREFLIGHT PASSED.';
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART B: project_type / billing_model / parent_project_id.
-- project_type and billing_model columns already exist, bare, if 20261014110000 ran first (Part A needed them to
-- stamp the rows it creates); `add column if not exists` makes this idempotent either order.
-- ═══════════════════════════════════════════════════════════════════════════════
alter table mfin.project add column if not exists project_type text;
alter table mfin.project add column if not exists billing_model text;
alter table mfin.project add column if not exists parent_project_id uuid references mfin.project(id);

-- Backfill every EXISTING row (Part A's own inserts already set both correctly and are no-ops here).
update mfin.project set project_type = case when customer_id is not null then 'EXTERNAL' else 'INTERNAL' end
where project_type is null;
update mfin.project set billing_model = case
  when billing_type_code = 'TM' then 'TIME_AND_MATERIALS'
  when billing_type_code = 'FIXED' then 'FIXED_PRICE'
  when customer_id is not null then 'TIME_AND_MATERIALS'
  else 'NON_BILLABLE' end
where billing_model is null;
-- The auto-created General project is INTERNAL + NON_BILLABLE, explicitly, even if it predates this migration.
update mfin.project set project_type = 'INTERNAL', billing_model = 'NON_BILLABLE'
where upper(project_code) = 'GENERAL' and customer_id is null;

alter table mfin.project alter column project_type set not null;
alter table mfin.project alter column billing_model set not null;
alter table mfin.project drop constraint if exists mfin_project_type_check;
alter table mfin.project add constraint mfin_project_type_check check (project_type in ('INTERNAL', 'EXTERNAL'));
alter table mfin.project drop constraint if exists mfin_project_billing_model_check;
alter table mfin.project add constraint mfin_project_billing_model_check
  check (billing_model in ('NON_BILLABLE', 'TIME_AND_MATERIALS', 'FIXED_PRICE', 'RETAINER', 'MILESTONE', 'COST_PLUS', 'PASS_THROUGH'));
alter table mfin.project drop constraint if exists mfin_project_type_customer_check;
alter table mfin.project add constraint mfin_project_type_customer_check
  check ((project_type = 'EXTERNAL' and customer_id is not null) or (project_type = 'INTERNAL' and customer_id is null));

comment on column mfin.project.billing_type_code is
  'Superseded by billing_model (20261014120000). Kept until the UI cuts over to billing_model; drop in a follow-up migration, not this one (per this sprint''s own instruction).';

-- Cycle guard: a project may not be its own ancestor. Checked on every insert/update of parent_project_id by
-- walking up the chain (bounded -- a real hierarchy is a handful of levels, never thousands).
create or replace function mfin.fn_mfin_guard_project_hierarchy()
returns trigger
language plpgsql
security definer
set search_path = mfin, pg_temp
as $$
declare v_current uuid; v_depth int := 0;
begin
  if new.parent_project_id is null then return new; end if;
  if new.parent_project_id = new.id then
    raise exception 'A project cannot be its own parent.' using errcode = '23514';
  end if;
  v_current := new.parent_project_id;
  while v_current is not null loop
    v_depth := v_depth + 1;
    if v_depth > 50 then
      raise exception 'Project hierarchy too deep (or a cycle slipped past the direct check).' using errcode = '23514';
    end if;
    if v_current = new.id then
      raise exception 'Project % cannot be its own ancestor -- % already leads back to it.', new.id, new.parent_project_id
        using errcode = '23514';
    end if;
    select parent_project_id into v_current from mfin.project where id = v_current;
  end loop;
  -- A child inherits its organization and legal entity from its parent -- enforced, not merely copied once.
  if exists (select 1 from mfin.project p where p.id = new.parent_project_id
             and (p.organization_id <> new.organization_id or p.legal_entity_id <> new.legal_entity_id)) then
    raise exception 'A child project must share its parent''s organization and legal entity.' using errcode = '23514';
  end if;
  return new;
end $$;
drop trigger if exists trg_mfin_guard_project_hierarchy on mfin.project;
create trigger trg_mfin_guard_project_hierarchy
  before insert or update of parent_project_id, organization_id, legal_entity_id on mfin.project
  for each row execute function mfin.fn_mfin_guard_project_hierarchy();

-- A customer-facing billing document (an AR invoice line tagged to a project) requires an EXTERNAL project.
create or replace function mfin.fn_mfin_guard_billing_document_project()
returns trigger
language plpgsql
security definer
set search_path = mfin, pg_temp
as $$
declare v_type text;
begin
  if new.project_id is null then return new; end if;
  select project_type into v_type from mfin.project where id = new.project_id;
  if v_type is distinct from 'EXTERNAL' then
    raise exception 'A customer-facing billing document may only be tagged to an EXTERNAL project.' using errcode = '23514';
  end if;
  return new;
end $$;
drop trigger if exists trg_mfin_guard_ar_invoice_line_project on mfin.ar_invoice_line;
create trigger trg_mfin_guard_ar_invoice_line_project
  before insert or update of project_id on mfin.ar_invoice_line
  for each row execute function mfin.fn_mfin_guard_billing_document_project();

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART C: versioned quarterly budgets.
-- ═══════════════════════════════════════════════════════════════════════════════
create table if not exists mfin.project_budget (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  project_id uuid not null references mfin.project(id) on delete restrict,
  fiscal_year_id uuid not null references mfin.fiscal_year(id) on delete restrict,
  version int not null,
  currency_code text not null,
  status text not null default 'DRAFT',
  created_at timestamptz not null default now(), created_by uuid not null,
  updated_at timestamptz not null default now(), updated_by uuid not null,
  constraint project_budget_status_check check (status in ('DRAFT', 'ACTIVE', 'ARCHIVED')),
  constraint project_budget_version_positive check (version > 0),
  constraint project_budget_project_fiscal_year_version_key unique (project_id, fiscal_year_id, version)
);
-- Exactly one ACTIVE version per (project, fiscal year) -- declarative, matching the one-OPEN-year pattern
-- this repo already uses for fiscal_year (20261013190000's own partial unique indexes).
drop index if exists mfin.project_budget_one_active_per_year;
create unique index project_budget_one_active_per_year on mfin.project_budget (project_id, fiscal_year_id) where status = 'ACTIVE';

create table if not exists mfin.project_budget_period (
  id uuid primary key default gen_random_uuid(),
  project_budget_id uuid not null references mfin.project_budget(id) on delete cascade,
  accounting_period_id uuid references mfin.accounting_period(id) on delete restrict,
  quarter_number int,
  cost_category text not null,
  resource_type text,
  budget_hours numeric,
  budget_amount numeric not null default 0,
  created_at timestamptz not null default now(), created_by uuid not null,
  updated_at timestamptz not null default now(), updated_by uuid not null,
  constraint project_budget_period_quarter_check check (quarter_number is null or (quarter_number between 1 and 4)),
  constraint project_budget_period_exactly_one_grain check ((accounting_period_id is not null) <> (quarter_number is not null))
);

-- mfin.fn_mfin_org_of_project_budget_period(project_budget_period's own fk): project_budget_period has no
-- organization_id of its own -- reach it through project_budget_id, in the style of the existing fn_mfin_org_of_*
-- helpers (20260913100000/20260913200000), per this sprint's own Part F instruction.
create or replace function mfin.fn_mfin_org_of_project_budget(p_project_budget_id uuid)
returns bigint
language sql
stable
security definer
set search_path = mfin, pg_temp
as $$
  select pb.organization_id from mfin.project_budget pb where pb.id = p_project_budget_id;
$$;
revoke all on function mfin.fn_mfin_org_of_project_budget(uuid) from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then revoke all on function mfin.fn_mfin_org_of_project_budget(uuid) from anon; end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then grant execute on function mfin.fn_mfin_org_of_project_budget(uuid) to authenticated; end if;
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART F (for these two new tables): RESTRICTIVE active_organization_only, FOR ALL, USING/WITH CHECK of
-- organization_id = (SELECT admin.fn_caller_organization_id()) -- per this sprint's own Part F wording. mfin
-- Sprint 1 (20261013180000) deliberately named its own copy `mfin_active_organization_only`, NOT this bare name,
-- to keep its rollback independent of 20260930290000_wfo_active_organization_rls's global (schema-unscoped)
-- post-condition check. Using the SAME `mfin_active_organization_only` name here, not the bare one this sprint's
-- prompt literally says, for the identical reason -- a deliberate, documented deviation, not an oversight.
-- ═══════════════════════════════════════════════════════════════════════════════
alter table mfin.project_budget enable row level security;
drop policy if exists mfin_active_organization_only on mfin.project_budget;
create policy mfin_active_organization_only on mfin.project_budget as restrictive for all to authenticated
  using (organization_id = (select admin.fn_caller_organization_id()))
  with check (organization_id = (select admin.fn_caller_organization_id()));
revoke all on mfin.project_budget from public, anon;
grant select, insert, update, delete on mfin.project_budget to authenticated;

alter table mfin.project_budget_period enable row level security;
drop policy if exists mfin_active_organization_only on mfin.project_budget_period;
create policy mfin_active_organization_only on mfin.project_budget_period as restrictive for all to authenticated
  using (mfin.fn_mfin_org_of_project_budget(project_budget_id) = (select admin.fn_caller_organization_id()))
  with check (mfin.fn_mfin_org_of_project_budget(project_budget_id) = (select admin.fn_caller_organization_id()));
revoke all on mfin.project_budget_period from public, anon;
grant select, insert, update, delete on mfin.project_budget_period to authenticated;

-- Budget vs actual, by project / period / cost_category. Actuals from journal_entry_line's existing project_id
-- (Part E's own point: no GL account on the project table, actuals come from the ledger's project tag).
create or replace view mfin.v_project_budget_vs_actual as
select
  pb.organization_id, pb.project_id, pb.fiscal_year_id, pb.version, pbp.cost_category,
  pbp.accounting_period_id, pbp.quarter_number, pbp.budget_hours, pbp.budget_amount,
  coalesce((
    select sum(l.debit_amount - l.credit_amount)
    from mfin.journal_entry_line l join mfin.journal_entry je on je.id = l.journal_entry_id
    where l.project_id = pb.project_id and je.status_code = 'POSTED'
      and (pbp.accounting_period_id is null or je.accounting_period_id = pbp.accounting_period_id)
      and (pbp.quarter_number is null or je.accounting_period_id in (
            select ap.id from mfin.accounting_period ap
            where ap.fiscal_year_id = pb.fiscal_year_id
              and ceil(ap.period_number::numeric / 3) = pbp.quarter_number))
  ), 0) as actual_amount
from mfin.project_budget pb
join mfin.project_budget_period pbp on pbp.project_budget_id = pb.id;
revoke all on mfin.v_project_budget_vs_actual from public, anon;
grant select on mfin.v_project_budget_vs_actual to authenticated;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART L: POSTCONDITIONS
-- ═══════════════════════════════════════════════════════════════════════════════
do $$
declare v_bad text;
begin
  select string_agg(p.id::text, ', ') into v_bad from mfin.project p
  where not ((p.project_type = 'EXTERNAL' and p.customer_id is not null) or (p.project_type = 'INTERNAL' and p.customer_id is null));
  if v_bad is not null then raise exception 'Post-condition failed: project(s) % violate the type/customer rule.', v_bad; end if;

  if not exists (select 1 from pg_policies where schemaname = 'mfin' and tablename = 'project_budget'
                 and policyname = 'mfin_active_organization_only' and permissive = 'RESTRICTIVE')
     or not exists (select 1 from pg_policies where schemaname = 'mfin' and tablename = 'project_budget_period'
                    and policyname = 'mfin_active_organization_only' and permissive = 'RESTRICTIVE') then
    raise exception 'Post-condition failed: project_budget / project_budget_period missing their isolation policy.';
  end if;
  if to_regclass('mfin.v_project_budget_vs_actual') is null then
    raise exception 'Post-condition failed: the budget-vs-actual view was not created.';
  end if;
end $$;

commit;

notify pgrst, 'reload schema';
