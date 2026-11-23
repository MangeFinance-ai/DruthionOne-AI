-- Fixes a live production defect in wfo.fn_wfo_employee_personal_stamp_audit(), the shared BEFORE INSERT OR UPDATE trigger function bound
-- to wfo_employee_personal, wfo_employee_contact and wfo_employee_address (and, found while scoping this fix, also
-- wfo_employee_compensation and wfo_job_pay_band -- unaffected by the bug itself, see PART 0, but sharing the same function body).
--
-- NOT APPLIED to any database except the rehearsed, explicitly-approved run against DruthionOne on 2026-09-27. This function predates
-- every migration in this repository (20260930225000 through 300000): no local migration file defines or replaces it, and its current body
-- was captured live, verbatim, via pg_get_functiondef, before this file was written.
-- ROLLBACK: supabase/rollbacks/20260930301000_wfo_audit_trigger_null_argv_fix_rollback.sql
--
-- ============================================================================================
-- WHY THIS EXISTS
-- ============================================================================================
--   The function's UPDATE branch does `foreach v_col in array tg_argv loop ... end loop;` to refuse changing whichever columns the
--   CREATE TRIGGER statement named as immutable (e.g. employee_id). tg_argv is PL/pgSQL's array of those trigger-creation-time arguments --
--   and when a trigger is created with ZERO arguments, tg_argv is NULL, not an empty array. `FOREACH x IN ARRAY <null>` then raises
--   22004 ("FOREACH expression must not be null") on every UPDATE that trigger fires for, not just one with an actual immutable-column
--   violation.
--
--   trg_wfo_employee_personal_stamp_audit (tgnargs = 0, confirmed live) is exactly that zero-argument case. wfo.fn_update_my_profile
--   (20260930300000) inserts a bare wfo_employee_personal row on first save and immediately UPDATEs it with the submitted fields in the
--   same call -- the update hits this trigger's UPDATE branch and 22004 aborts the save. trg_wfo_employee_contact_stamp_audit and
--   trg_wfo_employee_address_stamp_audit both carry two arguments (confirmed live) and were never exposed to this; they keep working
--   exactly as before.
--
-- ============================================================================================
-- WHAT THIS FILE DOES -- and does not do
-- ============================================================================================
--   One-line change to the function body: `array tg_argv` becomes `array coalesce(tg_argv, '{}'::text[])`. An empty array makes the
--   FOREACH loop simply not execute (there is nothing to check immutability against), which is exactly what "no columns were named
--   immutable" should mean -- not an error. Every other line, and every trigger's own arguments, definition and binding, is untouched.
--
-- ============================================================================================

begin;

-- ============================================================================================
-- PART 0: PREFLIGHT
-- ============================================================================================
do $$
declare
  v_md5 text;
  v_personal_nargs int;
  v_contact_nargs int;
  v_address_nargs int;
  v_bindings int;
begin
  if to_regprocedure('wfo.fn_wfo_employee_personal_stamp_audit()') is null then
    raise exception '20260930301000: wfo.fn_wfo_employee_personal_stamp_audit() does not exist.';
  end if;

  -- Exact live predecessor body, captured via pg_get_functiondef before this file was written. Refuses to run if anything has changed it
  -- since -- this migration may replace ONLY the byte-exact body it was written against.
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_wfo_employee_personal_stamp_audit()');
  if v_md5 <> 'fd4ba03ae0cd3209884079d1b34fd63b' and v_md5 <> '9a52bafe8d7ef7118a8a895208813e88' then
    raise exception '20260930301000: wfo.fn_wfo_employee_personal_stamp_audit has changed since the captured predecessor body (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;

  -- The three named bindings must exist, bound to exactly this function, with the argument counts the bug report was based on.
  select count(*) into v_bindings
  from pg_trigger t
  where t.tgfoid = to_regprocedure('wfo.fn_wfo_employee_personal_stamp_audit()')
    and t.tgname in ('trg_wfo_employee_personal_stamp_audit', 'trg_wfo_employee_contact_stamp_audit', 'trg_wfo_employee_address_stamp_audit')
    and not t.tgisinternal;
  if v_bindings <> 3 then
    raise exception '20260930301000: expected exactly 3 of the named trigger bindings to this function, found %.', v_bindings;
  end if;
  select tgnargs into v_personal_nargs from pg_trigger where tgname = 'trg_wfo_employee_personal_stamp_audit' and tgrelid = 'wfo.wfo_employee_personal'::regclass;
  select tgnargs into v_contact_nargs from pg_trigger where tgname = 'trg_wfo_employee_contact_stamp_audit' and tgrelid = 'wfo.wfo_employee_contact'::regclass;
  select tgnargs into v_address_nargs from pg_trigger where tgname = 'trg_wfo_employee_address_stamp_audit' and tgrelid = 'wfo.wfo_employee_address'::regclass;
  if v_personal_nargs <> 0 then
    raise exception '20260930301000: trg_wfo_employee_personal_stamp_audit no longer has 0 arguments (has %); the bug this migration fixes may already be gone or the trigger has changed.', v_personal_nargs;
  end if;
  if v_contact_nargs <> 2 or v_address_nargs <> 2 then
    raise exception '20260930301000: trg_wfo_employee_contact_stamp_audit/trg_wfo_employee_address_stamp_audit argument counts have changed (contact %, address %); re-verify before proceeding.', v_contact_nargs, v_address_nargs;
  end if;
end $$;

-- ============================================================================================
-- PART A: THE FIX -- one line changed, everything else byte-identical to the captured predecessor body
-- ============================================================================================
CREATE OR REPLACE FUNCTION wfo.fn_wfo_employee_personal_stamp_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_user_id bigint := admin.fn_caller_user_id();
  v_col     text;
begin
  if tg_op = 'INSERT' then
    new.created_by := v_user_id;
    new.created_at := now();
  else
    if new.organization_id is distinct from old.organization_id then
      raise exception '%.organization_id is immutable.', tg_table_name using errcode = '23514';
    end if;
    foreach v_col in array coalesce(tg_argv, '{}'::text[]) loop
      if (to_jsonb(new) ->> v_col) is distinct from (to_jsonb(old) ->> v_col) then
        raise exception '%.% is immutable.', tg_table_name, v_col using errcode = '23514';
      end if;
    end loop;
    new.created_by := old.created_by;
    new.created_at := old.created_at;
  end if;
  new.updated_by := v_user_id;
  new.updated_at := now();
  return new;
end;
$function$;

-- ============================================================================================
-- PART B: POST-CONDITIONS
-- ============================================================================================
do $$
declare
  v_md5 text;
  v_bindings int;
begin
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_wfo_employee_personal_stamp_audit()');
  if v_md5 <> '9a52bafe8d7ef7118a8a895208813e88' then
    raise exception '20260930301000 postcondition failed: wfo.fn_wfo_employee_personal_stamp_audit body does not match the expected fixed body (md5 %).', v_md5;
  end if;

  select count(*) into v_bindings
  from pg_trigger t
  where t.tgfoid = to_regprocedure('wfo.fn_wfo_employee_personal_stamp_audit()')
    and t.tgname in ('trg_wfo_employee_personal_stamp_audit', 'trg_wfo_employee_contact_stamp_audit', 'trg_wfo_employee_address_stamp_audit')
    and not t.tgisinternal;
  if v_bindings <> 3 then
    raise exception '20260930301000 postcondition failed: expected 3 of the named trigger bindings to survive CREATE OR REPLACE, found %.', v_bindings;
  end if;

  -- CREATE OR REPLACE FUNCTION never touches an existing function's ACL. Confirmed live before this migration: neither PUBLIC nor
  -- authenticated holds EXECUTE on this function directly (a trigger function is invoked by the trigger manager, not by direct grant) --
  -- this only catches a future edit to this file that adds one by mistake.
  if has_function_privilege('public', 'wfo.fn_wfo_employee_personal_stamp_audit()', 'EXECUTE')
     or has_function_privilege('authenticated', 'wfo.fn_wfo_employee_personal_stamp_audit()', 'EXECUTE') then
    raise exception '20260930301000 postcondition failed: PUBLIC or authenticated gained direct EXECUTE on wfo.fn_wfo_employee_personal_stamp_audit; it should stay reachable only as a trigger.';
  end if;
end $$;

commit;
