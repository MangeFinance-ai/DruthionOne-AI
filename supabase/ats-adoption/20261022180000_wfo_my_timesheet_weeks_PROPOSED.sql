-- PROPOSED ONLY. Not applied. Adds wfo.fn_my_timesheet_weeks(date, date) for My Time's History tab.
-- Rollback: supabase/ats-adoption/rollbacks/20261022180000_wfo_my_timesheet_weeks_PROPOSED_rollback.sql
-- Verify (read-only): supabase/wfo-timesheets/15_verify_my_timesheet_weeks_readonly.sql
--
-- WHY. The History tab shows 13 weeks; without this it reads each week through fn_my_timesheet (13 calls).
--
-- WHAT. One row per Monday-start week from the week of p_from to the week of p_to, newest first:
--   week_start, week_end (Sunday), status, billable_hours, non_billable_hours, total_hours, submitted_at, decided_at.
--   status = the stored wfo_timesheet.status ('draft','submitted','approved','rejected' -- the live CHECK has no
--   'returned' or 'locked'; the screen labels 'rejected' as Returned), else 'not_started' while the week's
--   submit-from day (its Friday, in the organization's time zone) has not come, else 'missing'.
--   Billable / non-billable split by wfo_timesheet_entry.is_billable; total_hours is the stored header total
--   (legacy headers can carry hours without entries).
--   Weeks ending before the caller's hire_date are omitted. At most 26 weeks.
-- Caller's own timesheets only. Guard: WFO_MY_TIMESHEET READ, active employee, password gate.
-- Independent of 20261022140000: "today" is computed here, not through its helpers.
begin;

do $preflight$
declare v_sig text; v_expected text; v_actual text;
begin
  if to_regprocedure('wfo.fn_my_timesheet_weeks(date,date)') is not null then
    raise exception 'WFO_MY_TS_WEEKS_DRIFT: wfo.fn_my_timesheet_weeks(date,date) already exists; inspect live state';
  end if;
  for v_sig, v_expected in select * from (values
    ('admin.fn_caller_organization_id()',      '5342a8d4de94a7019a1d296982671ef2'),
    ('admin.fn_session_must_change_password()','5c845fe8d4184246d49b00da9090aae6'),
    ('wfo.fn_current_employee_id()',           'cf5b0552817d030fc1542eac75a941a4')
  ) as x(sig, expected)
  loop
    if to_regprocedure(v_sig) is null then raise exception 'WFO_MY_TS_WEEKS_DRIFT: missing function signature %', v_sig; end if;
    select md5(pg_get_functiondef(to_regprocedure(v_sig))) into v_actual;
    if v_actual <> v_expected then raise exception 'WFO_MY_TS_WEEKS_DRIFT: % expected md5 %, found %', v_sig, v_expected, v_actual; end if;
  end loop;
  if to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null then
    raise exception 'WFO_MY_TS_WEEKS_DRIFT: missing admin.fn_has_interface_privilege_in_org(bigint,text[],text)';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'WFO_MY_TIMESHEET') then
    raise exception 'WFO_MY_TS_WEEKS_DRIFT: WFO_MY_TIMESHEET does not exist';
  end if;
  if (select count(*) from information_schema.columns where
        (table_schema = 'wfo' and table_name = 'wfo_timesheet' and column_name in ('organization_id','employee_id','week_start','status','total_hours','submitted_at','decided_at'))
     or (table_schema = 'wfo' and table_name = 'wfo_timesheet_entry' and column_name in ('timesheet_id','hours','is_billable'))
     or (table_schema = 'wfo' and table_name = 'wfo_employee' and column_name in ('hire_date','employment_status'))
     or (table_schema = 'admin' and table_name = 'organization' and column_name = 'time_zone')
  ) <> 13 then
    raise exception 'WFO_MY_TS_WEEKS_DRIFT: an expected timesheet / employee / organization column is missing';
  end if;
  -- The status vocabulary this function passes through.
  if not exists (select 1 from pg_constraint where conname = 'wfo_timesheet_status_check'
                 and pg_get_constraintdef(oid) like '%draft%submitted%approved%rejected%') then
    raise exception 'WFO_MY_TS_WEEKS_DRIFT: wfo_timesheet_status_check is not the draft/submitted/approved/rejected vocabulary';
  end if;
end $preflight$;

CREATE FUNCTION wfo.fn_my_timesheet_weeks(p_from date, p_to date)
 RETURNS TABLE (
    week_start date, week_end date, status text,
    billable_hours numeric, non_billable_hours numeric, total_hours numeric,
    submitted_at timestamptz, decided_at timestamptz
 )
 LANGUAGE plpgsql
 STABLE
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'wfo', 'admin', 'pg_temp'
AS $function$
#variable_conflict use_column
-- The RETURNS TABLE names (week_start, status, total_hours, ...) are also table columns; every reference below
-- is qualified, and a stray unqualified one resolves to the column, never the output variable.
DECLARE
    v_uid   uuid   := auth.uid();
    v_org   bigint := admin.fn_caller_organization_id();
    v_emp   uuid   := wfo.fn_current_employee_id();
    v_from  date;
    v_to    date;
    v_hire  date;
    v_tz    text;
    v_today date;
BEGIN
    IF v_uid IS NULL OR v_org IS NULL THEN
        RAISE EXCEPTION 'No active session.' USING ERRCODE = '28000';
    END IF;
    IF admin.fn_session_must_change_password() THEN
        RAISE EXCEPTION 'You must change your temporary password before using this service.'
            USING ERRCODE = '42501', HINT = 'must_change_password';
    END IF;
    IF NOT coalesce(admin.fn_has_interface_privilege_in_org(v_org, ARRAY['WFO_MY_TIMESHEET'], 'READ'), false) THEN
        RAISE EXCEPTION 'Not authorized to view timesheets.' USING ERRCODE = '42501';
    END IF;
    SELECT e.hire_date INTO v_hire FROM wfo.wfo_employee e
    WHERE e.employee_id = v_emp AND e.organization_id = v_org AND e.employment_status IN ('active','on_leave','on_notice');
    IF v_emp IS NULL OR NOT FOUND THEN
        RAISE EXCEPTION 'The employee is not active in this organization.' USING ERRCODE = '42501';
    END IF;
    IF p_from IS NULL OR p_to IS NULL THEN
        RAISE EXCEPTION 'p_from and p_to are required.' USING ERRCODE = '22023';
    END IF;
    v_from := p_from - (extract(isodow FROM p_from)::int - 1);
    v_to   := p_to   - (extract(isodow FROM p_to)::int - 1);
    IF v_to < v_from THEN
        RAISE EXCEPTION 'p_to is before p_from.' USING ERRCODE = '22023';
    END IF;
    IF (v_to - v_from) / 7 + 1 > 26 THEN
        RAISE EXCEPTION 'At most 26 weeks can be read at once.' USING ERRCODE = '22023';
    END IF;

    -- "Today" in the organization's time zone (Asia/Kolkata when unset or unrecognised), as the timesheet rules use.
    SELECT nullif(btrim(o.time_zone), '') INTO v_tz FROM admin.organization o WHERE o.organization_id = v_org;
    BEGIN
        v_today := (now() AT TIME ZONE coalesce(v_tz, 'Asia/Kolkata'))::date;
    EXCEPTION WHEN invalid_parameter_value THEN
        v_today := (now() AT TIME ZONE 'Asia/Kolkata')::date;
    END;

    RETURN QUERY
    SELECT w.week_start,
           w.week_start + 6,
           CASE WHEN t.timesheet_id IS NOT NULL THEN t.status
                WHEN v_today < w.week_start + 4 THEN 'not_started'
                ELSE 'missing' END,
           coalesce(x.billable, 0),
           coalesce(x.non_billable, 0),
           coalesce(t.total_hours, 0),
           t.submitted_at,
           t.decided_at
    FROM generate_series(v_from, v_to, interval '7 days') AS g(d)
    CROSS JOIN LATERAL (SELECT g.d::date AS week_start) w
    LEFT JOIN wfo.wfo_timesheet t
           ON t.organization_id = v_org AND t.employee_id = v_emp AND t.week_start = w.week_start
    LEFT JOIN LATERAL (
        SELECT sum(en.hours) FILTER (WHERE en.is_billable)     AS billable,
               sum(en.hours) FILTER (WHERE NOT en.is_billable) AS non_billable
        FROM wfo.wfo_timesheet_entry en
        WHERE en.timesheet_id = t.timesheet_id AND en.organization_id = v_org AND en.employee_id = v_emp
    ) x ON true
    WHERE v_hire IS NULL OR w.week_start + 6 >= v_hire
    ORDER BY w.week_start DESC;
END;
$function$;

revoke all on function wfo.fn_my_timesheet_weeks(date,date) from public, anon;
grant execute on function wfo.fn_my_timesheet_weeks(date,date) to authenticated;

do $postcheck$
declare v_proc regprocedure := to_regprocedure('wfo.fn_my_timesheet_weeks(date,date)');
begin
  if v_proc is null then raise exception 'WFO_MY_TS_WEEKS_POSTCHECK: function missing'; end if;
  if not (select prosecdef from pg_proc where oid = v_proc) then raise exception 'WFO_MY_TS_WEEKS_POSTCHECK: not SECURITY DEFINER'; end if;
  if not exists (select 1 from pg_proc where oid = v_proc and proconfig @> array['search_path=pg_catalog, wfo, admin, pg_temp']) then
    raise exception 'WFO_MY_TS_WEEKS_POSTCHECK: search_path is not fixed';
  end if;
  if not has_function_privilege('authenticated', v_proc, 'EXECUTE') then raise exception 'WFO_MY_TS_WEEKS_POSTCHECK: authenticated cannot execute'; end if;
  if has_function_privilege('anon', v_proc, 'EXECUTE') then raise exception 'WFO_MY_TS_WEEKS_POSTCHECK: anon can execute'; end if;
  if exists (select 1 from pg_proc p, aclexplode(p.proacl) a where p.oid = v_proc and a.grantee = 0) then
    raise exception 'WFO_MY_TS_WEEKS_POSTCHECK: PUBLIC still has execute';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';
commit;
