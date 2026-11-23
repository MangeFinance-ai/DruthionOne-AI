-- PROPOSED ONLY. Add row kinds and guard live self-service timesheet functions.
-- Rollback: supabase/ats-adoption/rollbacks/20261022140000_wfo_timesheet_row_kinds_PROPOSED_rollback.sql
-- Verify (read-only): supabase/wfo-timesheets/09_verify_timesheet_row_kinds_readonly.sql
--
-- FUTURE DATES (added on top of the row kinds, because this file already replaces every function the
-- rule has to live in):
--   * "Today" is the current date in the organization's time zone (admin.organization.time_zone,
--     'Asia/Kolkata' when null or unrecognised): wfo.fn_timesheet_local_date.
--   * Work hours (every kind except leave and holiday) are refused on any date after today, by the
--     entry guard, so no path -- save, a future helper, a direct insert -- can store them. A future
--     week can still be saved as a draft; it simply holds no future work hours.
--   * Submit is refused before the last working day of the week (Friday for now; the holiday
--     calendar's weekend_days later): wfo.fn_timesheet_submit_from. Submit also re-checks that the
--     sheet holds no future work hours, for drafts saved before this guard existed.
--   * fn_my_timesheet returns `today` and `submit_from`, so the screen disables the same cells and the
--     same button the server refuses.
-- Both helpers are internal: EXECUTE is revoked from PUBLIC, anon and authenticated, and only the
-- SECURITY DEFINER functions below call them with the session's organization.
begin;
do $preflight$
declare v_name text; v_sig text; v_expected text; v_actual text;
begin
  for v_name, v_sig, v_expected in select * from (values
    ('fn_save_my_timesheet','wfo.fn_save_my_timesheet(date,jsonb,text)','835ccb094b500acb5b67c2794603ca9a'),
    ('fn_my_timesheet','wfo.fn_my_timesheet(date)','495550960c0a5ebbc98d42672ad0a931'),
    ('fn_submit_my_timesheet','wfo.fn_submit_my_timesheet(date)','d18fcedb071035c67c8ecb8a6c32b72e'),
    ('fn_replace_timesheet_entries','wfo.fn_replace_timesheet_entries(uuid,jsonb,bigint,uuid)','8b6d2fa208b9ce088dc77a39e37541ec'),
    ('fn_wfo_timesheet_entry_guard','wfo.fn_wfo_timesheet_entry_guard()','a5ff33351e30b0355c31ace547ee36e6')
  ) as x(name,sig,expected)
  loop
    if to_regprocedure(v_sig) is null then raise exception 'WFO_TS_ROW_KIND_DRIFT: missing function signature %', v_sig; end if;
    execute format('select md5(pg_get_functiondef(%L::regprocedure))', v_sig) into v_actual;
    if v_actual <> v_expected then raise exception 'WFO_TS_ROW_KIND_DRIFT: % signature % expected md5 %, found %',v_name,v_sig,v_expected,v_actual; end if;
  end loop;
  if to_regprocedure('wfo.fn_timesheet_local_date(bigint,timestamp with time zone)') is not null
     or to_regprocedure('wfo.fn_timesheet_submit_from(date)') is not null then
    raise exception 'WFO_TS_ROW_KIND_DRIFT: a future-date helper already exists; inspect live state';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema='admin' and table_name='organization' and column_name='time_zone') then
    raise exception 'WFO_TS_ROW_KIND_DRIFT: admin.organization.time_zone is missing';
  end if;
  if (select count(*) from pg_trigger where tgrelid = 'wfo.wfo_timesheet_entry'::regclass and not tgisinternal
      and tgname in ('trg_wfo_timesheet_entry_guard','trg_wfo_timesheet_entry_stamp_audit','trg_wfo_timesheet_entry_total')) <> 3 then
    raise exception 'WFO_TS_ROW_KIND_DRIFT: the three wfo_timesheet_entry triggers (guard, stamp_audit, total) are not all present';
  end if;
  if exists (select 1 from information_schema.columns where table_schema='wfo' and table_name='wfo_timesheet_entry' and column_name='row_kind') then
    raise exception 'WFO_TS_ROW_KIND_DRIFT: row_kind already exists; inspect live state';
  end if;
  -- No uniqueness is added for project-less rows: My Timesheet lets an employee log several Internal /
  -- Training / Other lines on one day (each with its own work summary), and live data already does.
  -- Project rows stay one-per-project-per-day (the screen offers each assigned project once).
  if exists (select 1 from wfo.wfo_timesheet_entry where project_id is not null
             group by organization_id, employee_id, work_date, project_id having count(*) > 1) then
    raise exception 'WFO_TS_ROW_KIND_DATA_DRIFT: duplicate project entries exist for an employee, day and project; reconcile before adding the project-row uniqueness';
  end if;
end $preflight$;

alter table wfo.wfo_timesheet_entry add column row_kind text;
-- The backfill is a one-time data fill, not a user edit. The entry triggers must not run on it: the guard
-- refuses ANY update to an entry on a submitted/approved sheet ("A approved timesheet is locked"), the audit
-- stamp would overwrite who-last-changed-it with no session user, and the total trigger would rewrite every
-- header. Disabled only for this statement, inside this transaction, and re-enabled immediately (postcheck
-- confirms all three are enabled again).
alter table wfo.wfo_timesheet_entry disable trigger trg_wfo_timesheet_entry_guard;
alter table wfo.wfo_timesheet_entry disable trigger trg_wfo_timesheet_entry_stamp_audit;
alter table wfo.wfo_timesheet_entry disable trigger trg_wfo_timesheet_entry_total;
update wfo.wfo_timesheet_entry set row_kind = case when project_id is null then 'internal' else 'project' end;
alter table wfo.wfo_timesheet_entry enable trigger trg_wfo_timesheet_entry_guard;
alter table wfo.wfo_timesheet_entry enable trigger trg_wfo_timesheet_entry_stamp_audit;
alter table wfo.wfo_timesheet_entry enable trigger trg_wfo_timesheet_entry_total;
alter table wfo.wfo_timesheet_entry alter column row_kind set not null;
alter table wfo.wfo_timesheet_entry add constraint wfo_timesheet_entry_row_kind_check
  check (row_kind in ('project','internal','leave','holiday','training','bench','other'));
alter table wfo.wfo_timesheet_entry add constraint wfo_timesheet_entry_project_kind_check
  check ((project_id is null and row_kind <> 'project') or (project_id is not null and row_kind = 'project'));
alter table wfo.wfo_timesheet_entry drop constraint if exists wfo_timesheet_entry_organization_id_employee_id_project_id__key;
create unique index wfo_timesheet_entry_project_day_uq on wfo.wfo_timesheet_entry(organization_id, employee_id, work_date, project_id) where project_id is not null;

-- Internal: the calendar date "now" falls on in an organization. An unrecognised stored zone falls back
-- to Asia/Kolkata rather than blocking every timesheet in the organization.
CREATE FUNCTION wfo.fn_timesheet_local_date(p_org bigint, p_at timestamptz)
 RETURNS date
 LANGUAGE plpgsql
 STABLE
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'wfo', 'admin', 'pg_temp'
AS $function$
DECLARE
    v_tz text;
BEGIN
    SELECT nullif(btrim(o.time_zone), '') INTO v_tz FROM admin.organization o WHERE o.organization_id = p_org;
    BEGIN
        RETURN (p_at AT TIME ZONE coalesce(v_tz, 'Asia/Kolkata'))::date;
    EXCEPTION WHEN invalid_parameter_value THEN
        RETURN (p_at AT TIME ZONE 'Asia/Kolkata')::date;
    END;
END;
$function$;

-- Internal: the first day a week may be submitted -- its last working day. Friday until the holiday
-- calendar's weekend_days is wired in; this is the one place that changes then.
CREATE FUNCTION wfo.fn_timesheet_submit_from(p_week_start date)
 RETURNS date
 LANGUAGE sql
 IMMUTABLE
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
    SELECT p_week_start + 4;
$function$;

DROP FUNCTION wfo.fn_replace_timesheet_entries(uuid,jsonb,bigint,uuid);
CREATE FUNCTION wfo.fn_replace_timesheet_entries(p_timesheet_id uuid, p_entries jsonb)
 RETURNS numeric
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'mfin', 'pg_temp'
AS $function$
DECLARE
    v_uid uuid := auth.uid();
    v_org bigint := admin.fn_caller_organization_id();
    v_emp uuid := wfo.fn_current_employee_id();
    v_e           record;
    v_billable    boolean;
    v_total_hours numeric := 0;
BEGIN
    IF v_uid IS NULL OR v_org IS NULL OR v_emp IS NULL THEN RAISE EXCEPTION 'Active employee session required.' USING ERRCODE='42501'; END IF;
    IF admin.fn_session_must_change_password() THEN RAISE EXCEPTION 'You must change your temporary password before using this service.' USING ERRCODE='42501', HINT='must_change_password'; END IF;
    IF NOT admin.fn_has_interface_privilege_in_org(v_org, ARRAY['WFO_MY_TIMESHEET'], 'UPDATE') THEN RAISE EXCEPTION 'Not authorized to save timesheets.' USING ERRCODE='42501'; END IF;
    IF NOT EXISTS (SELECT 1 FROM wfo.wfo_employee e WHERE e.employee_id=v_emp AND e.organization_id=v_org AND e.employment_status IN ('active','on_leave','on_notice')) THEN RAISE EXCEPTION 'The employee is not active in this organization.' USING ERRCODE='42501'; END IF;
    DELETE FROM wfo.wfo_timesheet_entry WHERE timesheet_id = p_timesheet_id AND organization_id=v_org AND employee_id=v_emp;

    IF p_entries IS NOT NULL AND jsonb_array_length(p_entries) > 0 THEN
        FOR v_e IN
            SELECT *
            FROM jsonb_to_recordset(p_entries) AS x(
                project_id  uuid,
                row_kind    text,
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
                WHERE pr.id = v_e.project_id AND pr.organization_id = v_org;
                IF NOT FOUND THEN v_billable := false; END IF;
            END IF;

            INSERT INTO wfo.wfo_timesheet_entry (
                timesheet_id, organization_id, employee_id,
                project_id, row_kind, work_date, hours, description, is_billable
            ) VALUES (
                p_timesheet_id, v_org, v_emp,
                v_e.project_id, COALESCE(v_e.row_kind, CASE WHEN v_e.project_id IS NULL THEN 'internal' ELSE 'project' END), v_e.work_date, v_e.hours, v_e.description, v_billable
            );

            v_total_hours := v_total_hours + COALESCE(v_e.hours, 0);
        END LOOP;
    END IF;

    RETURN v_total_hours;
END;
$function$;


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

    -- Work hours never land on a future date (organization time zone). Leave and holiday rows may.
    IF NEW.row_kind NOT IN ('leave','holiday')
       AND NEW.work_date > wfo.fn_timesheet_local_date(NEW.organization_id, now()) THEN
        RAISE EXCEPTION 'You can''t record work hours for a future date (%).', to_char(NEW.work_date, 'Dy FMDD Mon')
            USING ERRCODE = '23514';
    END IF;

    IF NEW.description IS NULL OR btrim(NEW.description) = '' THEN RAISE EXCEPTION 'Work summary required.' USING ERRCODE = '23514'; END IF;
    IF (NEW.project_id IS NULL AND NEW.row_kind = 'project') OR (NEW.project_id IS NOT NULL AND NEW.row_kind <> 'project') THEN RAISE EXCEPTION 'Project rows require a project; non-project rows cannot reference a project.' USING ERRCODE = '23514'; END IF;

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
        RAISE EXCEPTION 'No employee record found for the signed-in user.' USING ERRCODE = 'P0002';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM wfo.wfo_employee e WHERE e.employee_id = v_emp AND e.organization_id = v_org AND e.employment_status IN ('active','on_leave','on_notice')) THEN
        RAISE EXCEPTION 'The employee is not active in this organization.' USING ERRCODE = '42501';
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
    v_total_hours := wfo.fn_replace_timesheet_entries(v_ts.timesheet_id, p_entries);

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


CREATE OR REPLACE FUNCTION wfo.fn_submit_my_timesheet(p_week_start date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare v_org bigint := admin.fn_caller_organization_id(); v_emp uuid := wfo.fn_current_employee_id(); v_ts wfo.wfo_timesheet;
        v_today date; v_future date;
begin
  if p_week_start is null or extract(isodow from p_week_start) <> 1 then raise exception 'week_start must be a Monday.' using errcode = '22023'; end if;
  if admin.fn_session_must_change_password() then raise exception 'You must change your temporary password before using this service.' using errcode='42501', hint='must_change_password'; end if;
  if v_org is null or not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_TIMESHEET'], 'UPDATE') then
    raise exception 'Not authorized to submit timesheets.' using errcode = '42501';
  end if;
  if v_emp is null then raise exception 'No employee record for the signed-in user in the active organization.' using errcode = 'P0002'; end if;
  if not exists (select 1 from wfo.wfo_employee e where e.employee_id=v_emp and e.organization_id=v_org and e.employment_status in ('active','on_leave','on_notice')) then raise exception 'The employee is not active in this organization.' using errcode='42501'; end if;
  select * into v_ts from wfo.wfo_timesheet where organization_id = v_org and employee_id = v_emp and week_start = p_week_start for update;
  if not found then raise exception 'An empty timesheet cannot be submitted.' using errcode = '23514'; end if;
  if v_ts.status not in ('draft','rejected') then raise exception 'A % timesheet cannot be submitted.', v_ts.status using errcode = '55000'; end if;
  v_today := wfo.fn_timesheet_local_date(v_org, now());
  if v_today < wfo.fn_timesheet_submit_from(p_week_start) then
    raise exception 'You can submit this week from %.', to_char(wfo.fn_timesheet_submit_from(p_week_start), 'Dy FMDD Mon') using errcode = '55000';
  end if;
  -- A draft saved before the entry guard existed may still hold future work hours.
  select min(e.work_date) into v_future from wfo.wfo_timesheet_entry e
   where e.timesheet_id = v_ts.timesheet_id and e.row_kind not in ('leave','holiday') and e.work_date > v_today;
  if v_future is not null then
    raise exception 'You can''t record work hours for a future date (%).', to_char(v_future, 'Dy FMDD Mon') using errcode = '23514';
  end if;
  if not exists (select 1 from wfo.wfo_timesheet_entry where timesheet_id = v_ts.timesheet_id) then
    raise exception 'An empty timesheet cannot be submitted.' using errcode = '23514';
  end if;
  if v_ts.status = 'rejected' then update wfo.wfo_timesheet set status = 'draft' where timesheet_id = v_ts.timesheet_id; end if;
  update wfo.wfo_timesheet set status = 'submitted' where timesheet_id = v_ts.timesheet_id;
  return wfo.fn_my_timesheet(p_week_start);
end $function$;


CREATE OR REPLACE FUNCTION wfo.fn_my_timesheet(p_week_start date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'mfin', 'pg_temp'
AS $function$
DECLARE
    v_org bigint := admin.fn_caller_organization_id();
    v_emp uuid   := wfo.fn_current_employee_id();
    v_ts  wfo.wfo_timesheet;
BEGIN
    IF p_week_start IS NULL OR extract(isodow FROM p_week_start) <> 1 THEN
        RAISE EXCEPTION 'week_start must be a Monday.' USING ERRCODE = '22023';
    END IF;
    IF admin.fn_session_must_change_password() THEN RAISE EXCEPTION 'You must change your temporary password before using this service.' USING ERRCODE = '42501', HINT = 'must_change_password'; END IF;
    IF v_org IS NULL OR NOT admin.fn_has_interface_privilege_in_org(v_org, ARRAY['WFO_MY_TIMESHEET'], 'READ') THEN
        RAISE EXCEPTION 'Not authorized to view timesheets.' USING ERRCODE = '42501';
    END IF;
    IF v_emp IS NULL THEN RAISE EXCEPTION 'No employee record for the signed-in user in the active organization.' USING ERRCODE = 'P0002'; END IF;
    IF NOT EXISTS (SELECT 1 FROM wfo.wfo_employee e WHERE e.employee_id = v_emp AND e.organization_id = v_org AND e.employment_status IN ('active','on_leave','on_notice')) THEN RAISE EXCEPTION 'The employee is not active in this organization.' USING ERRCODE = '42501'; END IF;

    SELECT * INTO v_ts
    FROM wfo.wfo_timesheet
    WHERE organization_id = v_org AND employee_id = v_emp AND week_start = p_week_start;

    RETURN jsonb_build_object(
        'week_start', p_week_start,
        'today',       wfo.fn_timesheet_local_date(v_org, now()),
        'submit_from', wfo.fn_timesheet_submit_from(p_week_start),

        'timesheet', CASE WHEN v_ts.timesheet_id IS NULL THEN NULL ELSE jsonb_build_object(
            'timesheet_id',    v_ts.timesheet_id,
            'status',          v_ts.status,
            'total_hours',     v_ts.total_hours,
            'note',            v_ts.note,
            'submitted_at',    v_ts.submitted_at,
            'decided_at',      v_ts.decided_at,
            'rejection_reason',v_ts.rejection_reason,
            'revision_number', v_ts.revision_number,
            'editable',        v_ts.status IN ('draft','rejected')
        ) END,

        'entries', COALESCE((
            SELECT jsonb_agg(
                jsonb_build_object(
                    'entry_id',    e.entry_id,
                    'project_id',  e.project_id,
                    'row_kind',    e.row_kind,
                    'project_code', COALESCE(pr.project_code, 'INTERNAL'),
                    'project_name', COALESCE(pr.project_name, 'Internal / Administrative'),
                    'work_date',   e.work_date,
                    'hours',       e.hours,
                    'description', e.description,
                    'is_billable', e.is_billable
                ) ORDER BY e.work_date, COALESCE(pr.project_code, 'INTERNAL')
            )
            FROM wfo.wfo_timesheet_entry e
            LEFT JOIN mfin.project pr
                ON pr.id = e.project_id
               AND pr.organization_id = e.organization_id
            WHERE e.timesheet_id = v_ts.timesheet_id
        ), '[]'::jsonb),

        'assigned_projects', (
            SELECT jsonb_agg(row ORDER BY row->>'sort_key')
            FROM (
                SELECT jsonb_build_object(
                    'project_id',   NULL,
                    'project_code', 'INTERNAL',
                    'project_name', 'Internal / Administrative',
                    'client_name',  NULL,
                    'is_billable',  false
                ) || jsonb_build_object('sort_key', '0_INTERNAL') AS row

                UNION ALL

                SELECT jsonb_build_object(
                    'project_id',   a.project_id,
                    'project_code', a.project_code,
                    'project_name', a.project_name,
                    'client_name',  a.client_name,
                    'is_billable',  a.billable
                ) || jsonb_build_object('sort_key', '1_' || a.project_code) AS row
                FROM (
                    SELECT DISTINCT ON (pr.id)
                        pr.id          AS project_id,
                        pr.project_code,
                        pr.project_name,
                        c.customer_name AS client_name,
                        ep.is_billable AND (pr.billing_type_code IS NOT NULL) AS billable
                    FROM wfo.wfo_employee_project ep
                    JOIN mfin.project pr
                        ON pr.id = ep.project_id
                       AND pr.organization_id = ep.organization_id
                    LEFT JOIN mfin.customer c ON c.id = pr.customer_id
                    WHERE ep.organization_id = v_org
                      AND ep.employee_id = v_emp
                      AND ep.status <> 'cancelled'
                      AND pr.lifecycle_status_code <> 'CANCELLED'
                      AND ep.start_date <= p_week_start + 6
                      AND (ep.end_date IS NULL OR ep.end_date >= p_week_start)
                    ORDER BY pr.id, ep.start_date DESC
                ) a
            ) sub
        ),

        'history', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'event_type',      h.event_type,
                'from_status',     h.from_status,
                'to_status',       h.to_status,
                'revision_number', h.revision_number,
                'reason',          h.reason,
                'occurred_at',     h.occurred_at
            ) ORDER BY h.occurred_at)
            FROM wfo.wfo_timesheet_history h
            WHERE h.timesheet_id = v_ts.timesheet_id
        ), '[]'::jsonb)
    );
END;
$function$;



revoke all on function wfo.fn_my_timesheet(date) from public, anon;
revoke all on function wfo.fn_save_my_timesheet(date,jsonb,text) from public, anon;
revoke all on function wfo.fn_submit_my_timesheet(date) from public, anon;
revoke all on function wfo.fn_replace_timesheet_entries(uuid,jsonb) from public, anon, authenticated;
revoke all on function wfo.fn_wfo_timesheet_entry_guard() from public, anon, authenticated;
revoke all on function wfo.fn_timesheet_local_date(bigint,timestamptz) from public, anon, authenticated;
revoke all on function wfo.fn_timesheet_submit_from(date) from public, anon, authenticated;
grant execute on function wfo.fn_my_timesheet(date) to authenticated;
grant execute on function wfo.fn_save_my_timesheet(date,jsonb,text) to authenticated;
grant execute on function wfo.fn_submit_my_timesheet(date) to authenticated;

do $postcheck$
declare v_sig text;
begin
  foreach v_sig in array array['wfo.fn_my_timesheet(date)','wfo.fn_save_my_timesheet(date,jsonb,text)','wfo.fn_submit_my_timesheet(date)',
                               'wfo.fn_replace_timesheet_entries(uuid,jsonb)','wfo.fn_wfo_timesheet_entry_guard()',
                               'wfo.fn_timesheet_local_date(bigint,timestamp with time zone)','wfo.fn_timesheet_submit_from(date)']
  loop
    if to_regprocedure(v_sig) is null then raise exception 'WFO_TS_ROW_KIND_POSTCHECK: % missing', v_sig; end if;
    if not (select prosecdef and proconfig is not null from pg_proc where oid = to_regprocedure(v_sig)) then
      raise exception 'WFO_TS_ROW_KIND_POSTCHECK: % is not SECURITY DEFINER with a fixed search_path', v_sig;
    end if;
    if has_function_privilege('anon', to_regprocedure(v_sig), 'EXECUTE')
       or exists (select 1 from pg_proc p, aclexplode(p.proacl) a where p.oid = to_regprocedure(v_sig) and a.grantee = 0) then
      raise exception 'WFO_TS_ROW_KIND_POSTCHECK: % is executable by anon or PUBLIC', v_sig;
    end if;
  end loop;
  foreach v_sig in array array['wfo.fn_my_timesheet(date)','wfo.fn_save_my_timesheet(date,jsonb,text)','wfo.fn_submit_my_timesheet(date)'] loop
    if not has_function_privilege('authenticated', to_regprocedure(v_sig), 'EXECUTE') then
      raise exception 'WFO_TS_ROW_KIND_POSTCHECK: authenticated cannot execute %', v_sig;
    end if;
  end loop;
  foreach v_sig in array array['wfo.fn_replace_timesheet_entries(uuid,jsonb)','wfo.fn_wfo_timesheet_entry_guard()',
                               'wfo.fn_timesheet_local_date(bigint,timestamp with time zone)','wfo.fn_timesheet_submit_from(date)'] loop
    if has_function_privilege('authenticated', to_regprocedure(v_sig), 'EXECUTE') then
      raise exception 'WFO_TS_ROW_KIND_POSTCHECK: internal % is executable by authenticated', v_sig;
    end if;
  end loop;
  if (select count(*) from pg_trigger where tgrelid = 'wfo.wfo_timesheet_entry'::regclass and not tgisinternal
      and tgname in ('trg_wfo_timesheet_entry_guard','trg_wfo_timesheet_entry_stamp_audit','trg_wfo_timesheet_entry_total')
      and tgenabled = 'O') <> 3 then
    raise exception 'WFO_TS_ROW_KIND_POSTCHECK: an entry trigger was left disabled';
  end if;
  if (select count(*) from wfo.wfo_timesheet_entry where row_kind is null) > 0 then
    raise exception 'WFO_TS_ROW_KIND_POSTCHECK: entries without a row kind';
  end if;
  if wfo.fn_timesheet_local_date(null, timestamptz '2026-10-22 18:00:00+00') <> date '2026-10-22'
     or wfo.fn_timesheet_local_date(null, timestamptz '2026-10-22 18:30:00+00') <> date '2026-10-23' then
    raise exception 'WFO_TS_ROW_KIND_POSTCHECK: Asia/Kolkata day boundary is wrong';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';
commit;
