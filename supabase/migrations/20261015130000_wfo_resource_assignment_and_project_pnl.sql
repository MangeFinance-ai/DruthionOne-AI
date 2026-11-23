-- MFin/WFO Sprint 4, Part D + E: resource assignment allocation cap, and a project P&L view.
-- Independent of Parts A-C -- cost_rate/bill_rate and the allocation-cap trigger apply to wfo_employee_project
-- regardless of which table its project_id FK currently targets; the P&L view reads journal_entry_line, which
-- already carries project_id today (confirmed directly; Part E's own premise -- "mostly already true" -- holds).
-- NOT APPLIED to any database.
-- ROLLBACK: supabase/rollbacks/20261014130000_wfo_resource_assignment_and_project_pnl_rollback.sql
-- TEST: supabase/tests/wfo_resource_assignment_project_pnl_20261014130000_test.sql

begin;

do $$
begin
  if to_regclass('wfo.wfo_employee_project') is null or to_regclass('mfin.journal_entry_line') is null
     or to_regclass('mfin.account') is null then
    raise exception '20261014130000: a table this migration depends on is missing. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee_project' and column_name = 'allocation_percent') then
    raise exception '20261014130000: wfo.wfo_employee_project.allocation_percent is missing -- confirmed present as of 2026-10-14; re-check before applying.';
  end if;
  raise notice '20261014130000 PREFLIGHT PASSED.';
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART D: wfo_employee_project already carries project reference, employee reference, assignment_role,
-- allocation_percent, start_date, end_date, status (confirmed directly against live). Adding only what's missing:
-- cost_rate, bill_rate, and an explicit override flag for the allocation cap below.
-- ═══════════════════════════════════════════════════════════════════════════════
alter table wfo.wfo_employee_project add column if not exists cost_rate numeric;
alter table wfo.wfo_employee_project add column if not exists bill_rate numeric;
alter table wfo.wfo_employee_project add column if not exists allocation_override boolean not null default false;
comment on column wfo.wfo_employee_project.allocation_override is
  'Explicit override (20261014130000): when true, this assignment is allowed to push the employee''s total allocation_percent across overlapping active assignments above 100.';

-- An employee's total allocation_percent across overlapping ACTIVE assignments may not exceed 100, unless the
-- NEW/changed row is itself flagged allocation_override.
create or replace function wfo.fn_wfo_guard_employee_allocation()
returns trigger
language plpgsql
security definer
set search_path = wfo, pg_temp
as $$
declare v_total numeric;
begin
  if new.status <> 'active' or new.allocation_override then return new; end if;
  select coalesce(sum(ep.allocation_percent), 0) into v_total
  from wfo.wfo_employee_project ep
  where ep.organization_id = new.organization_id and ep.employee_id = new.employee_id
    and ep.status = 'active' and ep.employee_project_id <> new.employee_project_id
    and ep.start_date <= coalesce(new.end_date, 'infinity'::date)
    and coalesce(ep.end_date, 'infinity'::date) >= new.start_date;
  if v_total + new.allocation_percent > 100 then
    raise exception 'Employee''s total allocation would be %% across overlapping active assignments (max 100 without allocation_override).', v_total + new.allocation_percent
      using errcode = '23514';
  end if;
  return new;
end $$;
drop trigger if exists trg_wfo_guard_employee_allocation on wfo.wfo_employee_project;
create trigger trg_wfo_guard_employee_allocation
  before insert or update of allocation_percent, start_date, end_date, status, allocation_override on wfo.wfo_employee_project
  for each row execute function wfo.fn_wfo_guard_employee_allocation();

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART E: project P&L, grouped by account class, from journal_entry_line (already carries project_id).
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace view mfin.v_project_pnl as
select
  je.organization_id, l.project_id, je.accounting_book_id, je.accounting_period_id,
  mfin.fn_mfin_account_class(a.account_type_code) as account_class, a.id as account_id, a.account_code, a.account_name,
  sum(l.credit_amount - l.debit_amount) as net_amount
from mfin.journal_entry_line l
join mfin.journal_entry je on je.id = l.journal_entry_id and je.status_code = 'POSTED'
join mfin.account a on a.id = l.account_id
where l.project_id is not null and l.status = 'ACTIVE'
group by je.organization_id, l.project_id, je.accounting_book_id, je.accounting_period_id,
         mfin.fn_mfin_account_class(a.account_type_code), a.id, a.account_code, a.account_name;
revoke all on mfin.v_project_pnl from public, anon;
grant select on mfin.v_project_pnl to authenticated;
comment on view mfin.v_project_pnl is
  'Project P&L by account class (REVENUE/COST/EXPENSE/...), from posted journal_entry_line rows carrying a project_id. No GL account lives on mfin.project itself -- 20261014130000, Part E.';

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART L: POSTCONDITIONS
-- ═══════════════════════════════════════════════════════════════════════════════
do $$
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee_project' and column_name = 'cost_rate')
     or not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee_project' and column_name = 'bill_rate') then
    raise exception 'Post-condition failed: cost_rate/bill_rate missing on wfo_employee_project.';
  end if;
  if to_regclass('mfin.v_project_pnl') is null then
    raise exception 'Post-condition failed: mfin.v_project_pnl was not created.';
  end if;
end $$;

commit;

notify pgrst, 'reload schema';
