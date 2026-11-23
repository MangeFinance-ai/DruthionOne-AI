-- PROPOSED -- NOT APPLIED. Round 4, item F (file 67): the timesheet Absence rules and data. Records itself as 20261112279000 (name timesheet_absence_rules). Apply AFTER file 65 (it reads wfo_leave_type.requires_approval) and file 64.
-- WHY A NEW FILE AND NOT AN EDIT OF 61: file 61 is applied BEFORE file 65, and requires_approval does not exist until 65. The leave_request_id link (the other half of item F) IS in 61 and 62, edited in place.
-- REPLACES THREE functions with file 61's text (guards: prosrc md5 of file 61's bodies; the saved copies are in wfo.c67_backup):
--   fn_replace_timesheet_entries  df9011d4: a leave row of a type that NEEDS APPROVAL is refused on save unless an approved request of that type covers its day: "This leave type needs approval. Request it first." (23514, hint leave_needs_approval).
--   fn_submit_my_timesheet        1c5d81f0: the same refusal at submit (the balance check of file 61 still runs for types that need none).
--   fn_my_timesheet               ad14e288: each leave type now carries requires_approval; a new key week_holidays lists the week's public holidays on the employee's own calendar.
-- A holiday row (row_kind 'holiday') is unchanged: hours editable, no balance, no deduction. A leave row for a type with requires_approval = false and balance deducts hours / 8 days when the sheet is approved (file 61).
begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112279000') then raise exception 'TSABS_DRIFT: ledger row 20261112279000 already exists; this file is already applied. Nothing was changed.'; end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112277000') then raise exception 'TSABS_DRIFT: file 65 (ledger 20261112277000) is not applied; apply it first. Nothing was changed.'; end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112272000') then raise exception 'TSABS_DRIFT: file 61 is not applied. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_leave_employee_country(bigint,uuid)') is null then raise exception 'TSABS_DRIFT: file 64 helper is missing. Nothing was changed.'; end if;
  if to_regclass('wfo.c67_backup') is not null then raise exception 'TSABS_DRIFT: wfo.c67_backup already exists. Nothing was changed.'; end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_replace_timesheet_entries(uuid,jsonb)')) is distinct from 'df9011d4a7ae447bb9c4523e35c4e16e' then
    raise exception 'TSABS_DRIFT: wfo.fn_replace_timesheet_entries(uuid,jsonb) is not file 61''s body (prosrc md5 df9011d4a7ae447bb9c4523e35c4e16e). Apply file 61 first. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_submit_my_timesheet(date)')) is distinct from '1c5d81f00d01a8a0622115a87b6277cf' then
    raise exception 'TSABS_DRIFT: wfo.fn_submit_my_timesheet(date) is not file 61''s body (prosrc md5 1c5d81f00d01a8a0622115a87b6277cf). Apply file 61 first. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_my_timesheet(date)')) is distinct from 'ad14e2884b88450eb8479019489ce4b7' then
    raise exception 'TSABS_DRIFT: wfo.fn_my_timesheet(date) is not file 61''s body (prosrc md5 ad14e2884b88450eb8479019489ce4b7). Apply file 61 first. Nothing was changed.';
  end if;
end $preflight$;

create table wfo.c67_backup (name text primary key, def text not null);
revoke all on table wfo.c67_backup from public, anon, authenticated;
insert into wfo.c67_backup select s, pg_get_functiondef(to_regprocedure(s)) from unnest(array['wfo.fn_replace_timesheet_entries(uuid,jsonb)', 'wfo.fn_submit_my_timesheet(date)', 'wfo.fn_my_timesheet(date)']) s;

create or replace function wfo.fn_replace_timesheet_entries(p_timesheet_id uuid, p_entries jsonb) returns numeric
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
DECLARE
    v_uid uuid := auth.uid();
    v_org bigint := admin.fn_caller_organization_id();
    v_emp uuid := wfo.fn_current_employee_id();
    v_e           record;
    v_billable    boolean;
    v_total_hours numeric := 0;
    v_req_id      uuid;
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
                project_id    uuid,
                row_kind      text,
                work_date     date,
                hours         numeric,
                description   text,
                leave_type_id uuid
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

            -- File 61: a leave row names its leave type (an active type of this organization); other rows never carry one.
            IF v_e.row_kind = 'leave' THEN
                IF v_e.leave_type_id IS NULL OR NOT EXISTS (SELECT 1 FROM wfo.wfo_leave_type lt WHERE lt.leave_type_id = v_e.leave_type_id AND lt.organization_id = v_org AND lt.is_active) THEN
                    RAISE EXCEPTION 'Choose the leave type for each absence row.' USING ERRCODE='23514';
                END IF;
                -- File 67: a type that needs approval is only recorded on a day an APPROVED request of that type covers; otherwise the person is sent to the request form.
                IF EXISTS (SELECT 1 FROM wfo.wfo_leave_type lt WHERE lt.leave_type_id = v_e.leave_type_id AND lt.requires_approval)
                   AND NOT EXISTS (SELECT 1 FROM wfo.wfo_leave_request r WHERE r.organization_id = v_org AND r.employee_id = v_emp AND r.leave_type_id = v_e.leave_type_id AND r.status = 'approved' AND v_e.work_date BETWEEN r.start_date AND r.end_date) THEN
                    RAISE EXCEPTION '%', 'This leave type needs approval. Request it first.' USING ERRCODE='23514', HINT='leave_needs_approval';
                END IF;
            ELSE
                v_e.leave_type_id := NULL;
            END IF;

            -- 11 Nov: a leave row remembers the approved request that covers its day (so cancelling that request removes it). Derived here, never taken from the client.
            v_req_id := NULL;
            IF v_e.row_kind = 'leave' THEN
                SELECT r.leave_request_id INTO v_req_id FROM wfo.wfo_leave_request r
                 WHERE r.organization_id = v_org AND r.employee_id = v_emp AND r.leave_type_id = v_e.leave_type_id AND r.status = 'approved' AND v_e.work_date BETWEEN r.start_date AND r.end_date
                 ORDER BY r.start_date LIMIT 1;
            END IF;

            INSERT INTO wfo.wfo_timesheet_entry (
                timesheet_id, organization_id, employee_id,
                project_id, row_kind, work_date, hours, description, is_billable, leave_type_id, leave_request_id
            ) VALUES (
                p_timesheet_id, v_org, v_emp,
                v_e.project_id, COALESCE(v_e.row_kind, CASE WHEN v_e.project_id IS NULL THEN 'internal' ELSE 'project' END), v_e.work_date, v_e.hours, v_e.description, v_billable, v_e.leave_type_id, v_req_id
            );

            v_total_hours := v_total_hours + COALESCE(v_e.hours, 0);
        END LOOP;
    END IF;

    RETURN v_total_hours;
END;
$f$;

create or replace function wfo.fn_submit_my_timesheet(p_week_start date) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare v_org bigint := admin.fn_caller_organization_id(); v_emp uuid := wfo.fn_current_employee_id(); v_ts wfo.wfo_timesheet;
        v_today date; v_future date; v_short record;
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
  -- File 67: the same refusal at submit time, for a draft saved before it existed or edited another way.
  if exists (select 1 from wfo.wfo_timesheet_entry e join wfo.wfo_leave_type lt on lt.leave_type_id = e.leave_type_id
              where e.timesheet_id = v_ts.timesheet_id and e.row_kind = 'leave' and lt.requires_approval
                and not exists (select 1 from wfo.wfo_leave_request r where r.organization_id = v_org and r.employee_id = v_emp and r.leave_type_id = e.leave_type_id and r.status = 'approved' and e.work_date between r.start_date and r.end_date)) then
    raise exception 'This leave type needs approval. Request it first.' using errcode = '23514', hint = 'leave_needs_approval';
  end if;
  -- File 61 (addendum item 11): leave lines that no approved request covers may not exceed the available balance, unless the policy allows a negative balance.
  select s.leave_type_name, s.available, s.used into v_short from wfo.fn_timesheet_leave_shortfall(v_ts.timesheet_id) s order by s.leave_type_name limit 1;
  if found then
    raise exception 'You don''t have enough % for this week. Available: % days. This sheet uses % days. Request leave and get it approved first, then submit.',
      v_short.leave_type_name, wfo.fn_timesheet_days_text(v_short.available), wfo.fn_timesheet_days_text(v_short.used) using errcode = '23514', hint = 'leave_balance';
  end if;
  if v_ts.status = 'rejected' then update wfo.wfo_timesheet set status = 'draft' where timesheet_id = v_ts.timesheet_id; end if;
  update wfo.wfo_timesheet set status = 'submitted' where timesheet_id = v_ts.timesheet_id;
  return wfo.fn_my_timesheet(p_week_start);
end 
$f$;

create or replace function wfo.fn_my_timesheet(p_week_start date) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
DECLARE
    v_org bigint := admin.fn_caller_organization_id();
    v_emp uuid   := wfo.fn_current_employee_id();
    v_ts  wfo.wfo_timesheet;
    v_today date;
    v_in_window boolean;
    v_pay_locked boolean;
    v_locked text;
    v_assigned jsonb;
    v_types jsonb := '[]'::jsonb;
    v_lt record;
    v_res record;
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

    v_today := wfo.fn_timesheet_local_date(v_org, now());
    v_in_window := wfo.fn_timesheet_in_reopen_window(v_org, p_week_start, v_today);
    v_pay_locked := wfo.fn_timesheet_pay_period_locked(v_org, p_week_start);
    -- Why a submitted or approved week cannot be reopened by its owner (null when it can, or when the week is still editable).
    v_locked := CASE WHEN v_ts.timesheet_id IS NULL OR v_ts.status NOT IN ('submitted','approved') THEN NULL
                     WHEN v_pay_locked THEN 'PAY_PERIOD_APPROVED'
                     WHEN NOT v_in_window THEN 'OUTSIDE_WINDOW'
                     ELSE NULL END;

    v_assigned := (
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
    );

    -- Leave types of the organization with the balance available for this week (the same rule as a leave request: fn_leave_resolve_request).
    FOR v_lt IN SELECT lt.leave_type_id, lt.leave_type_code, lt.leave_type_name, lt.is_paid, lt.requires_approval FROM wfo.wfo_leave_type lt WHERE lt.organization_id = v_org AND lt.is_active ORDER BY lt.leave_type_name LOOP
        BEGIN
            SELECT * INTO v_res FROM wfo.fn_leave_resolve_request(v_org, v_emp, v_lt.leave_type_id, p_week_start, p_week_start + 6, NULL, false);
        EXCEPTION WHEN OTHERS THEN
            BEGIN
                SELECT * INTO v_res FROM wfo.fn_leave_resolve_request(v_org, v_emp, v_lt.leave_type_id, p_week_start, p_week_start, NULL, false);
            EXCEPTION WHEN OTHERS THEN
                v_types := v_types || jsonb_build_array(jsonb_build_object('leave_type_id', v_lt.leave_type_id, 'leave_type_code', v_lt.leave_type_code, 'leave_type_name', v_lt.leave_type_name,
                    'is_paid', v_lt.is_paid, 'requires_approval', v_lt.requires_approval, 'available', NULL, 'allow_negative', NULL, 'unavailable_reason', SQLERRM));
                CONTINUE;
            END;
        END;
        v_types := v_types || jsonb_build_array(jsonb_build_object('leave_type_id', v_lt.leave_type_id, 'leave_type_code', v_lt.leave_type_code, 'leave_type_name', v_lt.leave_type_name,
            'is_paid', v_lt.is_paid, 'requires_approval', v_lt.requires_approval, 'available', v_res.o_available, 'allow_negative', v_res.o_allow_negative, 'unavailable_reason', NULL));
    END LOOP;

    RETURN jsonb_build_object(
        'week_start', p_week_start,
        'today',       v_today,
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
            'editable',        v_ts.status IN ('draft','rejected'),
            'can_resubmit',    v_ts.status IN ('submitted','approved') AND v_locked IS NULL,
            'locked_reason',   v_locked
        ) END,

        'entries', COALESCE((
            SELECT jsonb_agg(
                jsonb_build_object(
                    'entry_id',    e.entry_id,
                    'project_id',  e.project_id,
                    'row_kind',    e.row_kind,
                    'leave_type_id', e.leave_type_id,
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

        'assigned_projects', v_assigned,

        -- Assigned projects that are not already a row on this sheet (Internal is always offered separately). Empty when the employee has no assignment.
        'available_projects', COALESCE((
            SELECT jsonb_agg(p ORDER BY p->>'project_code')
            FROM jsonb_array_elements(v_assigned) p
            WHERE p->>'project_id' IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM wfo.wfo_timesheet_entry e WHERE e.timesheet_id = v_ts.timesheet_id AND e.project_id = (p->>'project_id')::uuid)
        ), '[]'::jsonb),

        'leave_types', v_types,

        -- File 67: public holidays of this week on the employee's own calendar (the country the leave rules use: work location, legal entity, organization), for the Add absence list.
        'week_holidays', COALESCE((
            SELECT jsonb_agg(jsonb_build_object('holiday_date', h.holiday_date, 'holiday_name', h.holiday_name) ORDER BY h.holiday_date)
            FROM wfo.wfo_holiday h
            WHERE h.organization_id = v_org AND h.is_active AND NOT h.is_optional AND h.holiday_date BETWEEN p_week_start AND p_week_start + 6
              AND h.holiday_calendar_id = (SELECT c.holiday_calendar_id FROM wfo.wfo_holiday_calendar c
                                            WHERE c.organization_id = v_org AND c.is_active AND (c.country_id = wfo.fn_leave_employee_country(v_org, v_emp) OR c.country_id IS NULL)
                                            ORDER BY (c.country_id IS NOT NULL) DESC LIMIT 1)
        ), '[]'::jsonb),

        -- Working days of this week covered by an approved leave request (the calendar of the request decides weekends and holidays).
        'approved_leave', COALESCE((
            SELECT jsonb_agg(jsonb_build_object('work_date', g.d::date, 'leave_type_id', r.leave_type_id, 'leave_type_name', lt.leave_type_name, 'leave_request_id', r.leave_request_id) ORDER BY g.d, lt.leave_type_name)
            FROM wfo.wfo_leave_request r
            JOIN wfo.wfo_leave_type lt ON lt.leave_type_id = r.leave_type_id
            JOIN wfo.wfo_holiday_calendar c ON c.holiday_calendar_id = r.holiday_calendar_id
            CROSS JOIN LATERAL generate_series(greatest(r.start_date, p_week_start), least(r.end_date, p_week_start + 6), interval '1 day') g(d)
            WHERE r.organization_id = v_org AND r.employee_id = v_emp AND r.status = 'approved'
              AND r.start_date <= p_week_start + 6 AND r.end_date >= p_week_start
              AND NOT (extract(isodow FROM g.d)::smallint = ANY (c.weekend_days))
              AND NOT EXISTS (SELECT 1 FROM wfo.wfo_holiday h WHERE h.organization_id = v_org AND h.holiday_calendar_id = c.holiday_calendar_id AND h.holiday_date = g.d::date AND h.is_active AND NOT h.is_optional)
        ), '[]'::jsonb),

        -- Approved leave days that could not be written into this week (the sheet was already submitted or approved, or the day was full) and have no leave row yet; and, after a cancel (file 62), the leave rows that stay on a submitted or approved sheet.
        'leave_flags', COALESCE((
            SELECT jsonb_agg(jsonb_build_object('work_date', f.work_date, 'reason', f.reason, 'leave_request_id', f.leave_request_id) ORDER BY f.work_date)
            FROM wfo.wfo_timesheet_leave_flag f
            WHERE f.organization_id = v_org AND f.employee_id = v_emp AND f.week_start = p_week_start
              AND (f.reason LIKE 'CANCEL%' OR NOT EXISTS (SELECT 1 FROM wfo.wfo_timesheet_entry e WHERE e.timesheet_id = v_ts.timesheet_id AND e.row_kind = 'leave' AND e.work_date = f.work_date))
        ), '[]'::jsonb),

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
$f$;

do $postcheck$
begin
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_replace_timesheet_entries(uuid,jsonb)')) is distinct from '83c135fd614709aa1ef8f55d9c0b580a' then
    raise exception 'TSABS_POSTCHECK: wfo.fn_replace_timesheet_entries(uuid,jsonb) is not the text this file installs. Rolling back.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_submit_my_timesheet(date)')) is distinct from '480681957084fac02cb03a993972650e' then
    raise exception 'TSABS_POSTCHECK: wfo.fn_submit_my_timesheet(date) is not the text this file installs. Rolling back.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_my_timesheet(date)')) is distinct from '33f9388d99bef2e79c841d967639976d' then
    raise exception 'TSABS_POSTCHECK: wfo.fn_my_timesheet(date) is not the text this file installs. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';
insert into supabase_migrations.schema_migrations (version, name) values ('20261112279000', 'timesheet_absence_rules');
commit;
