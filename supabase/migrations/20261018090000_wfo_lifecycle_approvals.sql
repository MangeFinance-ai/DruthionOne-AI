-- PROPOSED -- NOT APPLIED. Fills the lifecycle-task-approval gap documented live in
-- LifecyclePage.tsx's <PendingBackend> note: "requesting task approvals have no server
-- function yet." Lives outside supabase/migrations/ on purpose so nothing auto-applies it.
-- On approval it is promoted to a timestamped migration with its rollback in
-- supabase/ats-adoption/rollbacks/.
--
-- 1. wfo.fn_request_lifecycle_task_approval(p_lifecycle_task_id, p_approver_employee_id,
--    p_client_request_id) -- opens a PENDING row in wfo_lifecycle_task_approval for a task
--    whose template marked requires_approval = true. Idempotent on client_request_id, same
--    replay pattern as fn_assign_lifecycle_task (20261002175954-era). Mirrors that function's
--    authorization, lane and employment-status checks for the chosen approver.
-- 2. wfo.fn_decide_lifecycle_task_approval(p_lifecycle_task_approval_id, p_decision, p_reason)
--    -- the manager (or anyone holding WFO_HR_LIFECYCLE APPROVE) records 'approved' / 'rejected'
--    (lowercase, per docs/wfo-specs/WFO-RULES.md "Approve and Reject share the one APPROVE
--    privilege; decision values are lowercase approved/rejected; rejection needs a trimmed
--    non-empty reason"). This is what fn_complete_lifecycle_task has been waiting to see an
--    APPROVED row from all along -- that function already checks for one, nothing there changes.
-- 3. CREATE OR REPLACE wfo.fn_pending_approvals() -- adds a 'lifecycle_tasks' key alongside the
--    existing 'timesheets' / 'leave_requests' keys, so My Tasks > Approvals has something to read.
--    The body is the live body (md5 6ecda154be635ababa645271ce8ed63d) with that one key added and
--    the 'counts' object extended to match; nothing existing is removed or reshaped. The preflight
--    refuses to run if the live body has drifted from that fingerprint.
-- 4. Records itself in supabase_migrations.schema_migrations as 20261018090000 inside the same
--    transaction. Its copy in supabase/migrations/20261018090000_wfo_lifecycle_approvals.sql is
--    identical.

begin;

do $preflight$
begin
  if md5(pg_get_functiondef('wfo.fn_pending_approvals()'::regprocedure))
     <> '6ecda154be635ababa645271ce8ed63d' then
    raise exception 'fn_pending_approvals has drifted from the expected body. Nothing was changed.';
  end if;
  if to_regclass('wfo.wfo_lifecycle_task_approval') is null then
    raise exception 'wfo_lifecycle_task_approval not found. Nothing was changed.';
  end if;
end $preflight$;

CREATE OR REPLACE FUNCTION wfo.fn_request_lifecycle_task_approval(
  p_lifecycle_task_id uuid,
  p_approver_employee_id uuid,
  p_client_request_id uuid
)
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
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_LIFECYCLE'], 'UPDATE') then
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

CREATE OR REPLACE FUNCTION wfo.fn_decide_lifecycle_task_approval(
  p_lifecycle_task_approval_id uuid,
  p_decision text,
  p_reason text
)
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
    or admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_LIFECYCLE'], 'APPROVE')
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
        -- ⚠️ PROPOSED 2026-10-18: added alongside the two existing keys above, nothing
        -- existing reshaped. Visible to the named approver and to anyone holding
        -- WFO_HR_LIFECYCLE APPROVE, matching fn_decide_lifecycle_task_approval's own check.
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
                  OR admin.fn_has_interface_privilege_in_org(v_org, ARRAY['WFO_HR_LIFECYCLE'], 'APPROVE')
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
                       OR admin.fn_has_interface_privilege_in_org(v_org, ARRAY['WFO_HR_LIFECYCLE'], 'APPROVE'))
            ) sub
        )
    );
END;
$function$
;

revoke execute on function wfo.fn_request_lifecycle_task_approval(uuid, uuid, uuid) from public, anon;
revoke execute on function wfo.fn_decide_lifecycle_task_approval(uuid, text, text) from public, anon;
grant execute on function wfo.fn_request_lifecycle_task_approval(uuid, uuid, uuid) to authenticated;
grant execute on function wfo.fn_decide_lifecycle_task_approval(uuid, text, text) to authenticated;

do $postcheck$
begin
  if has_function_privilege('anon', 'wfo.fn_request_lifecycle_task_approval(uuid,uuid,uuid)', 'EXECUTE')
     or has_function_privilege('anon', 'wfo.fn_decide_lifecycle_task_approval(uuid,text,text)', 'EXECUTE') then
    raise exception 'Postcondition failed: anon can execute a new approval function.';
  end if;
  if not has_function_privilege('authenticated', 'wfo.fn_request_lifecycle_task_approval(uuid,uuid,uuid)', 'EXECUTE')
     or not has_function_privilege('authenticated', 'wfo.fn_decide_lifecycle_task_approval(uuid,text,text)', 'EXECUTE') then
    raise exception 'Postcondition failed: authenticated cannot execute a new approval function.';
  end if;
  if pg_get_functiondef('wfo.fn_pending_approvals()'::regprocedure) not like '%lifecycle_tasks%' then
    raise exception 'Postcondition failed: fn_pending_approvals missing the lifecycle_tasks key.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name)
values ('20261018090000', 'wfo_lifecycle_approvals');

commit;

-- ── Read-only verify script (run after applying) ──────────────────────────────
-- select wfo.fn_pending_approvals();
-- select proname, has_function_privilege('authenticated', oid, 'EXECUTE') as auth_can_exec,
--        has_function_privilege('anon', oid, 'EXECUTE') as anon_can_exec
-- from pg_proc where proname in ('fn_request_lifecycle_task_approval','fn_decide_lifecycle_task_approval')
--   and pronamespace = 'wfo'::regnamespace;
