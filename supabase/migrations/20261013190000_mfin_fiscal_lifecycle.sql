-- Fiscal year / accounting period lifecycle: a real status vocabulary, the one-open-year invariant, soft-close posting rules,
-- a provisioner that stops opening every generated year, and a backfill for the years/periods that already exist.
--
-- DEPENDS ON 20260930236000 (fn_mfin_close_period/fn_mfin_reopen_period/the guard triggers), 20260930230500 (the provisioner),
-- 20261013180000 (this file adds no new table, so nothing here needs its own active-org policy; period_status_event's existing
-- Sprint 1 RESTRICTIVE policy already covers every row this file inserts, period- or year-keyed, because it tests the row's own
-- organization_id column directly and that column is unchanged).
-- NOT APPLIED to any database. Rehearse on a Supabase branch first.
-- ROLLBACK: supabase/rollbacks/20261013190000_mfin_fiscal_lifecycle_rollback.sql
--
-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- ⚠️ 2026-10-14 LIVE-REHEARSAL FINDING, FIXED HERE (read before re-rehearsing)
-- ═══════════════════════════════════════════════════════════════════════════════════════════
--   The first ordering of this file (columns -> CHECK -> fiscal_year's NEW forward-only trigger -> accounting_period's
--   widened guard -> journal posting rules -> the one-OPEN unique indexes -> ... -> the backfill, last) fails outright
--   against real live data, for two independent reasons a fresh-org test fixture can never exercise (every fresh org
--   is provisioned straight into OPEN + FUTURE_OPEN and never needs the backfill at all):
--     1. mfin.fiscal_year_one_open_per_calendar is a UNIQUE index. Live has four calendars with TWO years each, BOTH
--        already OPEN (a real, pre-existing data shape, not a test artifact). Building that index before the backfill
--        has resolved the duplicate OPEN rows fails with a unique-violation and aborts the whole transaction.
--     2. Even if the index were last, fiscal_year's brand-new forward-only trigger (fn_mfin_guard_fiscal_year_status)
--        would itself reject the backfill's own OPEN -> FUTURE_OPEN step for the second year in each such calendar --
--        that is a rank DECREASE (OPEN=2, FUTURE_OPEN=1), and "forward-only" is the entire point of that trigger. The
--        backfill cannot run once that trigger is attached.
--     3. A quieter, separate blocker on the accounting_period side: the LIVE, PRE-THIS-MIGRATION fn_mfin_guard_period_status
--        (confirmed by reading it directly off the live database, not assumed from an older migration file) hard-codes
--        `if new.status_code not in ('OPEN','CLOSED') then raise exception ...` -- unconditionally, not gated by the
--        mfin.period_rpc flag the backfill sets (that flag only waives "must go through an RPC"; it does not widen the
--        allowed VALUES). The backfill's own UPDATE of accounting_period.status_code to 'FUTURE_OPEN' would be rejected
--        by this OLD trigger body unless fn_mfin_guard_period_status has ALREADY been redefined (PART D, below) to the
--        six-value vocabulary before the backfill runs. fn_mfin_guard_accounting_period() (the OTHER accounting_period
--        trigger) was read too: it only guards DELETE and date/fiscal_year_id edits on periods that already carry
--        journal entries, never status_code, so it is not a blocker and needs no change here.
--
--   THE FIX: PART D (accounting_period's guard, widened to the six-value vocabulary) now runs BEFORE the backfill, and
--   the backfill (still PART K, moved earlier) runs before PART C (fiscal_year's new trigger) and PART F (the unique
--   indexes), so neither exists yet when the backfill performs its own transitions. The backfill itself is also no
--   longer positional ("the Nth year by start_date order") -- it now picks the CURRENT year by DATE (the year whose
--   [start_date, end_date] contains today, in the calendar's organization's own timezone, exactly how
--   fn_mfin_rollover_fiscal_calendar already resolves "today"), which is correct for live data that is not guaranteed
--   to have "earliest = current", and ends with an explicit abort if any calendar does not come out with exactly one
--   OPEN year (and at most one FUTURE_OPEN). The END STATE every part produces -- which functions exist, which columns
--   and constraints exist, what the backfill's period_status_event rows look like -- is unchanged; only the ORDER of
--   operations inside this one transaction, and the backfill's year-selection rule, changed. The rollback file needs no
--   change: it restores and reverses by name and by the written audit-trail rows, never by re-deriving this ordering.
--
-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- WHAT THE PLANNING DOC GOT WRONG, CONFIRMED AGAINST THE REAL MIGRATION SOURCE (do not re-litigate; this is settled)
-- ═══════════════════════════════════════════════════════════════════════════════════════════
--   * Only OPEN and CLOSED exist today, enforced by a plpgsql trigger, not a CHECK constraint. FUTURE_OPEN / NOT_OPEN /
--     SOFT_CLOSED / LOCKED and the soft_closed_at / locked_at columns do not exist anywhere -- this migration INTRODUCES them,
--     it does not "enforce" something already built.
--   * mfin.fiscal_year has ZERO lifecycle machinery (no trigger, no guard, no RPC) -- only mfin.accounting_period does. This
--     migration gives fiscal_year its first guard trigger.
--   * mfin.fn_mfin_ensure_fiscal_years (called by the provisioner) generates exactly the current and next fiscal year, BOTH
--     'OPEN', every time it runs. There is no third-plus year for a NOT_OPEN tier under today's logic.
--   * No pg_cron extension and no scheduled Edge Function exists anywhere in this repository. "Year-end rollover is a
--     SCHEDULED JOB" is new infrastructure this migration deliberately does NOT enable: it ships the rollover as a plain
--     callable SECURITY DEFINER function, invokable manually (or by a future cron once someone decides to turn that on),
--     self-gating on whether a rollover is actually due. Enabling pg_cron on a production Supabase project is an
--     infrastructure decision for a human, not something a migration should decide on its own.
--   * mfin.fiscal_calendar has no `timezone` column. The only real IANA timezone anywhere in this schema is
--     admin.organization.time_zone ("Not yet read by any scheduling/reporting logic" per its own comment, 20260925100000).
--     The rollover function reads it through fiscal_calendar.organization_id, defaulting to UTC, rather than inventing a
--     redundant column.
--   * "CLOSED and LOCKED never return to OPEN" is applied to FISCAL_YEAR only (brand new, nothing to break). It is
--     DELIBERATELY NOT applied to mfin.accounting_period: `fn_mfin_reopen_period` is an existing, tested, documented RPC whose
--     entire purpose is CLOSED -> OPEN at the period level, with its own "Reopen period" button in FiscalPeriodsScreen.tsx and
--     its own test coverage. Enforcing a hard forward-only rule on periods would break a real, already-shipped feature to
--     satisfy a planning doc's generalization. LOCKED is still terminal for periods (nothing produces it today, so this is a
--     pure ceiling, not a behaviour change).
--   * "Show status as a badge" (coloured) is NOT done here. FiscalPeriodsScreen.tsx's own header explains, at length, why
--     status_code is rendered verbatim and uncoloured: colouring it would require deciding which values are "good", and a
--     closed period is the normal end state, not a fault. That reasoning holds just as well for the four new values. The
--     existing `renderStatusCode` already renders any string verbatim, so it needs no change at all.
--   * "Group by legal entity" in the Fiscal & Periods list is NOT done. A fiscal_calendar already belongs to exactly one
--     legal_entity_id, and the screen's own header calls the calendar -> year -> period nesting "the point" of the screen's
--     design, with a dedicated explanation of why collapsing it into three separate list pages would be worse. A legal-entity
--     grouping on top of a list that is already one calendar (= one legal entity) per row would be a layer with nothing to
--     group.
--   * No year-level Close/Soft-close/Reopen buttons are added to the UI. fiscal-periods.test.tsx has a standing test asserting
--     year-level controls are ABSENT by design ("Nothing defines it for a fiscal YEAR, so a year still gets no control"). Years
--     transition only through provisioning and the rollover function below, never through a person clicking a year row.
--
-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- WHAT THIS FILE DOES, IN THE ORDER IT NOW RUNS (see the 2026-10-14 note above for why this is not the order the letters
-- suggest -- the letters are kept as stable labels for cross-reference, not as a claim about sequence)
-- ═══════════════════════════════════════════════════════════════════════════════════════════
--   PART A  new columns: soft_closed_at / locked_at on fiscal_year and accounting_period; is_adjustment on journal_entry;
--           period_status_event grows fiscal_year_id (nullable), from_status_code, to_status_code, and accounting_period_id
--           becomes nullable with a check that exactly one of (accounting_period_id, fiscal_year_id) is set.
--   PART B  the six-value status_code CHECK on both fiscal_year and accounting_period (safe to add now: every existing row is
--           OPEN or CLOSED, both already in the new set).
--   PART D  extends mfin.fn_mfin_guard_period_status(): six-value vocabulary, the LOCKED-terminal rule, and "a period may not
--           become OPEN unless its fiscal_year is OPEN" -- without touching the existing CLOSED<->OPEN cycle (see above).
--           Runs here, BEFORE the backfill, because the backfill's own UPDATEs need the widened vocabulary already active.
--   PART K  one-time backfill: for every existing fiscal_calendar, pick the CURRENT year by DATE (contains today, in the
--           calendar's organization's own timezone) and apply OPEN to it, FUTURE_OPEN to the immediately-following
--           non-CLOSED year, NOT_OPEN to the rest, cascading to each year's accounting_period rows EXCEPT any period
--           already CLOSED/LOCKED (independently-earned facts, left alone regardless of what their year becomes). Writes
--           one period_status_event row per changed fiscal_year with reason 'lifecycle backfill', and aborts the whole
--           transaction if any calendar does not end up with exactly one OPEN year (and at most one FUTURE_OPEN). Runs
--           here, BEFORE fiscal_year has a guard trigger and BEFORE the one-OPEN unique index exists, so its own
--           transitions are never evaluated against either.
--   PART C  mfin.fn_mfin_guard_fiscal_year_status() -- fiscal_year's first guard trigger: vocabulary, forward-only transitions,
--           the RPC-stamp requirement, and the "FUTURE_OPEN must immediately follow OPEN" adjacency check. Runs here, AFTER
--           the backfill, so it never has to evaluate the backfill's own (apparently backward) OPEN -> FUTURE_OPEN step.
--   PART E  extends mfin.fn_mfin_guard_journal_period(): SOFT_CLOSED periods accept only entries with is_adjustment = true;
--           FUTURE_OPEN / NOT_OPEN / LOCKED periods refuse all posting, exactly like CLOSED already does.
--   PART F  the one-OPEN / one-FUTURE_OPEN-per-calendar invariant, as partial unique indexes (declarative, no trigger needed).
--           Runs here, AFTER the backfill, so the duplicate-OPEN rows the backfill resolves are already gone before the
--           index is built.
--   PART G  mfin.fn_mfin_soft_close_period(jsonb) -- new RPC, OPEN -> SOFT_CLOSED, same shape as fn_mfin_close_period.
--   PART H  mfin.fn_mfin_rollover_fiscal_calendar(uuid, uuid) -- new RPC: OPEN -> SOFT_CLOSED, FUTURE_OPEN -> OPEN, the next
--           NOT_OPEN year -> FUTURE_OPEN, cascading each year's periods (except any period already CLOSED/LOCKED). Self-gates
--           on whether the OPEN year's end_date has actually passed in the calendar's organization's timezone; calling it
--           early is a documented no-op, not an error, so it is safe for a human (or a future cron) to call on a schedule.
--   PART G0 fn_mfin_reopen_period also clears soft_closed_at (it only ever cleared closed_at; a period reopened from
--           SOFT_CLOSED kept a stale timestamp forever). fn_mfin_close_period now refuses to close a period that is not
--           OPEN or SOFT_CLOSED (it previously only refused an ALREADY-CLOSED one, which the wider vocabulary would have
--           let a FUTURE_OPEN/NOT_OPEN period skip straight past).
--   PART I  is_adjustment threaded through mfin.fn_mfin_write_journal (new trailing boolean parameter, default false -- the
--           opening-balance caller passes false explicitly) and mfin.fn_mfin_create_manual_journal_core (new optional
--           `isAdjustment` payload key) -- NOT the public fn_mfin_create_manual_journal wrapper 20260930239000 put in
--           front of it for idempotency; that wrapper is untouched and keeps forwarding every key, including this one.
--   PART J  rewrites mfin.fn_mfin_ensure_fiscal_years: the Nth year that EXISTS for a calendar (counting ones already there,
--           not just ones created in this call) gets OPEN (N=0), FUTURE_OPEN (N=1), or NOT_OPEN (N>=2); its periods mirror it.
--           This is the one behaviour change in the provisioner: today it always creates exactly two years, both OPEN; with
--           this change the organization-setup call site is unchanged (still asks for "through next year", i.e. two years),
--           so freshly provisioned organizations now get OPEN + FUTURE_OPEN instead of OPEN + OPEN. Calling it again with a
--           later p_through (e.g. from a "generate more years" UI action) adds NOT_OPEN years on top without disturbing the
--           two that already exist.
--   PART L  postconditions.
--
-- A8 LEDGER FUNCTION AUDIT is reported separately (not schema), per the planning doc's own structure -- see the sprint report.

begin;

-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- PART 0: PREFLIGHT
-- ═══════════════════════════════════════════════════════════════════════════════════════════
do $$
begin
  if to_regprocedure('mfin.fn_mfin_guard_period_status()') is null
     or to_regprocedure('mfin.fn_mfin_guard_journal_period()') is null
     or to_regprocedure('mfin.fn_mfin_close_period(jsonb)') is null
     or to_regprocedure('mfin.fn_mfin_reopen_period(jsonb)') is null
     or to_regprocedure('mfin.fn_mfin_period_of_org(uuid)') is null
     or to_regprocedure('mfin.fn_mfin_write_journal(bigint,uuid,date,text,text,text,text,jsonb,uuid)') is null
     or to_regprocedure('mfin.fn_mfin_create_manual_journal(jsonb,jsonb)') is null
     or to_regprocedure('mfin.fn_mfin_create_manual_journal_core(jsonb,jsonb)') is null
     or to_regprocedure('mfin.fn_mfin_ensure_fiscal_years(uuid,date,uuid)') is null
     or to_regprocedure('mfin.fn_mfin_write_org(text,text)') is null
     or to_regprocedure('mfin.fn_mfin_assert_payload_keys(jsonb,text[],text)') is null
     or to_regprocedure('mfin.fn_mfin_resolve_book(bigint,text)') is null
     or to_regprocedure('mfin.fn_mfin_batch_for(bigint,uuid,date,text,uuid)') is null
     or to_regprocedure('mfin.fn_mfin_ensure_opening_equity_account(uuid,uuid)') is null
     or to_regprocedure('mfin.fn_mfin_next_journal_number(bigint,text,date)') is null then
    raise exception '20261013190000: a function this migration extends is missing. Nothing was changed.';
  end if;
  if not exists (select 1 from pg_attribute where attrelid = 'mfin.fiscal_year'::regclass and attname = 'status_code' and not attisdropped)
     or not exists (select 1 from pg_attribute where attrelid = 'mfin.accounting_period'::regclass and attname = 'status_code' and not attisdropped)
     or not exists (select 1 from pg_attribute where attrelid = 'mfin.fiscal_year'::regclass and attname = 'fiscal_calendar_id' and not attisdropped)
     or not exists (select 1 from pg_attribute where attrelid = 'mfin.accounting_period'::regclass and attname = 'fiscal_year_id' and not attisdropped)
     or not exists (select 1 from pg_attribute where attrelid = 'mfin.fiscal_calendar'::regclass and attname = 'organization_id' and not attisdropped) then
    raise exception '20261013190000: an expected column is missing. Nothing was changed.';
  end if;
  if exists (select 1 from pg_attribute where attrelid = 'mfin.fiscal_year'::regclass and attname = 'soft_closed_at' and not attisdropped) then
    raise exception '20261013190000: fiscal_year.soft_closed_at already exists -- this migration may already be applied.';
  end if;
  raise notice '20261013190000 PREFLIGHT PASSED.';
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- PART A: NEW COLUMNS
-- ═══════════════════════════════════════════════════════════════════════════════════════════
alter table mfin.fiscal_year        add column if not exists soft_closed_at timestamptz;
alter table mfin.fiscal_year        add column if not exists locked_at      timestamptz;
alter table mfin.accounting_period  add column if not exists soft_closed_at timestamptz;
alter table mfin.accounting_period  add column if not exists locked_at      timestamptz;
alter table mfin.journal_entry      add column if not exists is_adjustment  boolean not null default false;
comment on column mfin.journal_entry.is_adjustment is
  'Set only by a manual journal explicitly flagged as an adjustment. SOFT_CLOSED periods accept posting only when this is true (fn_mfin_guard_journal_period, 20261013190000).';

alter table mfin.period_status_event alter column accounting_period_id drop not null;
alter table mfin.period_status_event add column if not exists fiscal_year_id   uuid references mfin.fiscal_year(id);
alter table mfin.period_status_event add column if not exists from_status_code text;
alter table mfin.period_status_event add column if not exists to_status_code   text;
do $$
begin
  if not exists (select 1 from pg_constraint where conrelid = 'mfin.period_status_event'::regclass and conname = 'period_status_event_exactly_one_target') then
    alter table mfin.period_status_event add constraint period_status_event_exactly_one_target
      check ((accounting_period_id is not null) <> (fiscal_year_id is not null));
  end if;
end $$;
comment on column mfin.period_status_event.fiscal_year_id is
  'Set for a YEAR-level transition (rollover, backfill); accounting_period_id is set for a PERIOD-level one. Exactly one of the two.';

-- Widen the action_code vocabulary without guessing the auto-generated constraint name.
do $$
declare v_con text;
begin
  select conname into v_con from pg_constraint
  where conrelid = 'mfin.period_status_event'::regclass and contype = 'c' and pg_get_constraintdef(oid) like '%action_code%';
  if v_con is null then
    raise exception '20261013190000: could not find the action_code CHECK constraint on mfin.period_status_event.';
  end if;
  execute format('alter table mfin.period_status_event drop constraint %I', v_con);
  alter table mfin.period_status_event add constraint period_status_event_action_code_check
    check (action_code in ('CLOSE', 'REOPEN', 'SOFT_CLOSE', 'ROLLOVER', 'BACKFILL'));
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- PART B: THE STATUS VOCABULARY, AS A REAL CONSTRAINT (not only a trigger)
-- ═══════════════════════════════════════════════════════════════════════════════════════════
alter table mfin.fiscal_year       drop constraint if exists fiscal_year_status_code_vocabulary;
alter table mfin.fiscal_year       add  constraint fiscal_year_status_code_vocabulary
  check (status_code is null or status_code in ('NOT_OPEN', 'FUTURE_OPEN', 'OPEN', 'SOFT_CLOSED', 'CLOSED', 'LOCKED'));
alter table mfin.accounting_period drop constraint if exists accounting_period_status_code_vocabulary;
alter table mfin.accounting_period add  constraint accounting_period_status_code_vocabulary
  check (status_code is null or status_code in ('NOT_OPEN', 'FUTURE_OPEN', 'OPEN', 'SOFT_CLOSED', 'CLOSED', 'LOCKED'));

-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- PART D: extend accounting_period's EXISTING guard -- vocabulary widened, LOCKED terminal, OPEN requires the year to be OPEN.
--         The existing CLOSED<->OPEN cycle through fn_mfin_close_period / fn_mfin_reopen_period is UNCHANGED (see header).
--         ⚠️ MOVED AHEAD OF PART K (the backfill): the LIVE, pre-this-migration body of this function hard-refuses any
--         status_code outside ('OPEN','CLOSED'), unconditionally -- the mfin.period_rpc flag only waives the "must go
--         through an RPC" check above it, never the vocabulary check. The backfill's own UPDATE of accounting_period rows
--         to FUTURE_OPEN/NOT_OPEN would be rejected by the OLD body; it must see THIS one.
-- ═══════════════════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_guard_period_status()
returns trigger
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_year_status text;
begin
  if new.status_code is distinct from old.status_code
     and coalesce(current_setting('mfin.period_rpc', true), '') <> 'on' then
    raise exception 'Open and close periods with Close period / Reopen period, so the change is recorded.'
      using errcode = '42501';
  end if;
  if new.status_code not in ('NOT_OPEN', 'FUTURE_OPEN', 'OPEN', 'SOFT_CLOSED', 'CLOSED', 'LOCKED') then
    raise exception 'A period cannot become %.', new.status_code using errcode = 'invalid_parameter_value';
  end if;
  if old.status_code = 'LOCKED' then
    raise exception 'Period % is locked and cannot change state again.', old.period_name using errcode = '42501';
  end if;
  -- ⚠️ SOFT_CLOSED INCLUDED HERE TOO (not only CLOSED). Soft-close restricts posting to adjustment-flagged entries by
  --    DATE RANGE (fn_mfin_guard_journal_period) -- silently widening or narrowing that range after soft-close would
  --    change which transactions are adjustment-only without anyone reopening or closing anything.
  if old.status_code in ('CLOSED', 'SOFT_CLOSED')
     and (new.start_date is distinct from old.start_date or new.end_date is distinct from old.end_date
          or new.fiscal_year_id is distinct from old.fiscal_year_id) then
    raise exception 'Period % is %. Reopen it before changing its dates.', old.period_name, lower(old.status_code) using errcode = '42501';
  end if;
  -- ⚠️ SCOPED TO old.status_code IN ('NOT_OPEN','FUTURE_OPEN') ONLY -- a period that was never legitimately open jumping
  --    straight to OPEN ahead of its year's own rollover. NOT scoped to old.status_code IN ('CLOSED','SOFT_CLOSED'): that
  --    is fn_mfin_reopen_period's whole job, and a year moves forward-only (Part C), so every period from a year that has
  --    since rolled past OPEN would otherwise become permanently unreopenable -- breaking the existing, tested Reopen
  --    feature, which this migration's header explicitly promises not to touch.
  if new.status_code = 'OPEN' and old.status_code in ('NOT_OPEN', 'FUTURE_OPEN') then
    select fy.status_code into v_year_status from mfin.fiscal_year fy where fy.id = new.fiscal_year_id;
    if v_year_status is distinct from 'OPEN' then
      raise exception 'Period % cannot be OPEN while its fiscal year is %.', new.period_name, coalesce(v_year_status, 'unknown')
        using errcode = 'invalid_parameter_value';
    end if;
  end if;
  return new;
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- PART K: ONE-TIME BACKFILL -- existing fiscal_year/accounting_period rows get resolved to the new status vocabulary.
--         ⚠️ MOVED AHEAD OF PART C (fiscal_year's brand-new forward-only trigger does not exist yet at this point in the
--         transaction, so its own OPEN -> FUTURE_OPEN step is never evaluated against a "forward-only" rule) and PART F
--         (the one-OPEN-per-calendar unique index is not built yet, so pre-existing duplicate-OPEN calendars are resolved
--         before anything tries to enforce uniqueness over them). Runs AFTER PART D, so accounting_period's guard already
--         accepts the six-value vocabulary.
--
--         Picks the CURRENT year by DATE -- the year whose [start_date, end_date] contains today, in the calendar's
--         organization's own timezone (admin.organization.time_zone via fiscal_calendar.organization_id, the same
--         resolution fn_mfin_rollover_fiscal_calendar uses, defaulting to UTC) -- NOT by position ("the earliest year is
--         the current one"), because live data is not guaranteed to have that shape and a one-time backfill should not
--         assume it. Falls back to the latest non-CLOSED year that has already started (an overdue-for-rollover
--         calendar) and then to the earliest non-CLOSED year (every live year still in the future) only if no year
--         actually contains today; a calendar with no non-CLOSED year at all is left untouched. The immediately-following
--         non-CLOSED year becomes FUTURE_OPEN; every other non-CLOSED year becomes NOT_OPEN; a CLOSED year (or LOCKED
--         period) is left exactly as it is -- an independently-earned fact, not governed by this positional/date rule.
-- ═══════════════════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_cal record; v_fy record; v_tz text; v_today date; v_current_id uuid; v_future_id uuid; v_current_start date;
  v_new_status text; v_changed int := 0; v_bad text;
begin
  perform set_config('mfin.period_rpc', 'on', true);

  for v_cal in
    select fc.id as fiscal_calendar_id, fc.organization_id
    from mfin.fiscal_calendar fc
    where exists (select 1 from mfin.fiscal_year fy where fy.fiscal_calendar_id = fc.id)
  loop
    select coalesce(o.time_zone, 'UTC') into v_tz from admin.organization o where o.organization_id = v_cal.organization_id;
    begin
      v_today := (now() at time zone coalesce(v_tz, 'UTC'))::date;
    exception when others then
      v_today := (now() at time zone 'UTC')::date;
    end;

    -- 1) the year containing today; 2) else the latest non-CLOSED year that has already started; 3) else the earliest
    --    non-CLOSED year (every one still in the future). CLOSED years are never candidates for "current".
    v_current_id := null;
    select fy.id into v_current_id from mfin.fiscal_year fy
    where fy.fiscal_calendar_id = v_cal.fiscal_calendar_id and fy.status_code <> 'CLOSED'
      and v_today between fy.start_date and fy.end_date
    order by fy.start_date limit 1;

    if v_current_id is null then
      select fy.id into v_current_id from mfin.fiscal_year fy
      where fy.fiscal_calendar_id = v_cal.fiscal_calendar_id and fy.status_code <> 'CLOSED' and fy.start_date <= v_today
      order by fy.start_date desc limit 1;
    end if;

    if v_current_id is null then
      select fy.id into v_current_id from mfin.fiscal_year fy
      where fy.fiscal_calendar_id = v_cal.fiscal_calendar_id and fy.status_code <> 'CLOSED'
      order by fy.start_date limit 1;
    end if;

    if v_current_id is null then
      continue; -- every year in this calendar is already CLOSED; nothing for this rule to decide.
    end if;

    select fy.start_date into v_current_start from mfin.fiscal_year fy where fy.id = v_current_id;
    v_future_id := null;
    select fy.id into v_future_id from mfin.fiscal_year fy
    where fy.fiscal_calendar_id = v_cal.fiscal_calendar_id and fy.status_code <> 'CLOSED'
      and fy.id <> v_current_id and fy.start_date > v_current_start
    order by fy.start_date limit 1;

    for v_fy in
      select * from mfin.fiscal_year where fiscal_calendar_id = v_cal.fiscal_calendar_id and status_code <> 'CLOSED'
    loop
      v_new_status := case when v_fy.id = v_current_id then 'OPEN'
                            when v_fy.id = v_future_id then 'FUTURE_OPEN'
                            else 'NOT_OPEN' end;
      if v_fy.status_code is distinct from v_new_status then
        update mfin.fiscal_year set status_code = v_new_status,
               opened_at = case when v_new_status = 'OPEN' and opened_at is null then now() else opened_at end
        where id = v_fy.id;
        update mfin.accounting_period set status_code = v_new_status,
               opened_at = case when v_new_status = 'OPEN' and opened_at is null then now() else opened_at end
        where fiscal_year_id = v_fy.id and status_code not in ('CLOSED', 'LOCKED');
        insert into mfin.period_status_event (organization_id, fiscal_year_id, action_code, reason, from_status_code, to_status_code, created_by)
        values (v_cal.organization_id, v_fy.id, 'BACKFILL', 'lifecycle backfill', v_fy.status_code, v_new_status, v_fy.updated_by);
        v_changed := v_changed + 1;
      end if;
    end loop;
  end loop;

  perform set_config('mfin.period_rpc', '', true);
  raise notice '20261013190000 PART K: % fiscal year(s) backfilled to the new status vocabulary.', v_changed;

  -- ⚠️ ABORT RATHER THAN LEAVE A CALENDAR IN AN UNEXPECTED SHAPE. Every calendar with at least one non-CLOSED/LOCKED year
  --    must end this block with EXACTLY ONE OPEN year and AT MOST ONE FUTURE_OPEN year -- the same invariant PART F is
  --    about to enforce declaratively. Checked here too, explicitly, so a logic error in the selection above fails this
  --    migration loudly instead of failing silently at PART F's index build three parts later.
  select string_agg(x.fiscal_calendar_id::text, ', ') into v_bad
  from (
    select fy.fiscal_calendar_id,
           count(*) filter (where fy.status_code = 'OPEN') as open_n,
           count(*) filter (where fy.status_code = 'FUTURE_OPEN') as future_n,
           count(*) filter (where fy.status_code not in ('CLOSED', 'LOCKED')) as live_n
    from mfin.fiscal_year fy
    group by fy.fiscal_calendar_id
  ) x
  where x.live_n > 0 and (x.open_n <> 1 or x.future_n > 1);
  if v_bad is not null then
    raise exception '20261013190000 PART K FAILED: calendar(s) % did not end the backfill with exactly one OPEN year (and at most one FUTURE_OPEN). Nothing was changed.', v_bad;
  end if;
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- PART C: fiscal_year's FIRST guard trigger
--         ⚠️ RUNS AFTER PART K (the backfill): this trigger's forward-only rule would otherwise reject the backfill's own
--         OPEN -> FUTURE_OPEN step for every calendar's second live year, since FUTURE_OPEN outranks lower than OPEN.
-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- Rank is the forward order. A year's status_code may only move to a STRICTLY HIGHER rank, and only through an RPC that
-- stamps mfin.period_rpc = 'on' first -- exactly the convention mfin.fn_mfin_guard_period_status() already uses, reused
-- rather than inventing a second flag.
create or replace function mfin.fn_mfin_guard_fiscal_year_status()
returns trigger
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_old_rank int; v_new_rank int;
begin
  if new.status_code is distinct from old.status_code
     and coalesce(current_setting('mfin.period_rpc', true), '') <> 'on' then
    raise exception 'Open and close fiscal years through the rollover function, so the change is recorded.'
      using errcode = '42501';
  end if;
  v_old_rank := case old.status_code when 'NOT_OPEN' then 0 when 'FUTURE_OPEN' then 1 when 'OPEN' then 2
                     when 'SOFT_CLOSED' then 3 when 'CLOSED' then 4 when 'LOCKED' then 5 else null end;
  v_new_rank := case new.status_code when 'NOT_OPEN' then 0 when 'FUTURE_OPEN' then 1 when 'OPEN' then 2
                     when 'SOFT_CLOSED' then 3 when 'CLOSED' then 4 when 'LOCKED' then 5 else null end;
  if new.status_code is distinct from old.status_code then
    if v_new_rank is null then
      raise exception 'A fiscal year cannot become %.', new.status_code using errcode = 'invalid_parameter_value';
    end if;
    if v_old_rank is not null and v_new_rank <= v_old_rank then
      raise exception 'Fiscal year % is %; it cannot move back to %. Reverse with an adjustment entry, not by reopening the year.',
        old.fiscal_year_name, old.status_code, new.status_code using errcode = '42501';
    end if;
    -- ⚠️ NOT "exists a mismatched OPEN year" (vacuously true -- and so silently no-op -- when NONE exists). Requires an
    --    OPEN year to exist for this calendar AND that it is the one immediately before new.start_date.
    if new.status_code = 'FUTURE_OPEN' and not exists (
         select 1 from mfin.fiscal_year fy where fy.fiscal_calendar_id = new.fiscal_calendar_id and fy.id <> new.id
           and fy.status_code = 'OPEN' and fy.end_date = new.start_date - 1) then
      raise exception 'Fiscal year % must immediately follow the calendar''s OPEN year to become FUTURE_OPEN.', new.fiscal_year_name
        using errcode = 'invalid_parameter_value';
    end if;
  end if;
  return new;
end $$;

drop trigger if exists trg_mfin_guard_fiscal_year_status on mfin.fiscal_year;
create trigger trg_mfin_guard_fiscal_year_status
  before update of status_code on mfin.fiscal_year
  for each row execute function mfin.fn_mfin_guard_fiscal_year_status();

-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- PART E: posting rules -- SOFT_CLOSED admits only is_adjustment; FUTURE_OPEN / NOT_OPEN / LOCKED refuse everything, like CLOSED
-- ═══════════════════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_guard_journal_period()
returns trigger
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_name text; v_code text;
begin
  select ap.period_name, ap.status_code into v_name, v_code from mfin.accounting_period ap where ap.id = new.accounting_period_id;
  if v_code in ('CLOSED', 'LOCKED', 'FUTURE_OPEN', 'NOT_OPEN') then
    raise exception 'Accounting period % is %. Post into an open period, or reopen it first.', v_name, lower(v_code)
      using errcode = 'invalid_parameter_value';
  end if;
  if v_code = 'SOFT_CLOSED' and coalesce(new.is_adjustment, false) is not true then
    raise exception 'Accounting period % is soft-closed. Only an entry flagged as an adjustment may post into it.', v_name
      using errcode = 'invalid_parameter_value';
  end if;
  -- ⚠️ SOFT_CLOSED is included here too, is_adjustment-aware, so a journal whose own accounting_period_id does not
  --    actually match the period that contains journal_date (a stale/mismatched FK) cannot slip a non-adjustment entry
  --    into a soft-closed window just because the primary check above looked at a different, still-OPEN period.
  select ap.period_name into v_name
  from mfin.accounting_book ab
  join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
  join mfin.accounting_period ap on ap.fiscal_year_id = fy.id
  where ab.id = new.accounting_book_id and ap.status = 'ACTIVE'
    and (ap.status_code in ('CLOSED', 'LOCKED', 'FUTURE_OPEN', 'NOT_OPEN')
         or (ap.status_code = 'SOFT_CLOSED' and coalesce(new.is_adjustment, false) is not true))
    and new.journal_date between ap.start_date and ap.end_date
  limit 1;
  if v_name is not null then
    raise exception 'The date % falls in % , which is closed. Post into an open period, or reopen it first.', new.journal_date, v_name
      using errcode = 'invalid_parameter_value';
  end if;
  return new;
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- PART F: at most one OPEN and one FUTURE_OPEN fiscal_year per calendar (declarative -- the natural "per book" grain, since
--         fiscal_year belongs to fiscal_calendar and a book only reaches a year THROUGH its calendar; two books sharing one
--         calendar necessarily share the same open year, which is what this enforces)
--         ⚠️ RUNS AFTER PART K (the backfill): live has calendars with two already-OPEN years today, and building this
--         index before the backfill resolves them fails with a unique-violation.
-- ═══════════════════════════════════════════════════════════════════════════════════════════
drop index if exists mfin.fiscal_year_one_open_per_calendar;
create unique index fiscal_year_one_open_per_calendar on mfin.fiscal_year (fiscal_calendar_id) where status_code = 'OPEN';
drop index if exists mfin.fiscal_year_one_future_open_per_calendar;
create unique index fiscal_year_one_future_open_per_calendar on mfin.fiscal_year (fiscal_calendar_id) where status_code = 'FUTURE_OPEN';

-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- PART G0: fn_mfin_reopen_period now also clears soft_closed_at. Unmodified since 20260930236000, it only ever cleared
--          closed_at -- a period reopened FROM SOFT_CLOSED (soft-close -> reopen is a legal path; see Part D's header note
--          on why periods keep their existing CLOSED<->OPEN cycle) kept a stale soft_closed_at timestamp forever.
-- ═══════════════════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_reopen_period(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_org bigint; v_id uuid; p record; v_reason text; v_actor uuid := auth.uid();
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['accountingPeriodId','reason'], 'The reopen request');
  v_org := mfin.fn_mfin_write_org('MFIN_ADM_PERIOD', 'UPDATE');
  v_id := nullif(p_payload->>'accountingPeriodId', '')::uuid;
  v_reason := nullif(btrim(coalesce(p_payload->>'reason', '')), '');
  if v_reason is null then
    raise exception 'Say why the period is being reopened — it is recorded.' using errcode = 'null_value_not_allowed';
  end if;
  select * into p from mfin.fn_mfin_period_of_org(v_id);
  if p.organization_id is null or p.organization_id <> v_org then
    raise exception 'That accounting period does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if p.status_code = 'OPEN' then raise exception 'Period % is already open.', p.period_name; end if;
  perform set_config('mfin.period_rpc', 'on', true);
  update mfin.accounting_period set status_code = 'OPEN', closed_at = null, soft_closed_at = null, updated_at = now(), updated_by = v_actor where id = v_id;
  perform set_config('mfin.period_rpc', '', true);
  insert into mfin.period_status_event (organization_id, accounting_period_id, action_code, reason, created_by)
  values (v_org, v_id, 'REOPEN', v_reason, v_actor);
  return jsonb_build_object('accountingPeriodId', v_id, 'periodName', p.period_name, 'statusCode', 'OPEN');
end $$;

-- ⚠️ fn_mfin_close_period previously only refused an ALREADY-closed period ("if status_code = 'CLOSED'"). With the wider
--    vocabulary, that left FUTURE_OPEN / NOT_OPEN periods closeable directly -- skipping the lifecycle entirely, and
--    permanently excluding them from the rollover cascade's own "status_code not in ('CLOSED','LOCKED')" filter once
--    their year eventually opens. Close is legal only from OPEN or SOFT_CLOSED, same as it always implicitly was.
create or replace function mfin.fn_mfin_close_period(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_org bigint; v_id uuid; p record; v_open int; v_actor uuid := auth.uid();
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['accountingPeriodId','reason'], 'The close request');
  v_org := mfin.fn_mfin_write_org('MFIN_ADM_PERIOD', 'UPDATE');
  v_id := nullif(p_payload->>'accountingPeriodId', '')::uuid;
  select * into p from mfin.fn_mfin_period_of_org(v_id);
  if p.organization_id is null or p.organization_id <> v_org then
    raise exception 'That accounting period does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if p.status_code not in ('OPEN', 'SOFT_CLOSED') then
    raise exception 'Period % is %; only an OPEN or SOFT_CLOSED period can be closed.', p.period_name, p.status_code using errcode = 'invalid_parameter_value';
  end if;
  select (select count(*) from mfin.ar_invoice i where i.accounting_book_id = any(p.book_ids) and i.status = 'ACTIVE'
            and i.status_code not in ('VOID') and i.posted_journal_entry_id is null and i.total_txn_amount <> 0
            and i.invoice_date between p.start_date and p.end_date)
       + (select count(*) from mfin.ap_invoice i where i.accounting_book_id = any(p.book_ids) and i.status = 'ACTIVE'
            and i.status_code not in ('VOID') and i.posted_journal_entry_id is null and i.total_txn_amount <> 0
            and i.invoice_date between p.start_date and p.end_date)
       + (select count(*) from mfin.receipt r where r.accounting_book_id = any(p.book_ids) and r.status = 'ACTIVE'
            and r.status_code not in ('VOID') and r.posted_journal_entry_id is null and r.receipt_date between p.start_date and p.end_date)
       + (select count(*) from mfin.payment x where x.accounting_book_id = any(p.book_ids) and x.status = 'ACTIVE'
            and x.status_code not in ('VOID') and x.posted_journal_entry_id is null and x.payment_date between p.start_date and p.end_date)
    into v_open;
  if v_open > 0 then
    raise exception 'Period % has % document(s) that have not posted. Post them (Accounting → Post pending) before closing.',
      p.period_name, v_open using errcode = 'invalid_parameter_value';
  end if;
  perform set_config('mfin.period_rpc', 'on', true);
  update mfin.accounting_period set status_code = 'CLOSED', closed_at = now(), updated_at = now(), updated_by = v_actor where id = v_id;
  perform set_config('mfin.period_rpc', '', true);
  insert into mfin.period_status_event (organization_id, accounting_period_id, action_code, reason, created_by)
  values (v_org, v_id, 'CLOSE', nullif(btrim(coalesce(p_payload->>'reason', '')), ''), v_actor);
  return jsonb_build_object('accountingPeriodId', v_id, 'periodName', p.period_name, 'statusCode', 'CLOSED');
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- PART G: soft-close -- new RPC, same shape as fn_mfin_close_period, OPEN -> SOFT_CLOSED
-- ═══════════════════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_soft_close_period(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_org bigint; v_id uuid; p record; v_actor uuid := auth.uid();
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['accountingPeriodId', 'reason'], 'The soft-close request');
  v_org := mfin.fn_mfin_write_org('MFIN_ADM_PERIOD', 'UPDATE');
  v_id := nullif(p_payload->>'accountingPeriodId', '')::uuid;
  select * into p from mfin.fn_mfin_period_of_org(v_id);
  if p.organization_id is null or p.organization_id <> v_org then
    raise exception 'That accounting period does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if p.status_code <> 'OPEN' then
    raise exception 'Period % is %; only an OPEN period can be soft-closed.', p.period_name, p.status_code using errcode = 'invalid_parameter_value';
  end if;
  perform set_config('mfin.period_rpc', 'on', true);
  update mfin.accounting_period set status_code = 'SOFT_CLOSED', soft_closed_at = now(), updated_at = now(), updated_by = v_actor where id = v_id;
  perform set_config('mfin.period_rpc', '', true);
  insert into mfin.period_status_event (organization_id, accounting_period_id, action_code, reason, from_status_code, to_status_code, created_by)
  values (v_org, v_id, 'SOFT_CLOSE', nullif(btrim(coalesce(p_payload->>'reason', '')), ''), 'OPEN', 'SOFT_CLOSED', v_actor);
  return jsonb_build_object('accountingPeriodId', v_id, 'periodName', p.period_name, 'statusCode', 'SOFT_CLOSED');
end $$;

revoke all on function mfin.fn_mfin_soft_close_period(jsonb) from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then revoke all on function mfin.fn_mfin_soft_close_period(jsonb) from anon; end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then grant execute on function mfin.fn_mfin_soft_close_period(jsonb) to authenticated; end if;
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- PART H: year-end rollover -- a plain callable function, NOT wired to pg_cron (none exists in this repo; enabling it is an
--         infrastructure decision for a human). Self-gates on whether the OPEN year's end_date has passed in the calendar's
--         organization's timezone, so calling it early, or calling it on a schedule later, are both safe.
-- ═══════════════════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_rollover_fiscal_calendar(p_fiscal_calendar_id uuid, p_actor uuid)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_tz text; v_today date; v_open record; v_future record; v_next_not_open record;
  v_rolled int := 0;
begin
  select fc.organization_id into v_org from mfin.fiscal_calendar fc where fc.id = p_fiscal_calendar_id;
  if v_org is null then raise exception 'Fiscal calendar % does not exist.', p_fiscal_calendar_id; end if;
  select coalesce(o.time_zone, 'UTC') into v_tz from admin.organization o where o.organization_id = v_org;
  begin
    v_today := (now() at time zone coalesce(v_tz, 'UTC'))::date;
  exception when others then
    v_today := (now() at time zone 'UTC')::date;
  end;

  select fy.* into v_open from mfin.fiscal_year fy where fy.fiscal_calendar_id = p_fiscal_calendar_id and fy.status_code = 'OPEN';
  if v_open.id is null or v_today <= v_open.end_date then
    return jsonb_build_object('rolled', false, 'reason', case when v_open.id is null then 'no OPEN year' else 'the OPEN year has not ended yet' end,
                              'today', v_today, 'timezone', v_tz);
  end if;

  select fy.* into v_future from mfin.fiscal_year fy where fy.fiscal_calendar_id = p_fiscal_calendar_id and fy.status_code = 'FUTURE_OPEN';
  if v_future.id is null then
    raise exception 'Fiscal calendar % has an OPEN year ending % but no FUTURE_OPEN year to roll into. Generate more years first.',
      p_fiscal_calendar_id, v_open.end_date using errcode = 'invalid_parameter_value';
  end if;

  select fy.* into v_next_not_open from mfin.fiscal_year fy
  where fy.fiscal_calendar_id = p_fiscal_calendar_id and fy.status_code = 'NOT_OPEN'
  order by fy.start_date limit 1;

  perform set_config('mfin.period_rpc', 'on', true);

  update mfin.fiscal_year set status_code = 'SOFT_CLOSED', soft_closed_at = now(), updated_at = now(), updated_by = p_actor where id = v_open.id;
  update mfin.accounting_period set status_code = 'SOFT_CLOSED', soft_closed_at = now(), updated_at = now(), updated_by = p_actor
    where fiscal_year_id = v_open.id and status_code not in ('CLOSED', 'LOCKED');

  update mfin.fiscal_year set status_code = 'OPEN', opened_at = now(), updated_at = now(), updated_by = p_actor where id = v_future.id;
  update mfin.accounting_period set status_code = 'OPEN', opened_at = now(), updated_at = now(), updated_by = p_actor
    where fiscal_year_id = v_future.id and status_code not in ('CLOSED', 'LOCKED');

  if v_next_not_open.id is not null then
    update mfin.fiscal_year set status_code = 'FUTURE_OPEN', updated_at = now(), updated_by = p_actor where id = v_next_not_open.id;
    update mfin.accounting_period set status_code = 'FUTURE_OPEN', updated_at = now(), updated_by = p_actor
      where fiscal_year_id = v_next_not_open.id and status_code not in ('CLOSED', 'LOCKED');
  end if;

  perform set_config('mfin.period_rpc', '', true);

  insert into mfin.period_status_event (organization_id, fiscal_year_id, action_code, reason, from_status_code, to_status_code, created_by)
  values
    (v_org, v_open.id, 'ROLLOVER', 'year-end rollover', 'OPEN', 'SOFT_CLOSED', p_actor),
    (v_org, v_future.id, 'ROLLOVER', 'year-end rollover', 'FUTURE_OPEN', 'OPEN', p_actor);
  if v_next_not_open.id is not null then
    insert into mfin.period_status_event (organization_id, fiscal_year_id, action_code, reason, from_status_code, to_status_code, created_by)
    values (v_org, v_next_not_open.id, 'ROLLOVER', 'year-end rollover', 'NOT_OPEN', 'FUTURE_OPEN', p_actor);
  end if;
  v_rolled := 2 + (v_next_not_open.id is not null)::int;

  return jsonb_build_object('rolled', true, 'softClosed', v_open.fiscal_year_name, 'opened', v_future.fiscal_year_name,
    'nextFutureOpen', v_next_not_open.fiscal_year_name, 'eventsWritten', v_rolled);
end $$;

revoke all on function mfin.fn_mfin_rollover_fiscal_calendar(uuid, uuid) from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then revoke all on function mfin.fn_mfin_rollover_fiscal_calendar(uuid, uuid) from anon; end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then revoke all on function mfin.fn_mfin_rollover_fiscal_calendar(uuid, uuid) from authenticated; end if;
end $$;
comment on function mfin.fn_mfin_rollover_fiscal_calendar(uuid, uuid) is
  'Manual/cron-callable year-end rollover. Not granted to authenticated: run it as postgres (Runbook) or wire it to a scheduler once that infrastructure decision is made. Self-gates on the OPEN year''s end_date in the organization''s timezone (admin.organization.time_zone), so an early or repeated call is a documented no-op, not an error.';

-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- PART I: is_adjustment, threaded through the manual-journal write path only (invoices/bills/receipts/payments never set it,
--         so they are correctly refused in a SOFT_CLOSED period -- only a flagged manual journal can post there)
-- ═══════════════════════════════════════════════════════════════════════════════════════════
drop function if exists mfin.fn_mfin_write_journal(bigint, uuid, date, text, text, text, text, jsonb, uuid);

create function mfin.fn_mfin_write_journal(
  p_org bigint, p_book uuid, p_date date, p_number text, p_module text, p_source_type text,
  p_description text, p_lines jsonb, p_actor uuid, p_is_adjustment boolean default false)
returns uuid
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_je uuid := gen_random_uuid(); v_period uuid; v_batch uuid; v_ccy text; v_dr numeric; v_cr numeric;
begin
  select coalesce(sum((x->>'dr')::numeric), 0), coalesce(sum((x->>'cr')::numeric), 0) into v_dr, v_cr
  from jsonb_array_elements(p_lines) x;
  if v_dr <> v_cr or v_dr = 0 then
    raise exception 'Internal: journal % does not balance (Dr % / Cr %).', p_number, v_dr, v_cr;
  end if;
  v_period := mfin.fn_mfin_period_for_date(p_book, p_date);
  v_batch := mfin.fn_mfin_batch_for(p_org, p_book, p_date, p_module, p_actor);
  select ab.functional_currency_code into v_ccy from mfin.accounting_book ab where ab.id = p_book;
  insert into mfin.journal_entry (id, organization_id, accounting_book_id, accounting_period_id, posting_batch_id,
                                  journal_number, journal_date, source_module_code, source_document_type, source_document_id,
                                  description, transaction_currency_code, functional_currency_code, exchange_rate,
                                  status_code, posted_at, is_adjustment, status, created_by, updated_by)
  values (v_je, p_org, p_book, v_period, v_batch, p_number, p_date, p_module, p_source_type, v_je,
          p_description, v_ccy, v_ccy, 1, 'POSTED', now(), coalesce(p_is_adjustment, false), 'ACTIVE', p_actor, p_actor);
  insert into mfin.journal_entry_line (journal_entry_id, line_number, account_id, description, debit_amount, credit_amount,
                                       customer_id, vendor_id, project_id, status, created_by, updated_by)
  select v_je, x.n, (x.v->>'a')::uuid, coalesce(nullif(x.v->>'d', ''), p_description),
         (x.v->>'dr')::numeric, (x.v->>'cr')::numeric, nullif(x.v->>'c', '')::uuid, nullif(x.v->>'v', '')::uuid,
         nullif(x.v->>'p', '')::uuid, 'ACTIVE', p_actor, p_actor
  from jsonb_array_elements(p_lines) with ordinality as x(v, n);
  return v_je;
end $$;

revoke all on function mfin.fn_mfin_write_journal(bigint, uuid, date, text, text, text, text, jsonb, uuid, boolean) from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then revoke all on function mfin.fn_mfin_write_journal(bigint, uuid, date, text, text, text, text, jsonb, uuid, boolean) from anon; end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then revoke all on function mfin.fn_mfin_write_journal(bigint, uuid, date, text, text, text, text, jsonb, uuid, boolean) from authenticated; end if;
end $$;

-- Opening balances are never adjustments -- pass p_is_adjustment explicitly so the call is unambiguous to a reader.
create or replace function mfin.fn_mfin_post_opening_balances(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_actor uuid := auth.uid(); v_le uuid; v_book uuid; v_date date; v_ob uuid;
  v_line jsonb; v_out jsonb := '[]'::jsonb; v_sum_dr numeric := 0; v_sum_cr numeric := 0; v_number text; v_je uuid; v_ob_net numeric;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['bookCode', 'asOfDate', 'lines'], 'The opening balance request');
  v_org := mfin.fn_mfin_write_org('MFIN_ADM_PERIOD', 'CREATE');
  v_book := mfin.fn_mfin_resolve_book(v_org, p_payload->>'bookCode');
  if v_book is null then raise exception 'This organization has no accounting book. Run MFIN setup first.'; end if;
  select ab.legal_entity_id into v_le from mfin.accounting_book ab where ab.id = v_book;
  v_date := coalesce(nullif(p_payload->>'asOfDate', '')::date, current_date);
  for v_line in select * from jsonb_array_elements(coalesce(p_payload->'lines', '[]'::jsonb)) loop
    v_sum_dr := v_sum_dr + coalesce((v_line->>'dr')::numeric, 0);
    v_sum_cr := v_sum_cr + coalesce((v_line->>'cr')::numeric, 0);
    v_out := v_out || jsonb_build_array(v_line);
  end loop;
  v_ob := mfin.fn_mfin_ensure_opening_equity_account(v_le, v_actor);
  if v_sum_dr <> v_sum_cr then
    v_out := v_out || jsonb_build_array(jsonb_build_object('a', v_ob, 'd', 'Opening balance equity',
               'dr', greatest(v_sum_cr - v_sum_dr, 0), 'cr', greatest(v_sum_dr - v_sum_cr, 0)));
  end if;
  v_number := mfin.fn_mfin_next_journal_number(v_org, 'OB', v_date);
  v_je := mfin.fn_mfin_write_journal(v_org, v_book, v_date, v_number, 'GL', 'OPENING_BALANCE',
                                     'Opening balances as of ' || to_char(v_date, 'YYYY-MM-DD'), v_out, v_actor, false);
  select coalesce(sum(l.credit_amount - l.debit_amount), 0) into v_ob_net
  from mfin.journal_entry_line l join mfin.journal_entry je on je.id = l.journal_entry_id
  where je.accounting_book_id = v_book and l.account_id = v_ob;
  return jsonb_build_object('journalEntryId', v_je, 'journalNumber', v_number, 'asOfDate', v_date, 'openingEquityNet', v_ob_net);
end $$;

-- ⚠️ TARGETS fn_mfin_create_manual_journal_core, NOT fn_mfin_create_manual_journal. 20260930239000 split the latter into a
--    thin idempotency wrapper (fn_mfin_create_manual_journal, which strips requestId and calls fn_mfin_request_claim /
--    fn_mfin_request_complete around the real work) and renamed the real work to _core. Redefining the wrapper's name here
--    would silently delete manual journals' retry-safety and break every call from ManualJournalModal.tsx, which always
--    sends a requestId. The wrapper itself is untouched -- it already forwards every OTHER key (including the new
--    isAdjustment below) straight through to _core, so nothing about it needs to change.
create or replace function mfin.fn_mfin_create_manual_journal_core(p_header jsonb, p_lines jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_actor uuid := auth.uid(); v_date date; v_desc text; v_book uuid; v_le uuid; v_chart uuid;
  v_line jsonb; v_n int := 0; v_acct record; v_dr numeric; v_cr numeric; v_out jsonb := '[]'::jsonb;
  v_proj uuid; v_cust uuid; v_vend uuid; v_number text; v_je uuid; v_sum_dr numeric := 0; v_sum_cr numeric := 0; v_adj boolean;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_header, array['journalDate', 'description', 'bookCode', 'isAdjustment'], 'The journal');
  v_org := mfin.fn_mfin_write_org('MFIN_ACC_JOURNAL', 'CREATE');
  v_date := coalesce(nullif(p_header->>'journalDate', '')::date, current_date);
  v_desc := nullif(btrim(coalesce(p_header->>'description', '')), '');
  if v_desc is null then raise exception 'A journal needs a description.' using errcode = 'null_value_not_allowed'; end if;
  v_adj := coalesce((p_header->>'isAdjustment')::boolean, false);
  v_book := mfin.fn_mfin_resolve_book(v_org, p_header->>'bookCode');
  if v_book is null then raise exception 'This organization has no accounting book. Run MFIN setup first.'; end if;
  select ab.legal_entity_id into v_le from mfin.accounting_book ab where ab.id = v_book;
  select c.id into v_chart from mfin.chart_of_accounts c where c.legal_entity_id = v_le and c.status = 'ACTIVE' order by c.created_at limit 1;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) < 2 then
    raise exception 'A journal needs at least two lines.' using errcode = 'invalid_parameter_value';
  end if;

  for v_line in select * from jsonb_array_elements(p_lines) loop
    perform mfin.fn_mfin_assert_payload_keys(v_line, array['accountCode', 'debit', 'credit', 'description', 'projectCode', 'customerCode', 'vendorCode'], 'A journal line');
    v_n := v_n + 1;
    select a.* into v_acct from mfin.account a
    where a.chart_of_accounts_id = v_chart and upper(a.account_code) = upper(btrim(coalesce(v_line->>'accountCode', '')));
    if v_acct.id is null then raise exception 'Line %: unknown account %.', v_n, v_line->>'accountCode' using errcode = 'foreign_key_violation'; end if;
    if v_acct.status <> 'ACTIVE' or not v_acct.allow_posting then
      raise exception 'Line %: account % does not accept postings.', v_n, v_acct.account_code using errcode = 'invalid_parameter_value';
    end if;
    if not v_acct.allow_manual_posting or v_acct.control_account then
      raise exception 'Line %: account % is a control account; it moves only through invoices, bills, receipts and payments.',
        v_n, v_acct.account_code using errcode = 'invalid_parameter_value';
    end if;
    begin
      v_dr := coalesce(nullif(btrim(coalesce(v_line->>'debit', '')), '')::numeric, 0);
      v_cr := coalesce(nullif(btrim(coalesce(v_line->>'credit', '')), '')::numeric, 0);
    exception when others then
      raise exception 'Line %: debit and credit must be numbers.', v_n using errcode = 'invalid_parameter_value';
    end;
    if v_dr < 0 or v_cr < 0 or (v_dr = 0) = (v_cr = 0) then
      raise exception 'Line %: enter a debit or a credit — one, positive.', v_n using errcode = 'invalid_parameter_value';
    end if;
    v_proj := null; v_cust := null; v_vend := null;
    if nullif(v_line->>'projectCode', '') is not null then
      select id into v_proj from mfin.project where organization_id = v_org and upper(project_code) = upper(v_line->>'projectCode');
      if v_proj is null then raise exception 'Line %: unknown project %.', v_n, v_line->>'projectCode' using errcode = 'foreign_key_violation'; end if;
    end if;
    if nullif(v_line->>'customerCode', '') is not null then
      select id into v_cust from mfin.customer where organization_id = v_org and upper(customer_code) = upper(v_line->>'customerCode');
      if v_cust is null then raise exception 'Line %: unknown customer %.', v_n, v_line->>'customerCode' using errcode = 'foreign_key_violation'; end if;
    end if;
    if nullif(v_line->>'vendorCode', '') is not null then
      select id into v_vend from mfin.vendor where organization_id = v_org and upper(vendor_code) = upper(v_line->>'vendorCode');
      if v_vend is null then raise exception 'Line %: unknown vendor %.', v_n, v_line->>'vendorCode' using errcode = 'foreign_key_violation'; end if;
    end if;
    if v_acct.project_required and v_proj is null then raise exception 'Line %: account % needs a project.', v_n, v_acct.account_code; end if;
    if v_acct.customer_required and v_cust is null then raise exception 'Line %: account % needs a customer.', v_n, v_acct.account_code; end if;
    if v_acct.vendor_required and v_vend is null then raise exception 'Line %: account % needs a vendor.', v_n, v_acct.account_code; end if;
    v_sum_dr := v_sum_dr + v_dr; v_sum_cr := v_sum_cr + v_cr;
    v_out := v_out || jsonb_build_array(jsonb_build_object('a', v_acct.id, 'd', nullif(btrim(coalesce(v_line->>'description', '')), ''),
               'dr', v_dr, 'cr', v_cr, 'c', v_cust, 'v', v_vend, 'p', v_proj));
  end loop;
  if v_sum_dr <> v_sum_cr then
    raise exception 'The journal does not balance: debits % and credits %.', v_sum_dr, v_sum_cr using errcode = 'invalid_parameter_value';
  end if;
  v_number := mfin.fn_mfin_next_journal_number(v_org, 'MJ', v_date);
  v_je := mfin.fn_mfin_write_journal(v_org, v_book, v_date, v_number, 'GL', 'MANUAL_JOURNAL', v_desc, v_out, v_actor, v_adj);
  return jsonb_build_object('journalEntryId', v_je, 'journalNumber', v_number, 'total', v_sum_dr, 'isAdjustment', v_adj);
end $$;
revoke all on function mfin.fn_mfin_create_manual_journal_core(jsonb, jsonb) from public, anon, authenticated;

-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- PART J: the provisioner's year generator -- positional status by existing-year count, not a hardcoded 'OPEN'
-- ═══════════════════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_ensure_fiscal_years(p_legal_entity_id uuid, p_through date, p_actor uuid)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_cal uuid; v_month int; v_day int;
  v_date date; v_start date; v_end date; v_fy uuid; v_name text; v_status text;
  v_years int := 0; v_periods int := 0; v_seq int := 0; v_i int; v_existing int;
begin
  select le.organization_id into v_org from mfin.legal_entity le where le.id = p_legal_entity_id;
  if v_org is null then raise exception 'Legal entity % does not exist.', p_legal_entity_id; end if;

  select fc.id, fc.year_start_month, fc.year_start_day into v_cal, v_month, v_day
  from mfin.fiscal_calendar fc
  where fc.legal_entity_id = p_legal_entity_id and fc.status = 'ACTIVE'
  order by fc.created_at, fc.id limit 1;
  if v_cal is null then
    raise exception 'Legal entity % has no active fiscal calendar.', p_legal_entity_id;
  end if;
  v_month := greatest(1, least(12, coalesce(v_month, 1)));
  v_day   := greatest(1, least(28, coalesce(v_day, 1)));

  -- How many years this calendar already has (OPEN/FUTURE_OPEN/NOT_OPEN/SOFT_CLOSED/CLOSED/LOCKED, any status): a newly
  -- inserted year's position among ALL of them (existing first, this call's inserts after, in start_date order, which this
  -- loop already walks forward in) decides OPEN (0th) / FUTURE_OPEN (1st) / NOT_OPEN (2nd+). Re-running this with a later
  -- p_through therefore only ever ADDS NOT_OPEN years; it never revisits a year that already has a status.
  select count(*) into v_existing from mfin.fiscal_year where fiscal_calendar_id = v_cal;

  v_date := current_date;
  perform set_config('mfin.period_rpc', 'on', true);
  while v_date <= greatest(p_through, current_date) loop
    v_start := make_date(extract(year from v_date)::int, v_month, v_day);
    if v_start > v_date then v_start := (v_start - interval '1 year')::date; end if;
    v_end := (v_start + interval '1 year' - interval '1 day')::date;

    select fy.id into v_fy from mfin.fiscal_year fy
    where fy.fiscal_calendar_id = v_cal and fy.start_date <= v_date and fy.end_date >= v_date
    order by fy.start_date limit 1;

    if v_fy is null and not exists (
         select 1 from mfin.fiscal_year fy
         where fy.fiscal_calendar_id = v_cal and fy.start_date <= v_end and fy.end_date >= v_start) then
      v_name := case when v_month = 1 and v_day = 1 then 'FY' || to_char(v_start, 'YYYY')
                     else 'FY' || to_char(v_start, 'YYYY') || '-' || to_char(v_end, 'YY') end;
      v_status := case v_existing when 0 then 'OPEN' when 1 then 'FUTURE_OPEN' else 'NOT_OPEN' end;
      insert into mfin.fiscal_year (fiscal_calendar_id, fiscal_year_name, start_date, end_date, status_code, opened_at,
                                    status, created_by, updated_by)
      values (v_cal, v_name, v_start, v_end, v_status, case when v_status = 'OPEN' then now() else null end, 'ACTIVE', p_actor, p_actor)
      returning id into v_fy;
      v_years := v_years + 1;
      v_existing := v_existing + 1;
    end if;

    if v_fy is not null then
      select fy.status_code into v_status from mfin.fiscal_year fy where fy.id = v_fy;
      for v_i in 1..12 loop
        if not exists (select 1 from mfin.accounting_period ap where ap.fiscal_year_id = v_fy and ap.period_number = v_i) then
          insert into mfin.accounting_period (fiscal_year_id, period_number, period_name, start_date, end_date,
                                              status_code, opened_at, status, created_by, updated_by)
          select v_fy, v_i, to_char(fy.start_date + make_interval(months => v_i - 1), 'Mon YYYY'),
                 (fy.start_date + make_interval(months => v_i - 1))::date,
                 least(fy.end_date, (fy.start_date + make_interval(months => v_i) - interval '1 day')::date),
                 v_status, case when v_status = 'OPEN' then now() else null end, 'ACTIVE', p_actor, p_actor
          from mfin.fiscal_year fy
          where fy.id = v_fy and (fy.start_date + make_interval(months => v_i - 1))::date <= fy.end_date;
          if found then v_periods := v_periods + 1; end if;
        end if;
      end loop;

      with inserted as (
        insert into mfin.document_sequence (organization_id, legal_entity_id, document_type_code, fiscal_year_id,
                                            prefix, next_number, padding_length, reset_frequency, status,
                                            created_by, updated_by)
        select v_org, p_legal_entity_id, s.document_type_code, v_fy, rtrim(s.prefix, '-'), 1, 6, 'YEARLY', 'ACTIVE',
               p_actor, p_actor
        from mfin.fn_mfin_oob_document_type_spec() s
        where not exists (select 1 from mfin.document_sequence ds
                          where ds.organization_id = v_org and ds.legal_entity_id = p_legal_entity_id
                            and ds.document_type_code = s.document_type_code and ds.fiscal_year_id = v_fy)
        returning 1)
      select v_seq + count(*) into v_seq from inserted;
    end if;

    v_date := (v_start + interval '1 year')::date;
    v_fy := null;
  end loop;
  perform set_config('mfin.period_rpc', '', true);

  return jsonb_build_object('fiscal_years_created', v_years, 'periods_created', v_periods,
                            'document_sequences_created', v_seq);
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- PART L: POST-CONDITIONS
-- ═══════════════════════════════════════════════════════════════════════════════════════════
do $$
declare v_bad text;
begin
  select string_agg(fiscal_calendar_id::text, ', ') into v_bad
  from mfin.fiscal_year group by fiscal_calendar_id having count(*) filter (where status_code = 'OPEN') > 1;
  if v_bad is not null then raise exception 'Post-condition failed: more than one OPEN fiscal_year for calendar(s) %.', v_bad; end if;

  select string_agg(ap.id::text, ', ') into v_bad
  from mfin.accounting_period ap join mfin.fiscal_year fy on fy.id = ap.fiscal_year_id
  where ap.status_code = 'OPEN' and fy.status_code <> 'OPEN';
  if v_bad is not null then raise exception 'Post-condition failed: period(s) % are OPEN while their fiscal year is not.', v_bad; end if;

  if to_regprocedure('mfin.fn_mfin_soft_close_period(jsonb)') is null
     or to_regprocedure('mfin.fn_mfin_rollover_fiscal_calendar(uuid,uuid)') is null
     or to_regprocedure('mfin.fn_mfin_write_journal(bigint,uuid,date,text,text,text,text,jsonb,uuid,boolean)') is null
     or to_regprocedure('mfin.fn_mfin_create_manual_journal_core(jsonb,jsonb)') is null then
    raise exception 'Post-condition failed: a function this migration adds did not end up defined.';
  end if;

  -- The idempotency wrapper (20260930239000) must still be the one that strips requestId and calls the (now
  -- is_adjustment-aware) _core -- not a body this migration accidentally replaced it with.
  if (select prosrc from pg_proc where oid = 'mfin.fn_mfin_create_manual_journal(jsonb,jsonb)'::regprocedure) not like '%fn_mfin_create_manual_journal_core%' then
    raise exception 'Post-condition failed: mfin.fn_mfin_create_manual_journal is no longer the idempotency wrapper around _core.';
  end if;
end $$;

commit;
