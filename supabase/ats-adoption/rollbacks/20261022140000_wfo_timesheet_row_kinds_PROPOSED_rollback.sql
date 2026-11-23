-- Rollback for 20261022140000_wfo_timesheet_row_kinds_PROPOSED.sql.
-- Restores the five live function bodies byte-for-byte (md5-checked at the end), drops the row_kind
-- column and the two future-date helpers. It refuses while any entry uses a kind the legacy shape cannot
-- represent (leave, holiday, training, bench, other) or while two project-less rows share a day, because
-- the restored unique key (organization, employee, project, day) would then fail or merge them.
begin;
drop function wfo.fn_replace_timesheet_entries(uuid,jsonb);
do $preflight$
begin
  if exists (select 1 from wfo.wfo_timesheet_entry where (project_id is null and row_kind='project') or (project_id is not null and row_kind<>'project')) then
    raise exception 'WFO_TS_ROW_KIND_ROLLBACK_DRIFT: rows contain project/kind combinations that legacy schema cannot represent';
  end if;
  if exists (select 1 from wfo.wfo_timesheet_entry where row_kind not in ('project','internal')) then
    raise exception 'WFO_TS_ROW_KIND_ROLLBACK_DRIFT: leave/holiday/training/bench/other rows exist; the legacy schema cannot represent them';
  end if;
  if exists (select 1 from wfo.wfo_timesheet_entry where project_id is null
             group by organization_id, employee_id, work_date having count(*) > 1) then
    raise exception 'WFO_TS_ROW_KIND_ROLLBACK_DRIFT: two project-less rows share a day; the legacy unique key cannot hold them';
  end if;
end $preflight$;
CREATE OR REPLACE FUNCTION wfo.fn_replace_timesheet_entries(p_timesheet_id uuid, p_entries jsonb, p_org bigint, p_emp uuid)
 RETURNS numeric
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'mfin', 'pg_temp'
AS $function$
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


CREATE OR REPLACE FUNCTION wfo.fn_submit_my_timesheet(p_week_start date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare v_org bigint := admin.fn_caller_organization_id(); v_emp uuid := wfo.fn_current_employee_id(); v_ts wfo.wfo_timesheet;
begin
  if p_week_start is null or extract(isodow from p_week_start) <> 1 then raise exception 'week_start must be a Monday.' using errcode = '22023'; end if;
  if v_org is null or not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_TIMESHEET'], 'UPDATE') then
    raise exception 'Not authorized to submit timesheets.' using errcode = '42501';
  end if;
  if v_emp is null then raise exception 'No employee record for the signed-in user in the active organization.' using errcode = 'P0002'; end if;
  select * into v_ts from wfo.wfo_timesheet where organization_id = v_org and employee_id = v_emp and week_start = p_week_start for update;
  if not found then raise exception 'An empty timesheet cannot be submitted.' using errcode = '23514'; end if;
  if v_ts.status not in ('draft','rejected') then raise exception 'A % timesheet cannot be submitted.', v_ts.status using errcode = '55000'; end if;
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
    IF v_org IS NULL OR NOT admin.fn_has_interface_privilege_in_org(v_org, ARRAY['WFO_MY_TIMESHEET'], 'READ') THEN
        RAISE EXCEPTION 'Not authorized to view timesheets.' USING ERRCODE = '42501';
    END IF;
    IF v_emp IS NULL THEN
        RAISE EXCEPTION 'No employee record for the signed-in user in the active organization.'
            USING ERRCODE = 'P0002';
    END IF;

    SELECT * INTO v_ts
    FROM wfo.wfo_timesheet
    WHERE organization_id = v_org AND employee_id = v_emp AND week_start = p_week_start;

    RETURN jsonb_build_object(
        'week_start', p_week_start,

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


drop index wfo.wfo_timesheet_entry_project_day_uq;
drop index if exists wfo.wfo_timesheet_entry_nonproject_day_uq;
alter table wfo.wfo_timesheet_entry add constraint wfo_timesheet_entry_organization_id_employee_id_project_id__key unique (organization_id, employee_id, project_id, work_date);
alter table wfo.wfo_timesheet_entry drop constraint wfo_timesheet_entry_project_kind_check;
alter table wfo.wfo_timesheet_entry drop constraint wfo_timesheet_entry_row_kind_check;
alter table wfo.wfo_timesheet_entry drop column row_kind;
-- The restored bodies above no longer call the helpers.
drop function wfo.fn_timesheet_local_date(bigint,timestamptz);
drop function wfo.fn_timesheet_submit_from(date);
revoke all on function wfo.fn_my_timesheet(date) from public, anon;
revoke all on function wfo.fn_save_my_timesheet(date,jsonb,text) from public, anon;
revoke all on function wfo.fn_submit_my_timesheet(date) from public, anon;
grant execute on function wfo.fn_my_timesheet(date), wfo.fn_save_my_timesheet(date,jsonb,text), wfo.fn_submit_my_timesheet(date) to authenticated;
-- Live ACL of the re-created helper (discovery-all.csv): postgres and service_role only.
revoke all on function wfo.fn_replace_timesheet_entries(uuid,jsonb,bigint,uuid) from public, anon, authenticated;
grant execute on function wfo.fn_replace_timesheet_entries(uuid,jsonb,bigint,uuid) to service_role;
revoke all on function wfo.fn_wfo_timesheet_entry_guard() from public, anon, authenticated;

do $postcheck$
declare v_sig text; v_expected text; v_actual text;
begin
  for v_sig, v_expected in select * from (values
    ('wfo.fn_save_my_timesheet(date,jsonb,text)','835ccb094b500acb5b67c2794603ca9a'),
    ('wfo.fn_my_timesheet(date)','495550960c0a5ebbc98d42672ad0a931'),
    ('wfo.fn_submit_my_timesheet(date)','d18fcedb071035c67c8ecb8a6c32b72e'),
    ('wfo.fn_replace_timesheet_entries(uuid,jsonb,bigint,uuid)','8b6d2fa208b9ce088dc77a39e37541ec'),
    ('wfo.fn_wfo_timesheet_entry_guard()','a5ff33351e30b0355c31ace547ee36e6')
  ) as x(sig, expected)
  loop
    select md5(pg_get_functiondef(to_regprocedure(v_sig))) into v_actual;
    if v_actual is distinct from v_expected then
      raise exception 'WFO_TS_ROW_KIND_ROLLBACK_POSTCHECK: % restored with md5 %, expected %', v_sig, v_actual, v_expected;
    end if;
  end loop;
  if to_regprocedure('wfo.fn_timesheet_local_date(bigint,timestamp with time zone)') is not null
     or to_regprocedure('wfo.fn_timesheet_submit_from(date)') is not null
     or to_regprocedure('wfo.fn_replace_timesheet_entries(uuid,jsonb)') is not null then
    raise exception 'WFO_TS_ROW_KIND_ROLLBACK_POSTCHECK: a proposed function still exists';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';
commit;
