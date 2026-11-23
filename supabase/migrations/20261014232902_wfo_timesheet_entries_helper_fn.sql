
CREATE OR REPLACE FUNCTION wfo.fn_replace_timesheet_entries(
    p_timesheet_id uuid,
    p_entries      jsonb,
    p_org          bigint,
    p_emp          uuid
)
RETURNS numeric
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'wfo', 'admin', 'mfin', 'pg_temp'
AS $body$
DECLARE
    v_e           record;
    v_billable    boolean;
    v_total_hours numeric := 0;
BEGIN
    DELETE FROM wfo.wfo_timesheet_entry WHERE timesheet_id = p_timesheet_id;

    IF p_entries IS NOT NULL AND jsonb_array_length(p_entries) > 0 THEN
        FOR v_e IN
            SELECT *
            FROM jsonb_to_recordset(p_entries) AS x(
                project_id  uuid,
                work_date   date,
                hours       numeric,
                description text
            )
        LOOP
            IF v_e.project_id IS NULL THEN
                v_billable := false;
            ELSE
                SELECT (pr.billing_type_code IS NOT NULL) INTO v_billable
                FROM mfin.project pr
                WHERE pr.id = v_e.project_id AND pr.organization_id = p_org;
                IF NOT FOUND THEN v_billable := false; END IF;
            END IF;

            INSERT INTO wfo.wfo_timesheet_entry (
                timesheet_id, organization_id, employee_id,
                project_id, work_date, hours, description, is_billable
            ) VALUES (
                p_timesheet_id, p_org, p_emp,
                v_e.project_id, v_e.work_date, v_e.hours, v_e.description, v_billable
            );

            v_total_hours := v_total_hours + COALESCE(v_e.hours, 0);
        END LOOP;
    END IF;

    RETURN v_total_hours;
END;
$body$;
