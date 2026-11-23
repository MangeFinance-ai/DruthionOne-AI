-- PROPOSED -- NOT APPLIED. Documents payroll prerequisite objects confirmed live by direct
-- query (not assumed) against the Supabase SQL Editor, 2026-10-20:
--
--   select privilege_id, privilege_code, privilege_name, status from admin.privilege order by privilege_id;
--     -> rows 11 (PUBLISH) and 12 (DOWNLOAD) present, status = true.
--   select * from admin.application_module where module_code = 'MFIN_PAYROLL';
--     -> module_id 26, application_id 4, status = true.
--   select table_name from information_schema.tables where table_schema = 'wfo'
--     and (table_name like 'wfo_payroll%' or table_name like 'wfo_payslip%');
--     -> wfo_payroll_component_config, wfo_payroll_run, wfo_payslip, wfo_payslip_deduction,
--        wfo_payslip_earning all present.
--   select tgname from pg_trigger where tgname in ('trg_lock_payslip_earning','trg_lock_payslip_deduction');
--     -> both present.
--
-- ⚠️ THIS FILE DOES NOT RE-CREATE THE LOCK FUNCTION OR ITS TRIGGERS. The live query only confirmed
--    wfo.check_payslip_lock() exists BY NAME (routine_type = FUNCTION) and that both triggers exist
--    BY NAME — neither query read the function's actual body. Writing a guessed
--    `CREATE OR REPLACE FUNCTION wfo.check_payslip_lock()` here would SILENTLY OVERWRITE whatever
--    is really live with this file's guess the moment it is applied, if the two bodies differ at
--    all — the exact failure mode a documenting migration exists to avoid, not cause. This file
--    only asserts the three objects exist; it never defines them. Before Stage 2 relies on this
--    function's exact behavior (which statuses it blocks, what it does on DELETE), read it back
--    live and confirm it matches intent:
--      select pg_get_functiondef('wfo.check_payslip_lock()'::regprocedure);
--
-- Lives outside supabase/migrations/ on purpose so nothing auto-applies it. On approval it is
-- promoted to a timestamped migration with its rollback in supabase/ats-adoption/rollbacks/ and an
-- identical copy in supabase/migrations/, per docs/wfo-specs/WFO-RULES.md.

begin;

do $preflight$
begin
  if not exists (select 1 from admin.privilege where privilege_id = 11 and privilege_code = 'PUBLISH' and status = true) then
    raise exception 'privilege_id 11 (PUBLISH) is not in the expected live state. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.privilege where privilege_id = 12 and privilege_code = 'DOWNLOAD' and status = true) then
    raise exception 'privilege_id 12 (DOWNLOAD) is not in the expected live state. Nothing was changed.';
  end if;
  if not exists (
    select 1 from admin.application_module
    where module_id = 26 and module_code = 'MFIN_PAYROLL' and application_id = 4 and status = true
  ) then
    raise exception 'module_id 26 (MFIN_PAYROLL, application_id 4) is not in the expected live state. Nothing was changed.';
  end if;
  if (
    select count(*) from information_schema.tables
    where table_schema = 'wfo'
      and table_name in ('wfo_payroll_component_config', 'wfo_payroll_run', 'wfo_payslip',
                          'wfo_payslip_deduction', 'wfo_payslip_earning')
  ) <> 5 then
    raise exception 'One or more of the five payroll tables is missing from the wfo schema. Nothing was changed.';
  end if;
  if not exists (
    select 1 from information_schema.routines
    where routine_schema = 'wfo' and routine_name = 'check_payslip_lock' and routine_type = 'FUNCTION'
  ) then
    raise exception 'wfo.check_payslip_lock() does not exist. Nothing was changed.';
  end if;
  if (
    select count(*) from pg_trigger
    where tgname in ('trg_lock_payslip_earning', 'trg_lock_payslip_deduction')
  ) <> 2 then
    raise exception 'One or both payslip-lock triggers are missing. Nothing was changed.';
  end if;
end $preflight$;

-- No DDL. This file is a record, not a change -- see the header for why the function and
-- triggers are asserted here, never redefined.

do $postcheck$
begin
  raise notice 'Confirmed live: privilege 11/12 (PUBLISH/DOWNLOAD), module 26 (MFIN_PAYROLL), the five payroll tables, wfo.check_payslip_lock() and both payslip-lock triggers.';
end $postcheck$;

commit;

-- ── Read-only verify script (run any time) ─────────────────────────────────────
-- select privilege_id, privilege_code from admin.privilege where privilege_id in (11, 12);
-- select module_id, module_code, application_id from admin.application_module where module_id = 26;
-- select pg_get_functiondef('wfo.check_payslip_lock()'::regprocedure);
-- select tgname, tgrelid::regclass from pg_trigger
--   where tgname in ('trg_lock_payslip_earning', 'trg_lock_payslip_deduction');
