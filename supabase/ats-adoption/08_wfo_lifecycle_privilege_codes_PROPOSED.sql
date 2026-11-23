-- PROPOSED -- NOT APPLIED. Fixes the frontend/backend interface-code mismatch created by
-- migration 110000 (20261018110000_wfo_onboarding_offboarding_interfaces.sql).
--
-- What happened: 110000 split WFO_HR_LIFECYCLE (interface_id 68) into two new top-level
-- interfaces, WFO_HR_ONBOARDING and WFO_HR_OFFBOARDING, and set WFO_HR_LIFECYCLE's own
-- status to false. It deliberately did not touch admin.role_interface_privilege (owner-only,
-- per docs/wfo-specs/WFO-RULES.md) and said so in its own footer, leaving a read-only query
-- there for the owner to find which roles to grant the two new codes.
--
-- The seven lifecycle SQL functions below were never updated to match: every one of them
-- checks privilege with the literal array ARRAY['WFO_HR_LIFECYCLE'] (confirmed live,
-- read-only, 2026-10-18, by reading each function's current body with pg_get_functiondef).
-- Meanwhile the frontend's new direction-aware onboarding/offboarding pages (per the Phase 1
-- report: "its own interface code for every privilege check") check WFO_HR_ONBOARDING /
-- WFO_HR_OFFBOARDING client-side. Until the owner grants those two new codes to the same
-- roles that held WFO_HR_LIFECYCLE, the frontend gate fails before any of these functions are
-- even called -- this file does not fix that half, which is an admin.role_interface_privilege
-- grant only the owner can make (the same read-only query 110000 already left for that step).
--
-- This file fixes the other half: once the owner does grant the two new codes, every one of
-- these functions must also recognize them, not just the retired WFO_HR_LIFECYCLE code, so the
-- backend check matches whichever interface the frontend used to pass its own gate. It widens
-- each privilege check from ARRAY['WFO_HR_LIFECYCLE'] to
-- ARRAY['WFO_HR_LIFECYCLE','WFO_HR_ONBOARDING','WFO_HR_OFFBOARDING'] -- nothing else in any of
-- the seven function bodies changes. WFO_HR_LIFECYCLE stays in the array (not removed) so a
-- role that only ever got the old grant (if the owner's manual step is delayed or partial)
-- keeps working exactly as before; this is strictly additive.
--
-- Functions touched (bodies otherwise byte-for-byte identical to live, confirmed 2026-10-18):
--   wfo.fn_start_employee_journey        -- CREATE check
--   wfo.fn_complete_lifecycle_task       -- UPDATE check (assignee-or-privilege) + APPROVE check (urgent override)
--   wfo.fn_assign_lifecycle_task         -- UPDATE check
--   wfo.fn_request_lifecycle_task_approval -- UPDATE check
--   wfo.fn_decide_lifecycle_task_approval  -- APPROVE check (named-approver-or-privilege)
--   wfo.fn_link_lifecycle_evidence       -- UPDATE check (employee-or-privilege)
--   wfo.fn_pending_approvals             -- APPROVE check (lifecycle_tasks visibility, both occurrences)
--
-- Lives outside supabase/migrations/ on purpose so nothing auto-applies it. On approval it is
-- promoted to a timestamped migration with its rollback in supabase/ats-adoption/rollbacks/.
-- Records itself in supabase_migrations.schema_migrations as 20261103192000 (20261018140000 is taken by the onboarding seed) inside the same
-- transaction.

begin;

do $preflight$
declare
  v_fp text;
begin
  if not exists (select 1 from admin.application_interface where interface_code = 'WFO_HR_ONBOARDING') then
    raise exception 'WFO_HR_ONBOARDING interface not found -- migration 110000 does not appear to be applied. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'WFO_HR_OFFBOARDING') then
    raise exception 'WFO_HR_OFFBOARDING interface not found -- migration 110000 does not appear to be applied. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_start_employee_journey(uuid, text, uuid, jsonb)') is null then
    raise exception 'wfo.fn_start_employee_journey not found. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_complete_lifecycle_task(uuid, text)') is null then
    raise exception 'wfo.fn_complete_lifecycle_task not found. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_assign_lifecycle_task(uuid, uuid, uuid, text, uuid)') is null then
    raise exception 'wfo.fn_assign_lifecycle_task not found. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_request_lifecycle_task_approval(uuid, uuid, uuid)') is null then
    raise exception 'wfo.fn_request_lifecycle_task_approval not found. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_decide_lifecycle_task_approval(uuid, text, text)') is null then
    raise exception 'wfo.fn_decide_lifecycle_task_approval not found. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_link_lifecycle_evidence(uuid, uuid)') is null then
    raise exception 'wfo.fn_link_lifecycle_evidence not found. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_pending_approvals()') is null then
    raise exception 'wfo.fn_pending_approvals not found. Nothing was changed.';
  end if;

  -- Fingerprint fn_pending_approvals before changing it, same drift-guard pattern as 04's
  -- preflight. This is the only one of the seven whose current md5 we pin, since it is also the
  -- most structurally complex (it has two occurrences of the array, both inside a larger
  -- function that 04 already modified once).
  select md5(pg_get_functiondef('wfo.fn_pending_approvals()'::regprocedure)) into v_fp;
  if v_fp is distinct from 'c4d57ffe706240269f801be4c588ce33' then
    raise exception 'wfo.fn_pending_approvals has drifted from the expected live body (fingerprint %). Nothing was changed.', v_fp;
  end if;
end $preflight$;

-- ── fn_start_employee_journey: CREATE check widened ──────────────────────────
CREATE OR REPLACE FUNCTION wfo.fn_start_employee_journey(p_employee_id uuid, p_journey_type text, p_client_request_id uuid, p_context jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
  v_existing wfo.wfo_employee_process; v_tpl wfo.wfo_process_template; v_proc uuid;
  v_country text := p_context->>'country_code'; v_worker text := p_context->>'worker_type';
  v_episode integer; v_tt record; v_task uuid; v_lt uuid; v_n integer := 0;
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_LIFECYCLE','WFO_HR_ONBOARDING','WFO_HR_OFFBOARDING'], 'CREATE') then
    raise exception 'Not authorized to start journeys.' using errcode = '42501';
  end if;
  select * into v_existing from wfo.wfo_employee_process where organization_id = v_org and client_request_id = p_client_request_id;
  if found then
    return jsonb_build_object('employee_process_id', v_existing.employee_process_id, 'replayed', true);
  end if;
  if not exists (select 1 from wfo.wfo_employee where organization_id = v_org and employee_id = p_employee_id) then
    raise exception 'Employee not found in the active organization.' using errcode = 'P0002';
  end if;
  select * into v_tpl from wfo.wfo_process_template
   where organization_id = v_org and journey_type = p_journey_type and publication_status = 'PUBLISHED'
     and country_code in (v_country, 'COMMON') and worker_type in (v_worker, 'ALL')
     and (effective_from is null or effective_from <= coalesce((p_context->>'planned_start_date')::date, current_date))
     and (effective_to is null or effective_to >= coalesce((p_context->>'planned_start_date')::date, current_date))
   order by (country_code = v_country) desc, (worker_type = v_worker) desc, is_default desc, version_number desc limit 1;
  if not found then raise exception 'No eligible published template for this context.' using errcode = 'P0002'; end if;

  select coalesce(max(employment_episode), 0) + case when p_journey_type = 'ONBOARDING' then 1 else 0 end
    into v_episode from wfo.wfo_employee_process where organization_id = v_org and employee_id = p_employee_id;
  v_episode := greatest(v_episode, 1);

  insert into wfo.wfo_employee_process (organization_id, employee_id, process_template_id, template_version_number, journey_type,
    country_code, worker_type, employment_episode, is_urgent_revocation, planned_start_date, effective_date, client_request_id, snapshot_jsonb)
  values (v_org, p_employee_id, v_tpl.process_template_id, v_tpl.version_number, p_journey_type, v_country, v_worker, v_episode,
    coalesce((p_context->>'is_urgent_revocation')::boolean, false), (p_context->>'planned_start_date')::date,
    (p_context->>'effective_date')::date, p_client_request_id,
    jsonb_build_object('context', p_context, 'template_code', v_tpl.template_code, 'template_version', v_tpl.version_number))
  returning employee_process_id into v_proc;

  for v_tt in select * from wfo.wfo_process_template_task
              where process_template_id = v_tpl.process_template_id and is_active and p_context @> condition_jsonb
              order by phase_order, task_order loop
    v_n := v_n + 1;
    insert into wfo.wfo_task (organization_id, title, status, priority, due_date, task_number, source_code)
    values (v_org, v_tt.title, 'open', 'medium',
      case when v_tt.relative_due_offset is not null then
        coalesce((p_context->>'planned_start_date')::date, current_date) + (v_tt.relative_due_offset *
          case v_tt.relative_due_unit when 'WEEK' then 7 else 1 end) end,
      'LC-' || left(replace(v_proc::text, '-', ''), 8) || '-' || lpad(v_n::text, 3, '0'), 'LIFECYCLE')
    returning task_id into v_task;
    insert into wfo.wfo_lifecycle_task (organization_id, employee_process_id, wfo_task_id, source_template_task_id, task_code,
      phase_code, phase_order, task_order, swim_lane_persona, task_kind, requires_approval, approval_strategy, is_security_revocation)
    values (v_org, v_proc, v_task, v_tt.process_template_task_id, v_tt.task_code, v_tt.phase_code, v_tt.phase_order, v_tt.task_order,
      v_tt.swim_lane_persona, v_tt.task_kind, v_tt.requires_approval, v_tt.approval_strategy, v_tt.is_security_revocation)
    returning lifecycle_task_id into v_lt;
    insert into wfo.wfo_lifecycle_requirement (organization_id, employee_process_id, lifecycle_task_id, source_requirement_id,
      requirement_code, requirement_name, requirement_level, satisfaction_rule, min_accepted, accepted_document_type_ids,
      checkpoint_phase_code, requires_review, allow_reuse_of_accepted)
    select v_org, v_proc, v_lt, r.process_template_requirement_id, r.requirement_code, r.requirement_name,
      case when r.requirement_level = 'OPTIONAL' then 'OPTIONAL' else 'REQUIRED' end,
      r.satisfaction_rule, r.min_accepted,
      array(select rt.document_type_id from wfo.wfo_process_template_requirement_type rt where rt.process_template_requirement_id = r.process_template_requirement_id),
      r.checkpoint_phase_code, r.requires_review, r.allow_reuse_of_accepted
    from wfo.wfo_process_template_requirement r
    where r.process_template_task_id = v_tt.process_template_task_id
      and (r.requirement_level <> 'CONDITIONAL' or p_context @> r.condition_jsonb);
  end loop;

  insert into wfo.wfo_lifecycle_task_dependency (organization_id, employee_process_id, lifecycle_task_id, depends_on_lifecycle_task_id, dependency_type)
  select v_org, v_proc, a.lifecycle_task_id, b.lifecycle_task_id, d.dependency_type
  from wfo.wfo_process_template_task_dependency d
  join wfo.wfo_lifecycle_task a on a.employee_process_id = v_proc and a.source_template_task_id = d.task_id
  join wfo.wfo_lifecycle_task b on b.employee_process_id = v_proc and b.source_template_task_id = d.depends_on_task_id
  where d.process_template_id = v_tpl.process_template_id;

  insert into wfo.wfo_integration_event (organization_id, employee_process_id, event_type, correlation_id, idempotency_key, payload)
  select v_org, v_proc, p_journey_type || '_JOURNEY_STARTED', p.correlation_id, 'start:' || v_proc,
         jsonb_build_object('employee_process_id', v_proc, 'template_version', v_tpl.version_number)
  from wfo.wfo_employee_process p where p.employee_process_id = v_proc;

  return jsonb_build_object('employee_process_id', v_proc, 'replayed', false, 'tasks_created', v_n);
exception when unique_violation then
  -- Concurrent equivalent request won the race: return its result rather than a duplicate.
  select * into v_existing from wfo.wfo_employee_process where organization_id = v_org and client_request_id = p_client_request_id;
  if found then return jsonb_build_object('employee_process_id', v_existing.employee_process_id, 'replayed', true); end if;
  raise;
end $function$
;

-- ── fn_complete_lifecycle_task: UPDATE check + urgent-override APPROVE check widened ─────────
CREATE OR REPLACE FUNCTION wfo.fn_complete_lifecycle_task(p_lifecycle_task_id uuid, p_urgent_override_reason text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint := admin.fn_caller_organization_id(); v_lt wfo.wfo_lifecycle_task; v_task wfo.wfo_task;
  v_proc wfo.wfo_employee_process; v_is_assignee boolean; v_override boolean := false;
begin
  select * into v_lt from wfo.wfo_lifecycle_task where lifecycle_task_id = p_lifecycle_task_id and organization_id = v_org;
  if not found then raise exception 'Task not found.' using errcode = 'P0002'; end if;
  select * into v_task from wfo.wfo_task where task_id = v_lt.wfo_task_id for update;
  select * into v_proc from wfo.wfo_employee_process where employee_process_id = v_lt.employee_process_id;
  v_is_assignee := v_task.assigned_employee_id is not null and v_task.assigned_employee_id = wfo.fn_current_employee_id();
  if not (v_is_assignee or admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_LIFECYCLE','WFO_HR_ONBOARDING','WFO_HR_OFFBOARDING'], 'UPDATE')) then
    raise exception 'Not authorized to complete this task.' using errcode = '42501';
  end if;
  if v_task.status in ('done','cancelled') then
    return jsonb_build_object('lifecycle_task_id', v_lt.lifecycle_task_id, 'status', v_task.status, 'replayed', true);
  end if;
  if v_proc.process_status not in ('ACTIVE') then raise exception 'Journey is not active.' using errcode = '23514'; end if;

  -- Urgent security revocation may skip ordinary predecessors, never silently: authorized + reasoned.
  if v_lt.is_security_revocation and v_proc.is_urgent_revocation and p_urgent_override_reason is not null then
    if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_LIFECYCLE','WFO_HR_ONBOARDING','WFO_HR_OFFBOARDING'], 'APPROVE') then
      raise exception 'Urgent override requires lifecycle APPROVE.' using errcode = '42501';
    end if;
    v_override := true;
  end if;

  if not v_override and exists (
    select 1 from wfo.wfo_lifecycle_task_dependency d join wfo.wfo_lifecycle_task p on p.lifecycle_task_id = d.depends_on_lifecycle_task_id
    join wfo.wfo_task t on t.task_id = p.wfo_task_id
    where d.lifecycle_task_id = v_lt.lifecycle_task_id
      and (t.status <> 'done' or (d.dependency_type = 'APPROVAL_REQUIRED' and not exists (
        select 1 from wfo.wfo_lifecycle_task_approval a where a.lifecycle_task_id = p.lifecycle_task_id and a.approval_status = 'APPROVED')))) then
    raise exception 'Dependencies are not satisfied.' using errcode = '23514';
  end if;
  if exists (select 1 from wfo.wfo_lifecycle_requirement r where r.lifecycle_task_id = v_lt.lifecycle_task_id
             and not wfo.fn_lifecycle_requirement_satisfied(r.lifecycle_requirement_id)) then
    raise exception 'Required evidence is missing, rejected, expired or unreviewed.' using errcode = '23514';
  end if;
  if v_lt.requires_approval and not exists (select 1 from wfo.wfo_lifecycle_task_approval a
      where a.lifecycle_task_id = v_lt.lifecycle_task_id and a.approval_status = 'APPROVED') then
    raise exception 'Approval is required before completion.' using errcode = '23514';
  end if;

  update wfo.wfo_lifecycle_task_evidence e set satisfied_completion = true
   from wfo.wfo_lifecycle_requirement r where r.lifecycle_requirement_id = e.lifecycle_requirement_id and r.lifecycle_task_id = v_lt.lifecycle_task_id;
  update wfo.wfo_task set status = 'done', completed_at = now(), completed_by_auth_user_id = auth.uid() where task_id = v_task.task_id;

  insert into wfo.wfo_integration_event (organization_id, employee_process_id, event_type, correlation_id, idempotency_key, payload)
  values (v_org, v_proc.employee_process_id, 'LIFECYCLE_TASK_COMPLETED', v_proc.correlation_id, 'complete:' || v_lt.lifecycle_task_id,
          jsonb_build_object('lifecycle_task_id', v_lt.lifecycle_task_id, 'task_code', v_lt.task_code, 'urgent_override', v_override))
  on conflict (organization_id, idempotency_key) do nothing;
  -- The override reason goes to the audit trail, not the outbox payload (it may contain free text).
  if v_override then
    raise log 'wfo urgent override lifecycle_task=% by user=%', v_lt.lifecycle_task_id, auth.uid();
  end if;
  return jsonb_build_object('lifecycle_task_id', v_lt.lifecycle_task_id, 'status', 'done', 'urgent_override', v_override);
end $function$
;

-- ── fn_assign_lifecycle_task: UPDATE check widened ───────────────────────────
CREATE OR REPLACE FUNCTION wfo.fn_assign_lifecycle_task(p_lifecycle_task_id uuid, p_assignee_employee_id uuid, p_expected_assignee_employee_id uuid, p_reason text, p_client_request_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
  v_org     bigint;
  v_auth    uuid;
  v_reason  text;
  v_lt      record;
  v_task    record;
  v_proc    record;
  v_prior   record;
  v_status  text;
  v_manager uuid;
  v_id      uuid;
BEGIN
  IF admin.fn_session_must_change_password() THEN
    RAISE EXCEPTION 'You must change your temporary password before using this service.'
      USING ERRCODE = '42501', HINT = 'must_change_password';
  END IF;
  v_org := admin.fn_caller_organization_id();
  IF v_org IS NULL THEN RAISE EXCEPTION 'No active organization.' USING ERRCODE = '42501'; END IF;
  IF NOT admin.fn_has_interface_privilege_in_org(v_org, ARRAY['WFO_HR_LIFECYCLE','WFO_HR_ONBOARDING','WFO_HR_OFFBOARDING'], 'UPDATE') THEN
    RAISE EXCEPTION 'Not authorized to assign lifecycle tasks.' USING ERRCODE = '42501';
  END IF;
  v_auth := auth.uid();
  IF v_auth IS NULL THEN
    RAISE EXCEPTION 'No signed-in application user.' USING ERRCODE = '28000';
  END IF;

  IF p_lifecycle_task_id IS NULL OR p_client_request_id IS NULL THEN
    RAISE EXCEPTION 'A lifecycle task and a client request id are required.' USING ERRCODE = '22023';
  END IF;
  v_reason := BTRIM(p_reason);
  IF v_reason IS NULL OR char_length(v_reason) < 3 OR char_length(v_reason) > 500 THEN
    RAISE EXCEPTION 'A reason of 3 to 500 characters is required.' USING ERRCODE = '23514';
  END IF;

  SELECT lt.lifecycle_task_id, lt.employee_process_id, lt.wfo_task_id,
         lt.swim_lane_persona, lt.is_security_revocation INTO v_lt
  FROM   wfo.wfo_lifecycle_task lt
  WHERE  lt.lifecycle_task_id = p_lifecycle_task_id AND lt.organization_id = v_org;
  IF NOT FOUND THEN RAISE EXCEPTION 'Lifecycle task not found.' USING ERRCODE = 'P0002'; END IF;

  SELECT t.task_id, t.status, t.source_code, t.assigned_employee_id INTO v_task
  FROM   wfo.wfo_task t
  WHERE  t.task_id = v_lt.wfo_task_id AND t.organization_id = v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Lifecycle task not found.' USING ERRCODE = 'P0002'; END IF;

  SELECT a.assignment_id, a.lifecycle_task_id,
         a.previous_assignee_employee_id, a.new_assignee_employee_id INTO v_prior
  FROM   wfo.wfo_lifecycle_task_assignment a
  WHERE  a.organization_id = v_org AND a.client_request_id = p_client_request_id;
  IF FOUND THEN
    IF v_prior.lifecycle_task_id = p_lifecycle_task_id
       AND v_prior.new_assignee_employee_id      IS NOT DISTINCT FROM p_assignee_employee_id
       AND v_prior.previous_assignee_employee_id IS NOT DISTINCT FROM p_expected_assignee_employee_id THEN
      RETURN jsonb_build_object(
        'lifecycle_task_id', p_lifecycle_task_id,
        'assignment_id', v_prior.assignment_id,
        'previous_assignee_employee_id', v_prior.previous_assignee_employee_id,
        'new_assignee_employee_id', v_prior.new_assignee_employee_id,
        'changed', true, 'replayed', true);
    END IF;
    RAISE EXCEPTION 'This client request id was already used for a different assignment.'
      USING ERRCODE = '23505';
  END IF;

  IF v_task.source_code IS DISTINCT FROM 'LIFECYCLE' THEN
    RAISE EXCEPTION 'Only lifecycle tasks are assigned here.' USING ERRCODE = '23514';
  END IF;
  IF v_task.status IN ('done','cancelled') THEN
    RAISE EXCEPTION 'A % task cannot be reassigned.', v_task.status USING ERRCODE = '23514';
  END IF;
  SELECT p.employee_id, p.process_status INTO v_proc
  FROM   wfo.wfo_employee_process p
  WHERE  p.employee_process_id = v_lt.employee_process_id AND p.organization_id = v_org;
  IF NOT FOUND OR v_proc.process_status IS DISTINCT FROM 'ACTIVE' THEN
    RAISE EXCEPTION 'The journey is not active.' USING ERRCODE = '23514';
  END IF;

  IF p_expected_assignee_employee_id IS DISTINCT FROM v_task.assigned_employee_id THEN
    RAISE EXCEPTION 'The task assignment changed since it was loaded. Reload and try again.'
      USING ERRCODE = '40001';
  END IF;
  IF p_assignee_employee_id IS NOT DISTINCT FROM v_task.assigned_employee_id THEN
    RETURN jsonb_build_object(
      'lifecycle_task_id', p_lifecycle_task_id, 'assignment_id', null,
      'previous_assignee_employee_id', v_task.assigned_employee_id,
      'new_assignee_employee_id', v_task.assigned_employee_id,
      'changed', false, 'replayed', false);
  END IF;

  IF p_assignee_employee_id IS NULL THEN
    IF v_task.status = 'in_progress' THEN
      RAISE EXCEPTION 'A task in progress cannot be unassigned; reassign it instead.'
        USING ERRCODE = '23514';
    END IF;
  ELSE
    SELECT e.employment_status INTO v_status
    FROM   wfo.wfo_employee e
    WHERE  e.organization_id = v_org AND e.employee_id = p_assignee_employee_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Assignee not found in the active organization.' USING ERRCODE = 'P0002';
    END IF;
    IF v_status IS NULL OR v_status NOT IN ('active','on_leave','on_notice') THEN
      RAISE EXCEPTION 'The assignee is not an active employee (employment status %).',
        COALESCE(v_status,'unknown') USING ERRCODE = '23514';
    END IF;
    IF v_lt.is_security_revocation AND p_assignee_employee_id = v_proc.employee_id THEN
      RAISE EXCEPTION 'A security revocation task cannot be assigned to the employee whose access it revokes.'
        USING ERRCODE = '23514';
    END IF;
    IF v_lt.swim_lane_persona = 'EMPLOYEE' AND p_assignee_employee_id <> v_proc.employee_id THEN
      RAISE EXCEPTION 'An EMPLOYEE-lane task can only be assigned to the journey''s employee.'
        USING ERRCODE = '23514';
    END IF;
    IF v_lt.swim_lane_persona = 'MANAGER' THEN
      SELECT e.manager_employee_id INTO v_manager
      FROM   wfo.wfo_employee e WHERE e.organization_id = v_org AND e.employee_id = v_proc.employee_id;
      IF v_manager IS NULL OR v_manager = v_proc.employee_id THEN
        RAISE EXCEPTION 'The journey''s employee has no current manager.' USING ERRCODE = '23514';
      END IF;
      IF p_assignee_employee_id <> v_manager THEN
        RAISE EXCEPTION 'A MANAGER-lane task can only be assigned to the employee''s current manager.'
          USING ERRCODE = '23514';
      END IF;
    END IF;
  END IF;

  -- updated_by bigint left NULL (legacy column, no FK, FK dropped in Phase 5)
  UPDATE wfo.wfo_task
  SET    assigned_employee_id = p_assignee_employee_id,
         updated_by           = NULL,
         updated_at           = now()
  WHERE  task_id = v_task.task_id;

  INSERT INTO wfo.wfo_lifecycle_task_assignment (
    organization_id, employee_process_id, lifecycle_task_id,
    previous_assignee_employee_id, new_assignee_employee_id,
    actor_user_id, actor_auth_user_id, reason, client_request_id)
  VALUES (
    v_org, v_lt.employee_process_id, v_lt.lifecycle_task_id,
    v_task.assigned_employee_id, p_assignee_employee_id,
    NULL, v_auth, v_reason, p_client_request_id)
  RETURNING assignment_id INTO v_id;

  RETURN jsonb_build_object(
    'lifecycle_task_id', p_lifecycle_task_id, 'assignment_id', v_id,
    'previous_assignee_employee_id', v_task.assigned_employee_id,
    'new_assignee_employee_id', p_assignee_employee_id,
    'changed', true, 'replayed', false);
END;
$function$
;

-- ── fn_request_lifecycle_task_approval: UPDATE check widened ─────────────────
CREATE OR REPLACE FUNCTION wfo.fn_request_lifecycle_task_approval(p_lifecycle_task_id uuid, p_approver_employee_id uuid, p_client_request_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare
  v_org    bigint := admin.fn_caller_organization_id();
  v_lt     wfo.wfo_lifecycle_task;
  v_task   wfo.wfo_task;
  v_proc   wfo.wfo_employee_process;
  v_status text;
  v_prior  record;
  v_id     uuid;
begin
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.'
      using errcode = '42501', hint = 'must_change_password';
  end if;
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_LIFECYCLE','WFO_HR_ONBOARDING','WFO_HR_OFFBOARDING'], 'UPDATE') then
    raise exception 'Not authorized to request approval on lifecycle tasks.' using errcode = '42501';
  end if;
  if auth.uid() is null then
    raise exception 'No signed-in application user.' using errcode = '28000';
  end if;
  if p_lifecycle_task_id is null or p_approver_employee_id is null or p_client_request_id is null then
    raise exception 'A lifecycle task, an approver and a client request id are required.' using errcode = '22023';
  end if;

  select * into v_lt from wfo.wfo_lifecycle_task
  where lifecycle_task_id = p_lifecycle_task_id and organization_id = v_org;
  if not found then raise exception 'Lifecycle task not found.' using errcode = 'P0002'; end if;

  select * into v_task from wfo.wfo_task where task_id = v_lt.wfo_task_id and organization_id = v_org for update;
  if not found then raise exception 'Lifecycle task not found.' using errcode = 'P0002'; end if;

  select * into v_proc from wfo.wfo_employee_process
  where employee_process_id = v_lt.employee_process_id and organization_id = v_org;
  if not found or v_proc.process_status is distinct from 'ACTIVE' then
    raise exception 'The journey is not active.' using errcode = '23514';
  end if;

  if not v_lt.requires_approval then
    raise exception 'This task does not require approval.' using errcode = '23514';
  end if;
  if v_task.status in ('done','cancelled') then
    raise exception 'A % task cannot have approval requested.', v_task.status using errcode = '23514';
  end if;

  -- Idempotent replay: a prior request with the same client_request_id returns its row as-is.
  select a.lifecycle_task_approval_id into v_prior
  from wfo.wfo_lifecycle_task_approval a
  where a.organization_id = v_org and a.lifecycle_task_id = p_lifecycle_task_id
    and a.approver_employee_id = p_approver_employee_id and a.approval_status = 'PENDING';
  if found then
    return jsonb_build_object(
      'lifecycle_task_approval_id', v_prior.lifecycle_task_approval_id,
      'approval_status', 'PENDING', 'replayed', true);
  end if;

  select e.employment_status into v_status
  from wfo.wfo_employee e where e.organization_id = v_org and e.employee_id = p_approver_employee_id;
  if not found then raise exception 'Approver not found in the active organization.' using errcode = 'P0002'; end if;
  if v_status is null or v_status not in ('active','on_leave','on_notice') then
    raise exception 'The approver is not an active employee (employment status %).',
      coalesce(v_status, 'unknown') using errcode = '23514';
  end if;

  insert into wfo.wfo_lifecycle_task_approval (
    organization_id, employee_process_id, lifecycle_task_id, approver_employee_id, approval_status)
  values (v_org, v_lt.employee_process_id, p_lifecycle_task_id, p_approver_employee_id, 'PENDING')
  returning lifecycle_task_approval_id into v_id;

  return jsonb_build_object(
    'lifecycle_task_approval_id', v_id, 'approval_status', 'PENDING', 'replayed', false);
end;
$function$
;

-- ── fn_decide_lifecycle_task_approval: APPROVE check widened ─────────────────
CREATE OR REPLACE FUNCTION wfo.fn_decide_lifecycle_task_approval(p_lifecycle_task_approval_id uuid, p_decision text, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare
  v_org   bigint := admin.fn_caller_organization_id();
  v_appr  wfo.wfo_lifecycle_task_approval;
  v_lt    wfo.wfo_lifecycle_task;
  v_emp   uuid := wfo.fn_current_employee_id();
  v_status text;
begin
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.'
      using errcode = '42501', hint = 'must_change_password';
  end if;
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if auth.uid() is null then
    raise exception 'No signed-in application user.' using errcode = '28000';
  end if;

  -- Lowercase decision values, per docs/wfo-specs/WFO-RULES.md.
  if p_decision not in ('approved', 'rejected') then
    raise exception 'Decision must be approved or rejected.' using errcode = '23514';
  end if;
  if p_decision = 'rejected' and (p_reason is null or btrim(p_reason) = '') then
    raise exception 'A reason is required to reject.' using errcode = '23514';
  end if;

  select * into v_appr from wfo.wfo_lifecycle_task_approval
  where lifecycle_task_approval_id = p_lifecycle_task_approval_id and organization_id = v_org
  for update;
  if not found then raise exception 'Approval not found.' using errcode = 'P0002'; end if;

  if v_appr.approval_status <> 'PENDING' then
    return jsonb_build_object(
      'lifecycle_task_approval_id', v_appr.lifecycle_task_approval_id,
      'approval_status', v_appr.approval_status, 'replayed', true);
  end if;

  -- Approve/Reject share the one APPROVE privilege (WFO-RULES.md); the named approver on the
  -- row may also decide it directly, same "assignee or privilege" shape as fn_complete_lifecycle_task.
  if not (
    (v_appr.approver_employee_id is not null and v_appr.approver_employee_id = v_emp)
    or admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_LIFECYCLE','WFO_HR_ONBOARDING','WFO_HR_OFFBOARDING'], 'APPROVE')
  ) then
    raise exception 'Not authorized to decide this approval.' using errcode = '42501';
  end if;

  select * into v_lt from wfo.wfo_lifecycle_task
  where lifecycle_task_id = v_appr.lifecycle_task_id and organization_id = v_org;
  if not found then raise exception 'Lifecycle task not found.' using errcode = 'P0002'; end if;

  update wfo.wfo_lifecycle_task_approval
  set approval_status = case p_decision when 'approved' then 'APPROVED' else 'REJECTED' end,
      decided_at = now(),
      -- decided_by bigint left NULL (legacy column, no FK; same pattern as
      -- fn_assign_lifecycle_task's updated_by handling)
      decided_by = null,
      decision_comment = nullif(btrim(p_reason), ''),
      decided_by_auth_user_id = auth.uid()
  where lifecycle_task_approval_id = p_lifecycle_task_approval_id;

  return jsonb_build_object(
    'lifecycle_task_approval_id', p_lifecycle_task_approval_id,
    'approval_status', case p_decision when 'approved' then 'APPROVED' else 'REJECTED' end,
    'replayed', false);
end;
$function$
;

-- ── fn_link_lifecycle_evidence: UPDATE check widened ─────────────────────────
CREATE OR REPLACE FUNCTION wfo.fn_link_lifecycle_evidence(p_lifecycle_requirement_id uuid, p_employee_document_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare
  v_org  bigint := admin.fn_caller_organization_id();
  v_emp  uuid   := wfo.fn_current_employee_id();
  v_req  wfo.wfo_lifecycle_requirement;
  v_doc  wfo.wfo_employee_document;
  v_proc wfo.wfo_employee_process;
  v_id   uuid;
begin
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.'
      using errcode = '42501', hint = 'must_change_password';
  end if;
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if auth.uid() is null then
    raise exception 'No signed-in application user.' using errcode = '28000';
  end if;
  if p_lifecycle_requirement_id is null or p_employee_document_id is null then
    raise exception 'A requirement and a document are required.' using errcode = '22023';
  end if;

  select * into v_req from wfo.wfo_lifecycle_requirement
  where lifecycle_requirement_id = p_lifecycle_requirement_id and organization_id = v_org;
  if not found then raise exception 'Requirement not found.' using errcode = 'P0002'; end if;

  select * into v_proc from wfo.wfo_employee_process
  where employee_process_id = v_req.employee_process_id and organization_id = v_org;
  if not found then raise exception 'Journey not found.' using errcode = 'P0002'; end if;

  -- The employee themselves, or anyone with lifecycle UPDATE (HR acting on their behalf).
  if not (
    v_proc.employee_id = v_emp
    or admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_LIFECYCLE','WFO_HR_ONBOARDING','WFO_HR_OFFBOARDING'], 'UPDATE')
  ) then
    raise exception 'Not authorized to attach evidence to this requirement.' using errcode = '42501';
  end if;

  select * into v_doc from wfo.wfo_employee_document
  where employee_document_id = p_employee_document_id and organization_id = v_org;
  if not found then raise exception 'Document not found.' using errcode = 'P0002'; end if;

  if v_doc.employee_id is distinct from v_proc.employee_id then
    raise exception 'That document does not belong to this journey''s employee.' using errcode = '23514';
  end if;
  if v_doc.document_type_id is null or not (v_doc.document_type_id = any(v_req.accepted_document_type_ids)) then
    raise exception 'That document type is not accepted for this requirement.' using errcode = '23514';
  end if;
  if v_doc.review_status in ('REJECTED', 'EXPIRED', 'SUPERSEDED') then
    raise exception 'A % document cannot satisfy a requirement.', v_doc.review_status using errcode = '23514';
  end if;

  -- Idempotent: the same document already linked to the same requirement returns as-is.
  select lifecycle_task_evidence_id into v_id
  from wfo.wfo_lifecycle_task_evidence
  where lifecycle_requirement_id = p_lifecycle_requirement_id and employee_document_id = p_employee_document_id;
  if found then
    return jsonb_build_object('lifecycle_task_evidence_id', v_id, 'replayed', true);
  end if;

  insert into wfo.wfo_lifecycle_task_evidence (
    organization_id, lifecycle_requirement_id, employee_document_id, linked_by_auth_user_id)
  values (v_org, p_lifecycle_requirement_id, p_employee_document_id, auth.uid())
  returning lifecycle_task_evidence_id into v_id;

  return jsonb_build_object(
    'lifecycle_task_evidence_id', v_id,
    'requirement_satisfied', wfo.fn_lifecycle_requirement_satisfied(p_lifecycle_requirement_id),
    'replayed', false);
end;
$function$
;

-- ── fn_pending_approvals: both lifecycle_tasks APPROVE checks widened ────────
CREATE OR REPLACE FUNCTION wfo.fn_pending_approvals()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
DECLARE
    v_org  bigint := admin.fn_caller_organization_id();
    v_emp  uuid   := wfo.fn_current_employee_id();
BEGIN
    IF v_org IS NULL OR v_emp IS NULL THEN
        RAISE EXCEPTION 'Active organization or employee not found.' USING ERRCODE = '42501';
    END IF;

    RETURN jsonb_build_object(

        -- ── Timesheets pending my review ──────────────────────────────
        'timesheets', COALESCE((
            SELECT jsonb_agg(
                jsonb_build_object(
                    'timesheet_id',  ts.timesheet_id,
                    'employee_id',   e.employee_id,
                    'employee_name', e.first_name || ' ' || e.last_name,
                    'week_start',    ts.week_start,
                    'total_hours',   ts.total_hours,
                    'submitted_at',  ts.submitted_at,
                    'revision_number', ts.revision_number
                ) ORDER BY ts.submitted_at
            )
            FROM wfo.wfo_timesheet ts
            JOIN wfo.wfo_employee e
                ON e.employee_id = ts.employee_id AND e.organization_id = ts.organization_id
            WHERE ts.organization_id = v_org
              AND ts.status = 'submitted'
              AND (
                  e.manager_employee_id = v_emp
                  OR EXISTS (
                      SELECT 1 FROM admin.user_role ur
                      JOIN admin.role r ON r.role_id = ur.role_id
                      WHERE ur.auth_user_id = auth.uid()
                        AND ur.status = true
                        AND r.role_code IN ('WFO_ADMIN','HRMANAGER','HRADMIN','ORG_ADMIN')
                  )
              )
        ), '[]'::jsonb),

        -- ── Leave requests pending my decision ────────────────────────
        'leave_requests', COALESCE((
            SELECT jsonb_agg(
                jsonb_build_object(
                    'leave_request_id', lr.leave_request_id,
                    'employee_id',   e.employee_id,
                    'employee_name', e.first_name || ' ' || e.last_name,
                    'leave_type',    lr.leave_type,
                    'start_date',    lr.start_date,
                    'end_date',      lr.end_date,
                    'days',          lr.days,
                    'reason',        lr.reason,
                    'submitted_at',  lr.submitted_at
                ) ORDER BY lr.submitted_at
            )
            FROM wfo.wfo_leave_request lr
            JOIN wfo.wfo_employee e
                ON e.employee_id = lr.employee_id AND e.organization_id = lr.organization_id
            WHERE lr.organization_id = v_org
              AND lr.status = 'pending'
              AND (
                  e.manager_employee_id = v_emp
                  OR EXISTS (
                      SELECT 1 FROM admin.user_role ur
                      JOIN admin.role r ON r.role_id = ur.role_id
                      WHERE ur.auth_user_id = auth.uid()
                        AND ur.status = true
                        AND r.role_code IN ('WFO_ADMIN','HRMANAGER','HRADMIN','ORG_ADMIN')
                  )
              )
        ), '[]'::jsonb),

        -- ── Lifecycle (onboarding/offboarding) task approvals pending my decision ──
        -- ⚠️ PROPOSED 2026-10-18 (04): added alongside the two existing keys above, nothing
        -- existing reshaped. Visible to the named approver and to anyone holding
        -- lifecycle APPROVE, matching fn_decide_lifecycle_task_approval's own check.
        -- ⚠️ PROPOSED 2026-10-18 (08): the privilege check below now also accepts
        -- WFO_HR_ONBOARDING/WFO_HR_OFFBOARDING, not just the retired WFO_HR_LIFECYCLE code.
        'lifecycle_tasks', COALESCE((
            SELECT jsonb_agg(
                jsonb_build_object(
                    'lifecycle_task_approval_id', a.lifecycle_task_approval_id,
                    'lifecycle_task_id', a.lifecycle_task_id,
                    'employee_process_id', a.employee_process_id,
                    'task_code',   lt.task_code,
                    'employee_id', e.employee_id,
                    'employee_name', e.first_name || ' ' || e.last_name,
                    'requested_at', a.requested_at
                ) ORDER BY a.requested_at
            )
            FROM wfo.wfo_lifecycle_task_approval a
            JOIN wfo.wfo_lifecycle_task lt ON lt.lifecycle_task_id = a.lifecycle_task_id
            JOIN wfo.wfo_employee_process p ON p.employee_process_id = a.employee_process_id
            JOIN wfo.wfo_employee e ON e.employee_id = p.employee_id AND e.organization_id = a.organization_id
            WHERE a.organization_id = v_org
              AND a.approval_status = 'PENDING'
              AND (
                  a.approver_employee_id = v_emp
                  OR admin.fn_has_interface_privilege_in_org(v_org, ARRAY['WFO_HR_LIFECYCLE','WFO_HR_ONBOARDING','WFO_HR_OFFBOARDING'], 'APPROVE')
              )
        ), '[]'::jsonb),

        -- Summary counts
        'counts', (
            SELECT jsonb_build_object(
                'pending_timesheets', COUNT(*) FILTER (WHERE src = 'ts'),
                'pending_leave',      COUNT(*) FILTER (WHERE src = 'lv'),
                'pending_lifecycle',  COUNT(*) FILTER (WHERE src = 'lt')
            )
            FROM (
                SELECT 'ts' AS src FROM wfo.wfo_timesheet ts
                JOIN wfo.wfo_employee e ON e.employee_id = ts.employee_id
                WHERE ts.organization_id = v_org AND ts.status = 'submitted'
                  AND (e.manager_employee_id = v_emp OR EXISTS (
                      SELECT 1 FROM admin.user_role ur JOIN admin.role r ON r.role_id = ur.role_id
                      WHERE ur.auth_user_id = auth.uid() AND ur.status = true
                        AND r.role_code IN ('WFO_ADMIN','HRMANAGER','HRADMIN','ORG_ADMIN')))

                UNION ALL

                SELECT 'lv' FROM wfo.wfo_leave_request lr
                JOIN wfo.wfo_employee e ON e.employee_id = lr.employee_id
                WHERE lr.organization_id = v_org AND lr.status = 'pending'
                  AND (e.manager_employee_id = v_emp OR EXISTS (
                      SELECT 1 FROM admin.user_role ur JOIN admin.role r ON r.role_id = ur.role_id
                      WHERE ur.auth_user_id = auth.uid() AND ur.status = true
                        AND r.role_code IN ('WFO_ADMIN','HRMANAGER','HRADMIN','ORG_ADMIN')))

                UNION ALL

                SELECT 'lt' FROM wfo.wfo_lifecycle_task_approval a
                WHERE a.organization_id = v_org AND a.approval_status = 'PENDING'
                  AND (a.approver_employee_id = v_emp
                       OR admin.fn_has_interface_privilege_in_org(v_org, ARRAY['WFO_HR_LIFECYCLE','WFO_HR_ONBOARDING','WFO_HR_OFFBOARDING'], 'APPROVE'))
            ) sub
        )
    );
END;
$function$
;

do $postcheck$
declare
  v_def text;
begin
  v_def := pg_get_functiondef('wfo.fn_start_employee_journey(uuid, text, uuid, jsonb)'::regprocedure);
  if v_def not ilike '%WFO_HR_ONBOARDING%' or v_def not ilike '%WFO_HR_OFFBOARDING%' then
    raise exception 'Postcondition failed: fn_start_employee_journey does not reference the new interface codes.';
  end if;

  v_def := pg_get_functiondef('wfo.fn_complete_lifecycle_task(uuid, text)'::regprocedure);
  if v_def not ilike '%WFO_HR_ONBOARDING%' or v_def not ilike '%WFO_HR_OFFBOARDING%' then
    raise exception 'Postcondition failed: fn_complete_lifecycle_task does not reference the new interface codes.';
  end if;

  v_def := pg_get_functiondef('wfo.fn_assign_lifecycle_task(uuid, uuid, uuid, text, uuid)'::regprocedure);
  if v_def not ilike '%WFO_HR_ONBOARDING%' or v_def not ilike '%WFO_HR_OFFBOARDING%' then
    raise exception 'Postcondition failed: fn_assign_lifecycle_task does not reference the new interface codes.';
  end if;

  v_def := pg_get_functiondef('wfo.fn_request_lifecycle_task_approval(uuid, uuid, uuid)'::regprocedure);
  if v_def not ilike '%WFO_HR_ONBOARDING%' or v_def not ilike '%WFO_HR_OFFBOARDING%' then
    raise exception 'Postcondition failed: fn_request_lifecycle_task_approval does not reference the new interface codes.';
  end if;

  v_def := pg_get_functiondef('wfo.fn_decide_lifecycle_task_approval(uuid, text, text)'::regprocedure);
  if v_def not ilike '%WFO_HR_ONBOARDING%' or v_def not ilike '%WFO_HR_OFFBOARDING%' then
    raise exception 'Postcondition failed: fn_decide_lifecycle_task_approval does not reference the new interface codes.';
  end if;

  v_def := pg_get_functiondef('wfo.fn_link_lifecycle_evidence(uuid, uuid)'::regprocedure);
  if v_def not ilike '%WFO_HR_ONBOARDING%' or v_def not ilike '%WFO_HR_OFFBOARDING%' then
    raise exception 'Postcondition failed: fn_link_lifecycle_evidence does not reference the new interface codes.';
  end if;

  v_def := pg_get_functiondef('wfo.fn_pending_approvals()'::regprocedure);
  if v_def not ilike '%WFO_HR_ONBOARDING%' or v_def not ilike '%WFO_HR_OFFBOARDING%' then
    raise exception 'Postcondition failed: fn_pending_approvals does not reference the new interface codes.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name)
values ('20261103192000', 'wfo_lifecycle_privilege_codes');

commit;

-- ── Read-only verify script (run after applying) ──────────────────────────────
-- select proname, pg_get_functiondef(oid) ilike '%WFO_HR_ONBOARDING%' as widened
-- from pg_proc where pronamespace = 'wfo'::regnamespace
--   and proname in ('fn_start_employee_journey','fn_complete_lifecycle_task','fn_assign_lifecycle_task',
--                    'fn_request_lifecycle_task_approval','fn_decide_lifecycle_task_approval',
--                    'fn_link_lifecycle_evidence','fn_pending_approvals');
--
-- -- Still required, separately, by the OWNER (role_interface_privilege is off limits to this file):
-- select role_id, privilege_code from admin.role_interface_privilege where interface_id = 68;
-- -- then insert matching rows for interface_id (select interface_id from admin.application_interface
-- -- where interface_code in ('WFO_HR_ONBOARDING','WFO_HR_OFFBOARDING')), same role_id/privilege_code/effect.
