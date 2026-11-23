-- 20261103210000 — One open journey per person and type, and cancel the duplicates it let through.
--
-- Problem: fn_start_employee_journey gives every new ONBOARDING the next employment_episode (max + 1). The unique
-- index wfo_employee_process_one_open is keyed on (organization_id, employee_id, employment_episode, journey_type),
-- so a second start for someone who is still being onboarded just lands in a new episode and is never refused.
-- On 2026-11-03 Arjun Reddy (8a26b545-…) got four ACTIVE onboardings, episodes 1–4, because the board could not read
-- journeys back (fixed in 20261103190000) and each retry started a new one.
--
-- Fix, part 1: fn_start_employee_journey refuses to start a journey while the same person already has one of the
-- same type open (NOT_STARTED / ACTIVE / PAUSED), in any episode. Applied by inserting one guard into the live
-- function body ahead of the episode calculation; the rest of the body is untouched. A replay of the same
-- client_request_id still returns the existing journey (that check runs earlier and is unchanged).
--
-- Fix, part 2: the three earlier duplicates for Arjun are set to CANCELLED, and their still-open tasks to cancelled.
-- The newest journey (9adddacf-…, episode 4, contractor, start 2026-11-04) is kept. Nothing is deleted.
-- Rollback: rollbacks/20261103210000_..._rollback.sql.

begin;

-- ── Preflight ─────────────────────────────────────────────────────────────────────────────────
do $pre$
declare v_def text;
begin
  v_def := pg_get_functiondef('wfo.fn_start_employee_journey(uuid, text, uuid, jsonb)'::regprocedure);
  if v_def ilike '%already has an open%' then
    raise notice 'Guard already present; part 1 will be skipped.';
  elsif (length(v_def) - length(replace(v_def, 'select coalesce(max(employment_episode), 0)', ''))) / length('select coalesce(max(employment_episode), 0)') <> 1 then
    raise exception 'fn_start_employee_journey has drifted: the episode calculation anchor was not found exactly once. Nothing was changed.';
  end if;
  if (select count(*) from wfo.wfo_employee_process
       where employee_process_id in ('784b038a-1ab8-4b9b-8823-343dc0d8a206','bbbc67f6-c60b-47fa-b333-9be0c5f14d4f','d606813a-6d8a-4e7c-ad4e-b21675e71f5c')
         and employee_id = '8a26b545-0618-4138-a4b5-517a0483fce8' and journey_type = 'ONBOARDING') <> 3 then
    raise exception 'The three duplicate journeys were not found as expected. Nothing was changed.';
  end if;
  if not exists (select 1 from wfo.wfo_employee_process where employee_process_id = '9adddacf-5f89-4992-9fe2-9d2fe553fcbe' and process_status = 'ACTIVE') then
    raise exception 'The journey to keep (9adddacf-…) is not ACTIVE. Nothing was changed.';
  end if;
end $pre$;

-- ── Part 2: cancel the duplicates (before the guard exists, so order does not matter, but keep it first) ──
update wfo.wfo_task t set status = 'cancelled'
  from wfo.wfo_lifecycle_task lt
 where lt.wfo_task_id = t.task_id and lt.organization_id = t.organization_id
   and lt.employee_process_id in ('784b038a-1ab8-4b9b-8823-343dc0d8a206','bbbc67f6-c60b-47fa-b333-9be0c5f14d4f','d606813a-6d8a-4e7c-ad4e-b21675e71f5c')
   and t.status in ('open','in_progress');

update wfo.wfo_employee_process set process_status = 'CANCELLED'
 where employee_process_id in ('784b038a-1ab8-4b9b-8823-343dc0d8a206','bbbc67f6-c60b-47fa-b333-9be0c5f14d4f','d606813a-6d8a-4e7c-ad4e-b21675e71f5c')
   and process_status in ('NOT_STARTED','ACTIVE','PAUSED');

-- ── Part 1: the guard ─────────────────────────────────────────────────────────────────────────
do $guard$
declare v_def text; v_new text;
  v_anchor constant text := 'select coalesce(max(employment_episode), 0)';
  v_guard constant text :=
'if exists (select 1 from wfo.wfo_employee_process
               where organization_id = v_org and employee_id = p_employee_id and journey_type = p_journey_type
                 and process_status in (''NOT_STARTED'',''ACTIVE'',''PAUSED'')) then
    raise exception ''This person already has an open % journey. Finish or cancel it before starting another.'', lower(p_journey_type)
      using errcode = ''23505'';
  end if;

  ';
begin
  v_def := pg_get_functiondef('wfo.fn_start_employee_journey(uuid, text, uuid, jsonb)'::regprocedure);
  if v_def ilike '%already has an open%' then return; end if;
  v_new := replace(v_def, v_anchor, v_guard || v_anchor);
  execute v_new;
end $guard$;

-- ── Postcheck ────────────────────────────────────────────────────────────────────────────────
do $post$
declare v_def text;
begin
  v_def := pg_get_functiondef('wfo.fn_start_employee_journey(uuid, text, uuid, jsonb)'::regprocedure);
  if v_def not ilike '%already has an open%' or v_def not ilike '%WFO_HR_ONBOARDING%' or v_def not ilike '%security definer%' then
    raise exception 'Postcheck failed: fn_start_employee_journey is missing the guard or a required clause. Rolled back.';
  end if;
  if exists (select 1 from wfo.wfo_employee_process where organization_id is not null
               and process_status in ('NOT_STARTED','ACTIVE','PAUSED')
             group by organization_id, employee_id, journey_type having count(*) > 1) then
    raise notice 'Note: other people still have more than one open journey of a type. Listed by the verify query below.';
  end if;
end $post$;

notify pgrst, 'reload schema';
commit;

-- Verify (read-only):
-- select employee_id, journey_type, count(*) from wfo.wfo_employee_process
--  where process_status in ('NOT_STARTED','ACTIVE','PAUSED') group by 1, 2 having count(*) > 1;
