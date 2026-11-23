-- ROLLBACK for 04_wfo_lifecycle_approvals_PROPOSED.sql.
-- Restores wfo.fn_pending_approvals to its pre-change body (md5 6ecda154be635ababa645271ce8ed63d,
-- i.e. the live body at the time 02_wfo_lifecycle_approvals_PROPOSED.sql was written) and drops the
-- two new functions. Does NOT delete any wfo_lifecycle_task_approval rows written while the new
-- functions were live -- those are real decisions and stay.

begin;

do $preflight$
begin
  if to_regprocedure('wfo.fn_request_lifecycle_task_approval(uuid,uuid,uuid)') is null
     and to_regprocedure('wfo.fn_decide_lifecycle_task_approval(uuid,text,text)') is null then
    raise exception '04_wfo_lifecycle_approvals_PROPOSED.sql does not appear to be applied. Nothing was changed.';
  end if;
end $preflight$;

DROP FUNCTION IF EXISTS wfo.fn_request_lifecycle_task_approval(uuid, uuid, uuid);
DROP FUNCTION IF EXISTS wfo.fn_decide_lifecycle_task_approval(uuid, text, text);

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

        'counts', (
            SELECT jsonb_build_object(
                'pending_timesheets', COUNT(*) FILTER (WHERE src = 'ts'),
                'pending_leave',      COUNT(*) FILTER (WHERE src = 'lv')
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
            ) sub
        )
    );
END;
$function$
;

do $postcheck$
begin
  if md5(pg_get_functiondef('wfo.fn_pending_approvals()'::regprocedure)) <> '6ecda154be635ababa645271ce8ed63d' then
    raise exception 'Postcondition failed: fn_pending_approvals did not restore to the expected body.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

delete from supabase_migrations.schema_migrations where version = '20261018090000';

commit;
