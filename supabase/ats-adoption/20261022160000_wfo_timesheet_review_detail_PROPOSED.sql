-- PROPOSED ONLY. Not applied. Adds wfo.fn_timesheet_review_detail(uuid) for the timesheet review drawer.
-- Rollback: supabase/ats-adoption/rollbacks/20261022160000_wfo_timesheet_review_detail_PROPOSED_rollback.sql
-- Verify (read-only): supabase/wfo-timesheets/11_verify_timesheet_review_detail_readonly.sql
--
-- WHY. The review drawer (Team Timesheets, and the review list inside Timesheet Administration)
-- rendered the `entries` array that fn_team_timesheets (live md5 ca06fde7…) returns. That function is
-- SECURITY DEFINER over tables whose RLS is not forced, so RLS is not what hid them: its entry
-- subquery INNER JOINs mfin.project, which silently drops every project-less (Internal) entry and
-- every entry whose project is not an mfin.project row of the same organization. The header total is
-- the stored wfo_timesheet.total_hours, so the drawer showed "Total 43.00 h" over "No entries.".
-- A manager additionally had no history at all: wfo_timesheet_history RLS admits only self, HR and
-- report readers, so Team mode never asked for it.
--
-- WHAT. One read function that returns the header, EVERY entry (LEFT JOIN, project-less rows named by
-- their kind) and the history with actor display names. Table RLS is NOT loosened.
--
-- WHO. The sheet must be in the session organization, and the caller must be either
--   * the employee's direct manager (wfo_employee.manager_employee_id) holding WFO_TEAM_TIMESHEET READ,
--     for a non-draft sheet -- the same scope fn_team_timesheets already lists; or
--   * a WFO_HR_TIMESHEET READ holder (any status, as the HR table policy already allows); or
--   * a WFO_RPT_TIMESHEET READ holder for a non-draft sheet (as the report table policy allows).
--
-- Independent of 20261022140000 (row kinds): row_kind is read through to_jsonb(e), so this applies and
-- works whether or not that column exists yet.
begin;

do $preflight$
declare v_sig text; v_expected text; v_actual text;
begin
  if to_regprocedure('wfo.fn_timesheet_review_detail(uuid)') is not null then
    raise exception 'WFO_TS_REVIEW_DETAIL_DRIFT: wfo.fn_timesheet_review_detail(uuid) already exists; inspect live state';
  end if;

  -- Helpers this function trusts for organization, identity and the password gate: exact live bodies.
  for v_sig, v_expected in select * from (values
    ('admin.fn_caller_organization_id()',      '5342a8d4de94a7019a1d296982671ef2'),
    ('admin.fn_session_must_change_password()','5c845fe8d4184246d49b00da9090aae6'),
    ('wfo.fn_current_employee_id()',           'cf5b0552817d030fc1542eac75a941a4')
  ) as x(sig, expected)
  loop
    if to_regprocedure(v_sig) is null then raise exception 'WFO_TS_REVIEW_DETAIL_DRIFT: missing function signature %', v_sig; end if;
    select md5(pg_get_functiondef(to_regprocedure(v_sig))) into v_actual;
    if v_actual <> v_expected then
      raise exception 'WFO_TS_REVIEW_DETAIL_DRIFT: % expected md5 %, found %', v_sig, v_expected, v_actual;
    end if;
  end loop;
  if to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null then
    raise exception 'WFO_TS_REVIEW_DETAIL_DRIFT: missing admin.fn_has_interface_privilege_in_org(bigint,text[],text)';
  end if;

  if (select count(distinct interface_code) from admin.application_interface
      where interface_code in ('WFO_HR_TIMESHEET','WFO_RPT_TIMESHEET','WFO_TEAM_TIMESHEET')) <> 3 then
    raise exception 'WFO_TS_REVIEW_DETAIL_DRIFT: WFO_HR_TIMESHEET, WFO_RPT_TIMESHEET and WFO_TEAM_TIMESHEET must all exist';
  end if;

  if (select count(*) from information_schema.columns where table_schema = 'wfo' and (
        (table_name = 'wfo_employee' and column_name in ('manager_employee_id','auth_user_id','preferred_name','employment_status'))
     or (table_name = 'wfo_timesheet_history' and column_name = 'actor_auth_user_id')
     or (table_name = 'wfo_timesheet' and column_name in ('submitted_by_auth_user_id','decided_by_auth_user_id')))) <> 7 then
    raise exception 'WFO_TS_REVIEW_DETAIL_DRIFT: an expected wfo_employee / wfo_timesheet / wfo_timesheet_history column is missing';
  end if;
end $preflight$;

CREATE FUNCTION wfo.fn_timesheet_review_detail(p_timesheet_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp'
AS $function$
DECLARE
    v_uid        uuid   := auth.uid();
    v_org        bigint := admin.fn_caller_organization_id();
    v_emp        uuid   := wfo.fn_current_employee_id();
    v_ts         wfo.wfo_timesheet;
    v_owner      wfo.wfo_employee;
    v_hr_read    boolean;
    v_rpt_read   boolean;
    v_is_manager boolean;
BEGIN
    IF v_uid IS NULL OR v_org IS NULL THEN
        RAISE EXCEPTION 'No active session.' USING ERRCODE = '28000';
    END IF;
    IF admin.fn_session_must_change_password() THEN
        RAISE EXCEPTION 'You must change your temporary password before using this service.'
            USING ERRCODE = '42501', HINT = 'must_change_password';
    END IF;
    IF v_emp IS NULL OR NOT EXISTS (
        SELECT 1 FROM wfo.wfo_employee e
        WHERE e.employee_id = v_emp AND e.organization_id = v_org
          AND e.employment_status IN ('active','on_leave','on_notice')
    ) THEN
        RAISE EXCEPTION 'The employee is not active in this organization.' USING ERRCODE = '42501';
    END IF;

    SELECT * INTO v_ts FROM wfo.wfo_timesheet t
    WHERE t.timesheet_id = p_timesheet_id AND t.organization_id = v_org;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Timesheet not found.' USING ERRCODE = 'P0002';
    END IF;
    SELECT * INTO v_owner FROM wfo.wfo_employee e
    WHERE e.organization_id = v_org AND e.employee_id = v_ts.employee_id;

    -- coalesce everywhere: a NULL (no manager, no grant) must read as "no", never slip past NOT (...).
    v_hr_read  := coalesce(admin.fn_has_interface_privilege_in_org(v_org, ARRAY['WFO_HR_TIMESHEET'], 'READ'), false);
    v_rpt_read := v_ts.status <> 'draft'
                  AND coalesce(admin.fn_has_interface_privilege_in_org(v_org, ARRAY['WFO_RPT_TIMESHEET'], 'READ'), false);
    v_is_manager := v_ts.status <> 'draft'
                  AND coalesce(v_owner.manager_employee_id = v_emp, false)
                  AND coalesce(admin.fn_has_interface_privilege_in_org(v_org, ARRAY['WFO_TEAM_TIMESHEET'], 'READ'), false);
    IF NOT (v_hr_read OR v_rpt_read OR v_is_manager) THEN
        RAISE EXCEPTION 'Not authorized to view this timesheet.' USING ERRCODE = '42501';
    END IF;

    RETURN jsonb_build_object(
        'timesheet', jsonb_build_object(
            'timesheet_id',      v_ts.timesheet_id,
            'employee_id',       v_ts.employee_id,
            'employee_number',   v_owner.employee_number,
            'employee_name',     coalesce(nullif(btrim(v_owner.preferred_name), ''), v_owner.first_name) || ' ' || v_owner.last_name,
            'week_start',        v_ts.week_start,
            'status',            v_ts.status,
            'total_hours',       v_ts.total_hours,
            'note',              v_ts.note,
            'submitted_at',      v_ts.submitted_at,
            'decided_at',        v_ts.decided_at,
            'rejection_reason',  v_ts.rejection_reason,
            'revision_number',   v_ts.revision_number,
            'submitted_by_name', (SELECT coalesce(nullif(btrim(a.preferred_name), ''), a.first_name) || ' ' || a.last_name
                                  FROM wfo.wfo_employee a
                                  WHERE a.organization_id = v_org AND a.auth_user_id = v_ts.submitted_by_auth_user_id
                                  ORDER BY a.created_at DESC LIMIT 1),
            'decided_by_name',   (SELECT coalesce(nullif(btrim(a.preferred_name), ''), a.first_name) || ' ' || a.last_name
                                  FROM wfo.wfo_employee a
                                  WHERE a.organization_id = v_org AND a.auth_user_id = v_ts.decided_by_auth_user_id
                                  ORDER BY a.created_at DESC LIMIT 1)
        ),
        'access', CASE WHEN v_hr_read THEN 'hr' WHEN v_is_manager THEN 'manager' ELSE 'report' END,

        -- LEFT JOIN: every stored entry is returned. A project-less row is named by its kind; a row
        -- whose project is no longer readable keeps its hours under "Unavailable project".
        'entries', coalesce((
            SELECT jsonb_agg(x.j ORDER BY x.project_name, x.work_date)
            FROM (
                SELECT e.work_date,
                       CASE WHEN e.project_id IS NULL THEN
                                CASE coalesce(to_jsonb(e)->>'row_kind', 'internal')
                                    WHEN 'internal' THEN 'Internal / Administrative'
                                    ELSE initcap(to_jsonb(e)->>'row_kind') END
                            ELSE coalesce(pr.project_name, 'Unavailable project') END AS project_name,
                       jsonb_build_object(
                           'entry_id',     e.entry_id,
                           'work_date',    e.work_date,
                           'project_id',   e.project_id,
                           'row_kind',     coalesce(to_jsonb(e)->>'row_kind', CASE WHEN e.project_id IS NULL THEN 'internal' ELSE 'project' END),
                           'project_code', CASE WHEN e.project_id IS NULL THEN upper(coalesce(to_jsonb(e)->>'row_kind', 'internal')) ELSE pr.project_code END,
                           'project_name', CASE WHEN e.project_id IS NULL THEN
                                                    CASE coalesce(to_jsonb(e)->>'row_kind', 'internal')
                                                        WHEN 'internal' THEN 'Internal / Administrative'
                                                        ELSE initcap(to_jsonb(e)->>'row_kind') END
                                                ELSE coalesce(pr.project_name, 'Unavailable project') END,
                           'hours',        e.hours,
                           'is_billable',  e.is_billable,
                           'description',  e.description
                       ) AS j
                FROM wfo.wfo_timesheet_entry e
                LEFT JOIN mfin.project pr ON pr.id = e.project_id AND pr.organization_id = e.organization_id
                WHERE e.timesheet_id = v_ts.timesheet_id AND e.organization_id = v_org
            ) x
        ), '[]'::jsonb),

        'history', coalesce((
            SELECT jsonb_agg(jsonb_build_object(
                'event_type',      h.event_type,
                'from_status',     h.from_status,
                'to_status',       h.to_status,
                'revision_number', h.revision_number,
                'reason',          h.reason,
                'actor_name',      (SELECT coalesce(nullif(btrim(a.preferred_name), ''), a.first_name) || ' ' || a.last_name
                                    FROM wfo.wfo_employee a
                                    WHERE a.organization_id = v_org AND a.auth_user_id = h.actor_auth_user_id
                                    ORDER BY a.created_at DESC LIMIT 1),
                'occurred_at',     h.occurred_at
            ) ORDER BY h.occurred_at DESC)
            FROM wfo.wfo_timesheet_history h
            WHERE h.timesheet_id = v_ts.timesheet_id AND h.organization_id = v_org
        ), '[]'::jsonb)
    );
END;
$function$;

revoke all on function wfo.fn_timesheet_review_detail(uuid) from public, anon;
grant execute on function wfo.fn_timesheet_review_detail(uuid) to authenticated;

do $postcheck$
declare v_proc regprocedure := to_regprocedure('wfo.fn_timesheet_review_detail(uuid)');
begin
  if v_proc is null then raise exception 'WFO_TS_REVIEW_DETAIL_POSTCHECK: function missing'; end if;
  if not (select prosecdef from pg_proc where oid = v_proc) then
    raise exception 'WFO_TS_REVIEW_DETAIL_POSTCHECK: function is not SECURITY DEFINER';
  end if;
  if not exists (select 1 from pg_proc where oid = v_proc and proconfig @> array['search_path=pg_catalog, wfo, admin, mfin, pg_temp']) then
    raise exception 'WFO_TS_REVIEW_DETAIL_POSTCHECK: search_path is not fixed';
  end if;
  if not has_function_privilege('authenticated', v_proc, 'EXECUTE') then
    raise exception 'WFO_TS_REVIEW_DETAIL_POSTCHECK: authenticated cannot execute';
  end if;
  if has_function_privilege('anon', v_proc, 'EXECUTE') then
    raise exception 'WFO_TS_REVIEW_DETAIL_POSTCHECK: anon can execute';
  end if;
  if exists (select 1 from pg_proc p, aclexplode(p.proacl) a where p.oid = v_proc and a.grantee = 0) then
    raise exception 'WFO_TS_REVIEW_DETAIL_POSTCHECK: PUBLIC still has execute';
  end if;
  -- Table RLS is untouched: no policy on the three timesheet tables mentions manager_employee_id.
  if exists (select 1 from pg_policies where schemaname = 'wfo'
             and tablename in ('wfo_timesheet','wfo_timesheet_entry','wfo_timesheet_history')
             and coalesce(qual, '') ilike '%manager_employee_id%') then
    raise exception 'WFO_TS_REVIEW_DETAIL_POSTCHECK: a timesheet table policy was widened to managers';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';
commit;
