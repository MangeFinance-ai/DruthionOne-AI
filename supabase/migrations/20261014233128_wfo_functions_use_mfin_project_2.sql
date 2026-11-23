
-- fn_my_timesheet: replace wfo.wfo_project with mfin.project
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


-- fn_team_timesheets: replace wfo.wfo_project with mfin.project
CREATE OR REPLACE FUNCTION wfo.fn_team_timesheets(p_week_start date, p_status text DEFAULT NULL::text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'wfo', 'admin', 'mfin', 'pg_temp'
AS $function$
declare
  v_org bigint := admin.fn_caller_organization_id(); v_emp uuid := wfo.fn_current_employee_id();
  v_hr_read boolean; v_team_read boolean; v_hr_appr boolean; v_team_appr boolean;
begin
  if p_week_start is null or extract(isodow from p_week_start) <> 1 then raise exception 'week_start must be a Monday.' using errcode = '22023'; end if;
  if p_status is not null and p_status not in ('submitted','approved','rejected') then raise exception 'Unknown status filter.' using errcode = '22023'; end if;
  v_hr_read := v_org is not null and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_TIMESHEET'], 'READ');
  v_team_read := v_org is not null and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_TEAM_TIMESHEET'], 'READ');
  if not (v_hr_read or v_team_read) then raise exception 'Not authorized to view team timesheets.' using errcode = '42501'; end if;
  v_hr_appr := admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_TIMESHEET'], 'APPROVE');
  v_team_appr := admin.fn_has_interface_privilege_in_org(v_org, array['WFO_TEAM_TIMESHEET'], 'APPROVE');
  return coalesce((select jsonb_agg(s.j order by s.last_name, s.first_name) from (
    select e.last_name, e.first_name, jsonb_build_object(
      'timesheet_id', t.timesheet_id, 'employee_id', e.employee_id, 'employee_number', e.employee_number,
      'first_name', e.first_name, 'last_name', e.last_name, 'manager_employee_id', e.manager_employee_id,
      'week_start', t.week_start, 'status', t.status, 'total_hours', t.total_hours, 'note', t.note,
      'submitted_at', t.submitted_at, 'decided_at', t.decided_at, 'rejection_reason', t.rejection_reason, 'revision_number', t.revision_number,
      'can_approve', coalesce(t.status = 'submitted' and e.employee_id is distinct from v_emp and e.auth_user_id is distinct from auth.uid()
                     and (v_hr_appr or (v_team_appr and v_emp is not null and e.manager_employee_id is not distinct from v_emp)), false),
      'entries', coalesce((select jsonb_agg(jsonb_build_object('work_date', en.work_date, 'project_code', pr.project_code,
          'project_name', pr.project_name, 'hours', en.hours, 'description', en.description, 'is_billable', en.is_billable)
          order by en.work_date, pr.project_code)
        from wfo.wfo_timesheet_entry en
        join mfin.project pr on pr.id = en.project_id and pr.organization_id = en.organization_id
        where en.timesheet_id = t.timesheet_id), '[]'::jsonb)) as j
    from wfo.wfo_timesheet t join wfo.wfo_employee e on e.organization_id = t.organization_id and e.employee_id = t.employee_id
    where t.organization_id = v_org and t.week_start = p_week_start and t.status <> 'draft'
      and (p_status is null or t.status = p_status)
      and (v_hr_read or e.manager_employee_id = v_emp)) s), '[]'::jsonb);
end $function$;


-- fn_wfo_bench_status: replace wfo.wfo_project with mfin.project in last_project subquery
CREATE OR REPLACE FUNCTION wfo.fn_wfo_bench_status()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'wfo', 'admin', 'mfin', 'pg_temp'
AS $function$
DECLARE
    v_org bigint := admin.fn_caller_organization_id();
    v_today date := CURRENT_DATE;
BEGIN
    IF v_org IS NULL THEN
        RAISE EXCEPTION 'No active organization.' USING ERRCODE = '42501';
    END IF;

    IF NOT admin.fn_has_interface_privilege_in_org(v_org, ARRAY['WFO_BENCH'], 'READ') THEN
        RAISE EXCEPTION 'Not authorized to view bench status.' USING ERRCODE = '42501';
    END IF;

    RETURN jsonb_build_object(
        'as_of', v_today,
        'employees', COALESCE((
            SELECT jsonb_agg(
                jsonb_build_object(
                    'employee_id',      e.employee_id,
                    'employee_number',  e.employee_number,
                    'full_name',        e.first_name || ' ' || e.last_name,
                    'title',            e.title,
                    'employment_type',  e.employment_type,
                    'employment_status',e.employment_status,
                    'bench_status',     e.bench_status,
                    'available_from',   e.available_from,
                    'bench_days',       CASE
                                            WHEN e.bench_status IN ('on_bench','available')
                                                 AND e.available_from IS NOT NULL
                                            THEN (v_today - e.available_from)
                                            ELSE NULL
                                        END,
                    'skill_tags',       COALESCE((
                        SELECT jsonb_agg(
                            jsonb_build_object(
                                'skill_id',    sk.skill_id,
                                'skill_name',  sk.skill_name,
                                'category',    sk.category,
                                'proficiency', es.proficiency_level
                            ) ORDER BY sk.skill_name
                        )
                        FROM wfo.wfo_employee_skill es
                        JOIN wfo.wfo_skill sk
                            ON sk.skill_id = es.skill_id AND sk.organization_id = es.organization_id
                        WHERE es.employee_id = e.employee_id
                          AND es.organization_id = v_org
                    ), '[]'::jsonb),
                    'active_projects',  COALESCE((
                        SELECT COUNT(*)::int
                        FROM wfo.wfo_employee_project ep
                        WHERE ep.employee_id = e.employee_id
                          AND ep.organization_id = v_org
                          AND ep.status <> 'cancelled'
                          AND ep.start_date <= v_today
                          AND (ep.end_date IS NULL OR ep.end_date >= v_today)
                    ), 0),
                    'utilization_pct',  CASE
                                            WHEN e.bench_status IN ('on_bench','available') THEN 0
                                            ELSE LEAST(100, COALESCE((
                                                SELECT COUNT(*) * 100
                                                FROM wfo.wfo_employee_project ep2
                                                WHERE ep2.employee_id = e.employee_id
                                                  AND ep2.organization_id = v_org
                                                  AND ep2.status <> 'cancelled'
                                                  AND ep2.start_date <= v_today
                                                  AND (ep2.end_date IS NULL OR ep2.end_date >= v_today)
                                            ), 0))
                                        END,
                    'last_project',     (
                        SELECT jsonb_build_object(
                            'project_id',   pr.id,
                            'project_code', pr.project_code,
                            'project_name', pr.project_name,
                            'end_date',     ep3.end_date
                        )
                        FROM wfo.wfo_employee_project ep3
                        JOIN mfin.project pr
                            ON pr.id = ep3.project_id
                           AND pr.organization_id = ep3.organization_id
                        WHERE ep3.employee_id = e.employee_id
                          AND ep3.organization_id = v_org
                          AND ep3.end_date IS NOT NULL
                          AND ep3.end_date < v_today
                        ORDER BY ep3.end_date DESC
                        LIMIT 1
                    )
                ) ORDER BY
                    CASE WHEN e.bench_status IN ('on_bench','available') THEN 0 ELSE 1 END,
                    e.available_from NULLS LAST,
                    e.last_name, e.first_name
            )
            FROM wfo.wfo_employee e
            WHERE e.organization_id = v_org
              AND e.employment_status = 'active'
        ), '[]'::jsonb),

        'summary', (
            SELECT jsonb_build_object(
                'total_active',  COUNT(*),
                'on_bench',      COUNT(*) FILTER (WHERE bench_status IN ('on_bench','available')),
                'fully_utilized',COUNT(*) FILTER (WHERE bench_status = 'allocated'),
                'partial',       COUNT(*) FILTER (WHERE bench_status = 'partial')
            )
            FROM wfo.wfo_employee
            WHERE organization_id = v_org AND employment_status = 'active'
        )
    );
END;
$function$;


-- fn_my_profile: replace wfo.wfo_project with mfin.project + mfin.customer
CREATE OR REPLACE FUNCTION wfo.fn_my_profile()
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'wfo', 'admin', 'mfin', 'pg_temp'
AS $function$
declare
  v_uid uuid := auth.uid();
  v_org bigint := admin.fn_caller_organization_id();
  e record;
  v_personal boolean; v_contact boolean; v_skill boolean; v_cert boolean; v_doc boolean;
begin
  if v_uid is null or v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_PROFILE']::text[], 'READ') then
    raise exception 'You are not authorized to view My Profile in this organization.' using errcode = '42501';
  end if;
  select emp.* into e from wfo.wfo_employee emp
  where emp.auth_user_id = v_uid and emp.organization_id = v_org and emp.employment_status <> 'terminated'
  order by emp.created_at desc limit 1;
  if not found then
    return null;
  end if;
  v_personal := admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_PERSONAL']::text[], 'READ');
  v_contact  := admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_CONTACT']::text[], 'READ');
  v_skill    := admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_SKILL']::text[], 'READ');
  v_cert     := admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_CERTIFICATION']::text[], 'READ');
  v_doc      := admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_RESUME']::text[], 'READ');

  return jsonb_build_object(
    'organization', (select jsonb_build_object('organization_id', o.organization_id, 'name', o.organization_name) from admin.organization o where o.organization_id = v_org),
    'summary', jsonb_build_object(
      'employee_id', e.employee_id, 'employee_number', e.employee_number, 'first_name', e.first_name, 'middle_name', e.middle_name, 'last_name', e.last_name,
      'preferred_name', e.preferred_name, 'work_email', e.work_email, 'work_phone', e.work_phone, 'title', e.title, 'employment_status', e.employment_status,
      'login_status', case when e.auth_user_id is not null then 'linked' else 'not_provisioned' end,
      'profile_image_path', e.profile_image_path, 'profile_image_updated_at', e.profile_image_updated_at),
    'employment', jsonb_build_object(
      'employment_type', e.employment_type, 'employment_status', e.employment_status, 'hire_date', e.hire_date,
      'work_location_name', (select l.location_name from admin.organization_location l where l.id = e.work_location_id and l.organization_id = v_org),
      'work_location_text', e.work_location),
    'manager', (select jsonb_build_object('employee_id', m.employee_id, 'name', btrim(m.first_name || ' ' || m.last_name), 'title', m.title)
                from wfo.wfo_employee m where m.employee_id = e.manager_employee_id and m.organization_id = v_org),
    'department', (select jsonb_build_object('department_id', d.department_id, 'name', d.department_name)
                   from wfo.wfo_department d where d.department_id = e.department_id and d.organization_id = v_org),
    'job', (select jsonb_build_object('job_id', j.job_id, 'title', j.job_title) from wfo.wfo_job j where j.job_id = e.job_id and j.organization_id = v_org),
    'personal', case when v_personal then
      (select jsonb_build_object('date_of_birth', p.date_of_birth, 'gender', p.gender, 'marital_status', p.marital_status, 'nationality', p.nationality,
                                 'personal_email', p.personal_email, 'personal_phone', p.personal_phone)
       from wfo.wfo_employee_personal p where p.employee_id = e.employee_id and p.organization_id = v_org) end,
    'contacts', case when v_contact then coalesce(
      (select jsonb_agg(jsonb_build_object('employee_contact_id', c.employee_contact_id, 'contact_type', c.contact_type, 'contact_usage', c.contact_usage,
                                           'contact_value', c.contact_value, 'is_primary', c.is_primary) order by c.is_primary desc, c.contact_value)
       from wfo.wfo_employee_contact c where c.employee_id = e.employee_id and c.organization_id = v_org and c.status), '[]'::jsonb) end,
    'addresses', case when v_contact then coalesce(
      (select jsonb_agg(jsonb_build_object('employee_address_id', a.employee_address_id, 'address_type', a.address_type, 'address_line1', a.address_line1,
                                           'address_line2', a.address_line2, 'city_name', a.city_name, 'postal_code', a.postal_code, 'country_id', a.country_id, 'is_primary', a.is_primary)
                        order by a.is_primary desc, a.address_line1)
       from wfo.wfo_employee_address a where a.employee_id = e.employee_id and a.organization_id = v_org and a.status), '[]'::jsonb) end,
    'projects', coalesce(
      (select jsonb_agg(jsonb_build_object('project_id', pr.id, 'project_code', pr.project_code, 'project_name', pr.project_name,
                                           'client_name', c2.customer_name, 'status', pr.status, 'start_date', pr.start_date, 'end_date', pr.end_date)
                        order by pr.project_name)
       from wfo.wfo_employee_project ep
       join mfin.project pr on pr.id = ep.project_id and pr.organization_id = ep.organization_id
       left join mfin.customer c2 on c2.id = pr.customer_id
       where ep.employee_id = e.employee_id and ep.organization_id = v_org), '[]'::jsonb),
    'skills', case when v_skill then coalesce(
      (select jsonb_agg(jsonb_build_object('employee_skill_id', s.employee_skill_id, 'skill_id', s.skill_id, 'skill_name', k.skill_name,
                                           'proficiency_level', s.proficiency_level, 'is_verified', s.is_verified) order by k.skill_name)
       from wfo.wfo_employee_skill s left join wfo.wfo_skill k on k.skill_id = s.skill_id
       where s.employee_id = e.employee_id and s.organization_id = v_org), '[]'::jsonb) end,
    'certifications', case when v_cert then coalesce(
      (select jsonb_agg(jsonb_build_object('employee_certification_id', c.employee_certification_id, 'certification_name', c.certification_name,
                                           'issuing_authority', c.issuing_authority, 'credential_id', c.credential_id, 'issue_date', c.issue_date,
                                           'expiry_date', c.expiry_date, 'is_verified', c.is_verified) order by c.issue_date desc nulls last, c.certification_name)
       from wfo.wfo_employee_certification c where c.employee_id = e.employee_id and c.organization_id = v_org and c.status), '[]'::jsonb) end,
    'documents', case when v_doc then coalesce(
      (select jsonb_agg(jsonb_build_object('employee_document_id', d2.employee_document_id, 'document_type', d2.document_type, 'file_name', d2.file_name,
                                           'storage_path', d2.storage_path, 'uploaded_at', d2.uploaded_at) order by d2.document_type)
       from wfo.wfo_employee_document d2 where d2.employee_id = e.employee_id and d2.organization_id = v_org and d2.status), '[]'::jsonb) end,
    'permissions', jsonb_build_object(
      'profile_update', admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_PROFILE']::text[], 'UPDATE'),
      'personal_read', v_personal, 'personal_update', admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_PERSONAL']::text[], 'UPDATE'),
      'contact_read', v_contact, 'contact_update', admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_CONTACT']::text[], 'UPDATE'),
      'skill_read', v_skill, 'skill_write', admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_SKILL']::text[], 'CREATE'),
      'certification_read', v_cert, 'certification_write', admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_CERTIFICATION']::text[], 'CREATE'),
      'resume_read', v_doc, 'resume_write', admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_PROFILE']::text[], 'UPDATE'))
  );
end;
$function$;
