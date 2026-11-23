-- PROPOSED ONLY. Not applied. Adds wfo.fn_my_holidays(integer, uuid): the employee's own holiday calendar.
-- Rollback: supabase/ats-adoption/rollbacks/20261022170000_wfo_my_holidays_PROPOSED_rollback.sql
-- Verify (read-only): supabase/wfo-timesheets/14_verify_my_holidays_readonly.sql
--
-- WHY. Employees cannot read wfo_holiday / wfo_holiday_calendar: their SELECT policies admit only
-- WFO_CFG_HOLIDAY and WFO_HR_LEAVE readers. My Time's Holidays tab, the Leave tab's "Upcoming holidays" and
-- the timesheet's Absence rows need the caller's calendar, so this is one self-scoped read. Table RLS is
-- NOT loosened.
--
-- WHAT. {calendar, calendars, holidays, taken}:
--   calendar  -- p_holiday_calendar_id when given (it must be an ACTIVE calendar of the session
--                organization), else the same choice the live wfo.fn_leave_resolve_request makes: the active
--                calendar whose country is the employee's work-location country
--                (wfo_employee.work_location_id -> admin.organization_location.country_id), else the active
--                organization default (country_id null), else none (null).
--   calendars -- every active calendar of the organization, for the selector (is_mine marks the default).
--   holidays  -- ACTIVE holidays of that calendar in p_year.
--   taken     -- the dates in p_year the caller recorded holiday-kind hours on. Before the row-kinds migration
--                (20261022140000) there is no row_kind column and no holiday rows, so it is []. row_kind is read
--                through to_jsonb(e) so this file applies either way.
-- Guard: WFO_MY_LEAVE or WFO_MY_TIMESHEET READ, active employee, password gate.
begin;

do $preflight$
declare v_sig text; v_expected text; v_actual text;
begin
  if to_regprocedure('wfo.fn_my_holidays(integer,uuid)') is not null then
    raise exception 'WFO_MY_HOLIDAYS_DRIFT: wfo.fn_my_holidays(integer,uuid) already exists; inspect live state';
  end if;
  for v_sig, v_expected in select * from (values
    ('admin.fn_caller_organization_id()',      '5342a8d4de94a7019a1d296982671ef2'),
    ('admin.fn_session_must_change_password()','5c845fe8d4184246d49b00da9090aae6'),
    ('wfo.fn_current_employee_id()',           'cf5b0552817d030fc1542eac75a941a4'),
    -- The calendar choice below copies this function's; if it changed, re-read it before applying.
    ('wfo.fn_leave_resolve_request(bigint,uuid,uuid,date,date,uuid,boolean)', '91bcd2fac399d65dec600c63f743020b')
  ) as x(sig, expected)
  loop
    if to_regprocedure(v_sig) is null then raise exception 'WFO_MY_HOLIDAYS_DRIFT: missing function signature %', v_sig; end if;
    select md5(pg_get_functiondef(to_regprocedure(v_sig))) into v_actual;
    if v_actual <> v_expected then raise exception 'WFO_MY_HOLIDAYS_DRIFT: % expected md5 %, found %', v_sig, v_expected, v_actual; end if;
  end loop;
  if to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null then
    raise exception 'WFO_MY_HOLIDAYS_DRIFT: missing admin.fn_has_interface_privilege_in_org(bigint,text[],text)';
  end if;
  if (select count(distinct interface_code) from admin.application_interface where interface_code in ('WFO_MY_LEAVE','WFO_MY_TIMESHEET')) <> 2 then
    raise exception 'WFO_MY_HOLIDAYS_DRIFT: WFO_MY_LEAVE and WFO_MY_TIMESHEET must both exist';
  end if;
  if to_regclass('admin.organization_location') is null or to_regclass('admin.country') is null then
    raise exception 'WFO_MY_HOLIDAYS_DRIFT: admin.organization_location or admin.country is missing';
  end if;
  if (select count(*) from information_schema.columns where
        (table_schema = 'wfo' and table_name = 'wfo_employee' and column_name in ('work_location_id','employment_status'))
     or (table_schema = 'admin' and table_name = 'organization_location' and column_name in ('id','country_id'))
     or (table_schema = 'admin' and table_name = 'country' and column_name in ('country_id','country_name'))
     or (table_schema = 'wfo' and table_name = 'wfo_holiday_calendar' and column_name in ('holiday_calendar_id','organization_id','country_id','weekend_days','is_active'))
     or (table_schema = 'wfo' and table_name = 'wfo_holiday' and column_name in ('holiday_calendar_id','organization_id','holiday_date','holiday_name','is_optional','is_active'))
  ) <> 17 then
    raise exception 'WFO_MY_HOLIDAYS_DRIFT: an expected employee / location / country / holiday column is missing';
  end if;
end $preflight$;

CREATE FUNCTION wfo.fn_my_holidays(p_year integer, p_holiday_calendar_id uuid DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'wfo', 'admin', 'pg_temp'
AS $function$
DECLARE
    v_uid     uuid   := auth.uid();
    v_org     bigint := admin.fn_caller_organization_id();
    v_emp     uuid   := wfo.fn_current_employee_id();
    v_country bigint;
    v_default wfo.wfo_holiday_calendar;
    v_cal     wfo.wfo_holiday_calendar;
BEGIN
    IF v_uid IS NULL OR v_org IS NULL THEN
        RAISE EXCEPTION 'No active session.' USING ERRCODE = '28000';
    END IF;
    IF admin.fn_session_must_change_password() THEN
        RAISE EXCEPTION 'You must change your temporary password before using this service.'
            USING ERRCODE = '42501', HINT = 'must_change_password';
    END IF;
    IF NOT (coalesce(admin.fn_has_interface_privilege_in_org(v_org, ARRAY['WFO_MY_LEAVE'], 'READ'), false)
         OR coalesce(admin.fn_has_interface_privilege_in_org(v_org, ARRAY['WFO_MY_TIMESHEET'], 'READ'), false)) THEN
        RAISE EXCEPTION 'Not authorized to view holidays.' USING ERRCODE = '42501';
    END IF;
    IF v_emp IS NULL OR NOT EXISTS (
        SELECT 1 FROM wfo.wfo_employee e
        WHERE e.employee_id = v_emp AND e.organization_id = v_org
          AND e.employment_status IN ('active','on_leave','on_notice')
    ) THEN
        RAISE EXCEPTION 'The employee is not active in this organization.' USING ERRCODE = '42501';
    END IF;
    IF p_year IS NULL OR p_year < 2000 OR p_year > 2100 THEN
        RAISE EXCEPTION 'p_year must be between 2000 and 2100.' USING ERRCODE = '22023';
    END IF;

    -- The employee's default calendar: the same rule as wfo.fn_leave_resolve_request.
    SELECT ol.country_id INTO v_country
    FROM wfo.wfo_employee e
    JOIN admin.organization_location ol ON ol.id = e.work_location_id
    WHERE e.employee_id = v_emp AND e.organization_id = v_org;

    SELECT * INTO v_default FROM wfo.wfo_holiday_calendar c
    WHERE c.organization_id = v_org AND c.is_active AND (c.country_id = v_country OR c.country_id IS NULL)
    ORDER BY (c.country_id IS NOT NULL) DESC
    LIMIT 1;

    IF p_holiday_calendar_id IS NULL THEN
        v_cal := v_default;
    ELSE
        SELECT * INTO v_cal FROM wfo.wfo_holiday_calendar c
        WHERE c.holiday_calendar_id = p_holiday_calendar_id AND c.organization_id = v_org AND c.is_active;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'That holiday calendar is not available.' USING ERRCODE = '22023';
        END IF;
    END IF;

    RETURN jsonb_build_object(
        'calendar', CASE WHEN v_cal.holiday_calendar_id IS NULL THEN NULL ELSE jsonb_build_object(
            'holiday_calendar_id', v_cal.holiday_calendar_id,
            'name',                coalesce((SELECT co.country_name FROM admin.country co WHERE co.country_id = v_cal.country_id), 'Organization default'),
            'country_id',          v_cal.country_id,
            'weekend_days',        to_jsonb(v_cal.weekend_days)
        ) END,

        'calendars', coalesce((
            SELECT jsonb_agg(jsonb_build_object(
                'holiday_calendar_id', c.holiday_calendar_id,
                'name',                coalesce(co.country_name, 'Organization default'),
                'country_id',          c.country_id,
                'is_mine',             c.holiday_calendar_id IS NOT DISTINCT FROM v_default.holiday_calendar_id
            ) ORDER BY (c.holiday_calendar_id IS NOT DISTINCT FROM v_default.holiday_calendar_id) DESC, coalesce(co.country_name, ''))
            FROM wfo.wfo_holiday_calendar c
            LEFT JOIN admin.country co ON co.country_id = c.country_id
            WHERE c.organization_id = v_org AND c.is_active
        ), '[]'::jsonb),

        'holidays', coalesce((
            SELECT jsonb_agg(jsonb_build_object(
                'holiday_date', h.holiday_date,
                'holiday_name', h.holiday_name,
                'is_optional',  h.is_optional,
                'is_active',    h.is_active
            ) ORDER BY h.holiday_date)
            FROM wfo.wfo_holiday h
            WHERE h.organization_id = v_org AND h.holiday_calendar_id = v_cal.holiday_calendar_id AND h.is_active
              AND h.holiday_date BETWEEN make_date(p_year, 1, 1) AND make_date(p_year, 12, 31)
        ), '[]'::jsonb),

        'taken', coalesce((
            SELECT jsonb_agg(jsonb_build_object('date', x.work_date, 'hours', x.hours) ORDER BY x.work_date)
            FROM (
                SELECT e.work_date, sum(e.hours) AS hours
                FROM wfo.wfo_timesheet_entry e
                WHERE e.organization_id = v_org AND e.employee_id = v_emp
                  AND to_jsonb(e)->>'row_kind' = 'holiday'
                  AND e.work_date BETWEEN make_date(p_year, 1, 1) AND make_date(p_year, 12, 31)
                GROUP BY e.work_date
            ) x
        ), '[]'::jsonb)
    );
END;
$function$;

revoke all on function wfo.fn_my_holidays(integer,uuid) from public, anon;
grant execute on function wfo.fn_my_holidays(integer,uuid) to authenticated;

do $postcheck$
declare v_proc regprocedure := to_regprocedure('wfo.fn_my_holidays(integer,uuid)');
begin
  if v_proc is null then raise exception 'WFO_MY_HOLIDAYS_POSTCHECK: function missing'; end if;
  if not (select prosecdef from pg_proc where oid = v_proc) then raise exception 'WFO_MY_HOLIDAYS_POSTCHECK: not SECURITY DEFINER'; end if;
  if not exists (select 1 from pg_proc where oid = v_proc and proconfig @> array['search_path=pg_catalog, wfo, admin, pg_temp']) then
    raise exception 'WFO_MY_HOLIDAYS_POSTCHECK: search_path is not fixed';
  end if;
  if not has_function_privilege('authenticated', v_proc, 'EXECUTE') then raise exception 'WFO_MY_HOLIDAYS_POSTCHECK: authenticated cannot execute'; end if;
  if has_function_privilege('anon', v_proc, 'EXECUTE') then raise exception 'WFO_MY_HOLIDAYS_POSTCHECK: anon can execute'; end if;
  if exists (select 1 from pg_proc p, aclexplode(p.proacl) a where p.oid = v_proc and a.grantee = 0) then
    raise exception 'WFO_MY_HOLIDAYS_POSTCHECK: PUBLIC still has execute';
  end if;
  -- Holiday table RLS untouched: still only the configuration / HR leave readers.
  if exists (select 1 from pg_policies where schemaname = 'wfo' and tablename in ('wfo_holiday','wfo_holiday_calendar')
             and cmd = 'SELECT' and coalesce(qual, '') ilike '%WFO_MY_%') then
    raise exception 'WFO_MY_HOLIDAYS_POSTCHECK: a holiday table policy was widened to employees';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';
commit;
