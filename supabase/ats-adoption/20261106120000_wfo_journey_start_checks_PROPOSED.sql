-- 20261106120000 — Journey start checks on the server (DEF-04, DEF-08 / EN-05). PROPOSED, NOT APPLIED.
--
-- wfo.fn_start_employee_journey gains three refusals (errcode 23514, each with a plain message), so the Start dialog's
-- rules (commit 6967ac4) cannot be bypassed by a crafted call:
--   1. planned_start_date or effective_date earlier than the employee's hire_date;
--   2. a worker_type that contradicts the employee's employment_type:
--        employee   -> FULL_TIME only
--        contractor -> CONTRACTOR, C2C or TEMPORARY_CONTRACTOR
--        intern     -> TEMPORARY_CONTRACTOR only
--        anything else / not set -> not checked
--   3. a country_code that contradicts the country of the employee's work location (India / US), when one is set.
--
-- HOW: the live function body is read with pg_get_functiondef and ONE marked block is inserted immediately before its episode
-- calculation ("select coalesce(max(employment_episode), 0)"). Nothing else in the body changes, so this file does not depend on
-- which earlier versions were applied (08, 20261103210000). The preflight refuses on drift: the anchor must occur exactly once
-- and the block must not already be there. The function keeps its SECURITY DEFINER, search_path, privilege checks and grants
-- (CREATE OR REPLACE preserves the ACL). It already rechecks the caller's organization and privilege before this point.
-- Rollback: rollbacks/20261106120000_..._rollback.sql removes exactly the marked block.
-- Verify:   20261106120000_wfo_journey_start_checks_VERIFY.sql (read-only).
-- Test:     tests/journey_start_checks_pglite.mjs (local PGlite; not run against any live database).

begin;

do $pre$
declare v_def text; v_anchor constant text := 'select coalesce(max(employment_episode), 0)';
begin
  if to_regprocedure('wfo.fn_start_employee_journey(uuid, text, uuid, jsonb)') is null then
    raise exception 'JOURNEY_CHECKS_DRIFT: wfo.fn_start_employee_journey(uuid, text, uuid, jsonb) is missing. Nothing was changed.';
  end if;
  v_def := pg_get_functiondef('wfo.fn_start_employee_journey(uuid, text, uuid, jsonb)'::regprocedure);
  if v_def ilike '%JOURNEY_START_CHECKS%' then
    raise exception 'JOURNEY_CHECKS_ALREADY_APPLIED: the journey start checks are already in the function. Nothing was changed.';
  end if;
  if (length(v_def) - length(replace(v_def, v_anchor, ''))) / length(v_anchor) <> 1 then
    raise exception 'JOURNEY_CHECKS_DRIFT: the episode calculation anchor was not found exactly once. Nothing was changed.';
  end if;
  if v_def not ilike '%security definer%' or v_def not ilike '%fn_has_interface_privilege_in_org%' or v_def not ilike '%fn_caller_organization_id%' then
    raise exception 'JOURNEY_CHECKS_DRIFT: the live function no longer has its definer / privilege / organization checks. Nothing was changed.';
  end if;
  if to_regclass('admin.organization_location') is null or to_regclass('admin.country') is null then
    raise exception 'JOURNEY_CHECKS_DRIFT: admin.organization_location / admin.country missing. Nothing was changed.';
  end if;
end $pre$;

do $patch$
declare
  v_def text;
  v_anchor constant text := 'select coalesce(max(employment_episode), 0)';
  v_block constant text := $blk$-- JOURNEY_START_CHECKS begin (20261106120000)
  declare
    v_chk record;
    v_chk_country text;
    v_chk_worker text := upper(coalesce(p_context->>'worker_type', ''));
  begin
    select e.hire_date, lower(coalesce(e.employment_type, '')) as employment_type, e.work_location_id
      into v_chk from wfo.wfo_employee e where e.organization_id = v_org and e.employee_id = p_employee_id;
    if v_chk.hire_date is not null then
      if nullif(p_context->>'planned_start_date', '') is not null and (p_context->>'planned_start_date')::date < v_chk.hire_date then
        raise exception 'The planned date cannot be earlier than the hire date (%).', to_char(v_chk.hire_date, 'DD Mon YYYY') using errcode = '23514';
      end if;
      if nullif(p_context->>'effective_date', '') is not null and (p_context->>'effective_date')::date < v_chk.hire_date then
        raise exception 'The effective date cannot be earlier than the hire date (%).', to_char(v_chk.hire_date, 'DD Mon YYYY') using errcode = '23514';
      end if;
    end if;
    if v_chk_worker <> '' and (
         (v_chk.employment_type = 'employee'   and v_chk_worker not in ('FULL_TIME'))
      or (v_chk.employment_type = 'contractor' and v_chk_worker not in ('CONTRACTOR', 'C2C', 'TEMPORARY_CONTRACTOR'))
      or (v_chk.employment_type = 'intern'     and v_chk_worker not in ('TEMPORARY_CONTRACTOR'))) then
      raise exception 'Worker type % does not match the employee record (%).', v_chk_worker, v_chk.employment_type using errcode = '23514';
    end if;
    if v_chk.work_location_id is not null then
      select case
               when upper(coalesce(c.country_code, '')) in ('IN', 'IND', 'INDIA') or lower(coalesce(c.country_name, '')) = 'india' then 'INDIA'
               when upper(coalesce(c.country_code, '')) in ('US', 'USA') or lower(coalesce(c.country_name, '')) in ('united states', 'united states of america') then 'US'
             end
        into v_chk_country
        from admin.organization_location l join admin.country c on c.country_id = l.country_id
       where l.id = v_chk.work_location_id;
      if v_chk_country is not null and v_chk_country is distinct from upper(coalesce(p_context->>'country_code', '')) then
        raise exception 'Country % does not match the employee''s work location (%).', coalesce(p_context->>'country_code', 'none'), v_chk_country using errcode = '23514';
      end if;
    end if;
  end;
  -- JOURNEY_START_CHECKS end

  $blk$;
begin
  v_def := pg_get_functiondef('wfo.fn_start_employee_journey(uuid, text, uuid, jsonb)'::regprocedure);
  execute replace(v_def, v_anchor, v_block || v_anchor);
end $patch$;

do $post$
declare v_def text;
begin
  v_def := pg_get_functiondef('wfo.fn_start_employee_journey(uuid, text, uuid, jsonb)'::regprocedure);
  if v_def not ilike '%JOURNEY_START_CHECKS begin%' or v_def not ilike '%JOURNEY_START_CHECKS end%' then
    raise exception 'JOURNEY_CHECKS_POSTCHECK: the block is missing after the replace. Rolled back.';
  end if;
  if v_def not ilike '%security definer%' or v_def not ilike '%fn_has_interface_privilege_in_org%' then
    raise exception 'JOURNEY_CHECKS_POSTCHECK: the function lost a required clause. Rolled back.';
  end if;
  if has_function_privilege('anon', 'wfo.fn_start_employee_journey(uuid, text, uuid, jsonb)', 'EXECUTE') then
    raise exception 'JOURNEY_CHECKS_POSTCHECK: anon can execute the function. Rolled back.';
  end if;
  if not has_function_privilege('authenticated', 'wfo.fn_start_employee_journey(uuid, text, uuid, jsonb)', 'EXECUTE') then
    raise exception 'JOURNEY_CHECKS_POSTCHECK: authenticated lost EXECUTE. Rolled back.';
  end if;
end $post$;

notify pgrst, 'reload schema';
commit;
