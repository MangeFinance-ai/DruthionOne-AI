
-- ============================================================
-- 1. fn_wfo_employee_project_guard
--    Change: wfo.wfo_project → mfin.project, project_id → id,
--            status='cancelled' → lifecycle_status_code='CANCELLED'
-- ============================================================
CREATE OR REPLACE FUNCTION wfo.fn_wfo_employee_project_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
DECLARE
    v_range daterange;
    v_point date;
    v_total numeric;
BEGIN
    -- Match the assignment table's RLS authorization model.
    -- Unauthorized signed-in callers remain subject to RLS.
    IF auth.uid() IS NOT NULL
       AND NOT admin.fn_has_interface_privilege_in_org(
           NEW.organization_id,
           ARRAY['WFO_HR_EMPLOYEE'],
           CASE WHEN TG_OP = 'INSERT' THEN 'CREATE' ELSE 'UPDATE' END
       ) THEN
        RETURN NEW;
    END IF;

    -- Leave cross-organization reference rejection to the composite FKs.
    IF NOT EXISTS (
        SELECT 1
        FROM wfo.wfo_employee e
        WHERE e.employee_id = NEW.employee_id
          AND e.organization_id = NEW.organization_id
    )
    OR NOT EXISTS (
        SELECT 1
        FROM mfin.project p
        WHERE p.id = NEW.project_id
          AND p.organization_id = NEW.organization_id
    ) THEN
        RETURN NEW;
    END IF;

    IF NEW.end_date IS NOT NULL
       AND NEW.end_date < NEW.start_date THEN
        RAISE EXCEPTION
            'wfo_employee_project_period: end_date (%) is before start_date (%).',
            NEW.end_date, NEW.start_date
            USING ERRCODE = '23514';
    END IF;

    IF TG_OP = 'INSERT'
       AND EXISTS (
           SELECT 1
           FROM mfin.project p
           WHERE p.id = NEW.project_id
             AND p.organization_id = NEW.organization_id
             AND p.lifecycle_status_code = 'CANCELLED'
       ) THEN
        RAISE EXCEPTION
            'Project % is cancelled and cannot receive new assignments.',
            NEW.project_id
            USING ERRCODE = '23514';
    END IF;

    IF NEW.status = 'cancelled' THEN
        RETURN NEW;
    END IF;

    -- Serialize capacity changes for this employee.
    PERFORM pg_advisory_xact_lock(
        hashtextextended(
            'wfo.wfo_employee_project:' || NEW.employee_id::text,
            0
        )
    );

    v_range := daterange(NEW.start_date, NEW.end_date, '[]');

    -- Reject overlapping assignments on the same project.
    IF EXISTS (
        SELECT 1
        FROM wfo.wfo_employee_project o
        WHERE o.organization_id = NEW.organization_id
          AND o.employee_id = NEW.employee_id
          AND o.project_id = NEW.project_id
          AND o.employee_project_id <> NEW.employee_project_id
          AND o.status <> 'cancelled'
          AND daterange(o.start_date, o.end_date, '[]') && v_range
    ) THEN
        RAISE EXCEPTION
            'Employee % already has an overlapping assignment on project %.',
            NEW.employee_id, NEW.project_id
            USING ERRCODE = '23P01';
    END IF;

    -- Enforce the 100% total allocation limit over the assignment period.
    FOR v_point IN
        SELECT NEW.start_date
        UNION
        SELECT o.start_date
        FROM wfo.wfo_employee_project o
        WHERE o.organization_id = NEW.organization_id
          AND o.employee_id = NEW.employee_id
          AND o.employee_project_id <> NEW.employee_project_id
          AND o.status <> 'cancelled'
          AND o.start_date <@ v_range
    LOOP
        SELECT NEW.allocation_percent
               + COALESCE(SUM(o.allocation_percent), 0)
        INTO v_total
        FROM wfo.wfo_employee_project o
        WHERE o.organization_id = NEW.organization_id
          AND o.employee_id = NEW.employee_id
          AND o.employee_project_id <> NEW.employee_project_id
          AND o.status <> 'cancelled'
          AND v_point <@ daterange(o.start_date, o.end_date, '[]');

        IF v_total > 100 THEN
            RAISE EXCEPTION
                'Allocation for employee % would be % percent on %, above 100 percent.',
                NEW.employee_id, v_total, v_point
                USING ERRCODE = '23514';
        END IF;
    END LOOP;

    RETURN NEW;
END;
$function$;


-- ============================================================
-- 2. fn_wfo_timesheet_entry_guard
--    Change: wfo.wfo_project → mfin.project, project_id → id,
--            status='cancelled' → lifecycle_status_code='CANCELLED'
-- ============================================================
CREATE OR REPLACE FUNCTION wfo.fn_wfo_timesheet_entry_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
DECLARE
    v_ts  wfo.wfo_timesheet;
    v_key uuid;
    v_day numeric;
BEGIN
    IF TG_OP = 'DELETE' THEN
        IF pg_trigger_depth() > 1 THEN RETURN OLD; END IF;  -- cascade from timesheet delete
        v_key := OLD.timesheet_id;
    ELSE
        v_key := NEW.timesheet_id;
    END IF;

    -- Lock parent to serialize concurrent edits (24h/day check cannot be raced)
    SELECT * INTO v_ts FROM wfo.wfo_timesheet WHERE timesheet_id = v_key FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Timesheet not found.' USING ERRCODE = 'P0002';
    END IF;
    IF v_ts.status NOT IN ('draft','rejected') THEN
        RAISE EXCEPTION 'A % timesheet is locked.', v_ts.status USING ERRCODE = '55000';
    END IF;
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;

    IF NEW.organization_id <> v_ts.organization_id OR NEW.employee_id <> v_ts.employee_id THEN
        RAISE EXCEPTION 'An entry must belong to the organization and employee of its timesheet.'
            USING ERRCODE = '23514';
    END IF;
    IF NEW.work_date < v_ts.week_start OR NEW.work_date > v_ts.week_start + 6 THEN
        RAISE EXCEPTION 'Work date % is outside the week starting %.', NEW.work_date, v_ts.week_start
            USING ERRCODE = '23514';
    END IF;

    -- NULL project_id = Internal/Administrative: skip the project-assignment check
    IF NEW.project_id IS NOT NULL THEN
        IF NOT EXISTS (
            SELECT 1 FROM wfo.wfo_employee_project ep
            WHERE ep.organization_id = NEW.organization_id
              AND ep.employee_id    = NEW.employee_id
              AND ep.project_id     = NEW.project_id
              AND ep.status <> 'cancelled'
              AND ep.start_date <= NEW.work_date
              AND (ep.end_date IS NULL OR ep.end_date >= NEW.work_date)
        ) THEN
            RAISE EXCEPTION 'The employee is not assigned to this project on %.',
                NEW.work_date USING ERRCODE = '23514';
        END IF;

        IF EXISTS (
            SELECT 1 FROM mfin.project pr
            WHERE pr.id = NEW.project_id
              AND pr.organization_id = NEW.organization_id
              AND pr.lifecycle_status_code = 'CANCELLED'
        ) THEN
            RAISE EXCEPTION 'The project is cancelled; time cannot be entered against it.'
                USING ERRCODE = '23514';
        END IF;
    END IF;

    -- Daily 24h cap
    SELECT COALESCE(SUM(hours), 0) INTO v_day
    FROM wfo.wfo_timesheet_entry
    WHERE organization_id = NEW.organization_id
      AND employee_id     = NEW.employee_id
      AND work_date       = NEW.work_date
      AND entry_id        <> NEW.entry_id;

    IF v_day + NEW.hours > 24 THEN
        RAISE EXCEPTION 'Hours on % would exceed 24 for the day.', NEW.work_date
            USING ERRCODE = '23514';
    END IF;

    RETURN NEW;
END;
$function$;


-- ============================================================
-- 3. fn_wfo_dashboard_summary
--    Change: wfo.wfo_project → mfin.project, status='active' → status='ACTIVE'
-- ============================================================
CREATE OR REPLACE FUNCTION wfo.fn_wfo_dashboard_summary()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'wfo', 'admin'
AS $function$
declare v_org bigint; v_result jsonb;
begin
  if admin.fn_session_must_change_password() then raise exception using errcode='42501', message='Password change required.'; end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null or not admin.fn_has_interface_privilege_in_org(v_org,array['WFO_DASHBOARD'],'READ') then raise exception using errcode='42501', message='Dashboard access denied.'; end if;
  select jsonb_build_object(
    'people', (select count(*) from wfo.wfo_employee where organization_id=v_org and employment_status='active'),
    'bench', (select count(*) from wfo.wfo_employee where organization_id=v_org and employment_status='active' and bench_status in ('available','partially_allocated')),
    'projects', (select count(*) from mfin.project where organization_id=v_org and status='ACTIVE'),
    'pending_timesheets', (select count(*) from wfo.wfo_timesheet where organization_id=v_org and status='submitted'),
    'pending_leave', (select count(*) from wfo.wfo_leave_request where organization_id=v_org and status='pending'),
    'open_tasks', (select count(*) from wfo.wfo_task where organization_id=v_org and status in ('open','in_progress')),
    'leave_today', (select count(*) from wfo.wfo_leave_request where organization_id=v_org and status='approved' and current_date between start_date and end_date)
  ) into v_result;
  return v_result;
end;
$function$;
