-- LIVE production definition of wfo.fn_save_my_timesheet(date,jsonb,text), captured read-only with pg_get_functiondef on 2026-10-30.
-- md5(prosrc) = 3e97687ca31da5c508bad8589431e79e (expected 3e97687ca31da5c508bad8589431e79e). Reference snapshot only: do not apply this file.

CREATE OR REPLACE FUNCTION wfo.fn_save_my_timesheet(p_week_start date, p_entries jsonb, p_note text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'mfin', 'pg_temp'
AS $function$
DECLARE
    v_uid         uuid   := auth.uid();
    v_org         bigint := admin.fn_caller_organization_id();
    v_emp         uuid   := wfo.fn_current_employee_id();
    v_ts          wfo.wfo_timesheet;
    v_total_hours numeric;
BEGIN
    IF p_week_start IS NULL OR extract(isodow FROM p_week_start) <> 1 THEN
        RAISE EXCEPTION 'week_start must be a Monday.' USING ERRCODE = '22023';
    END IF;
    IF v_uid IS NULL OR v_org IS NULL THEN
        RAISE EXCEPTION 'No active session.' USING ERRCODE = '28000';
    END IF;
    IF admin.fn_session_must_change_password() THEN
        RAISE EXCEPTION 'You must change your temporary password before using this service.'
            USING ERRCODE = '42501', HINT = 'must_change_password';
    END IF;
    IF NOT admin.fn_has_interface_privilege_in_org(v_org, ARRAY['WFO_MY_TIMESHEET'], 'UPDATE') THEN
        RAISE EXCEPTION 'Not authorized to save timesheets.' USING ERRCODE = '42501';
    END IF;
    IF v_emp IS NULL THEN
        RAISE EXCEPTION 'No employee record found for the signed-in user.'
            USING ERRCODE = 'P0002';
    END IF;

    -- Find or create timesheet header
    SELECT * INTO v_ts
    FROM wfo.wfo_timesheet
    WHERE organization_id = v_org AND employee_id = v_emp AND week_start = p_week_start;

    IF NOT FOUND THEN
        INSERT INTO wfo.wfo_timesheet (organization_id, employee_id, week_start, status, note)
        VALUES (v_org, v_emp, p_week_start, 'draft', p_note)
        RETURNING * INTO v_ts;
    ELSE
        IF v_ts.status NOT IN ('draft', 'rejected') THEN
            RAISE EXCEPTION 'Timesheet cannot be edited (status: %).',
                v_ts.status USING ERRCODE = '55000';
        END IF;
    END IF;

    -- Replace entries via helper (DELETE + INSERT isolated in separate function)
    v_total_hours := wfo.fn_replace_timesheet_entries(v_ts.timesheet_id, p_entries, v_org, v_emp);

    -- Update timesheet header
    UPDATE wfo.wfo_timesheet
    SET    note        = p_note,
           total_hours = v_total_hours,
           status      = CASE WHEN status = 'rejected' THEN 'draft' ELSE status END,
           updated_at  = now()
    WHERE  timesheet_id = v_ts.timesheet_id;

    RETURN wfo.fn_my_timesheet(p_week_start);
END;
$function$;
