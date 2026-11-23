-- PROPOSED -- NOT APPLIED. Fills the remaining My Tasks gap: the "General" category (ad-hoc
-- HR work, no onboarding/offboarding journey behind it) has no server function to list it.
-- Lives outside supabase/migrations/ on purpose so nothing auto-applies it. On approval it is
-- promoted to a timestamped migration with its rollback in supabase/ats-adoption/rollbacks/.
--
-- Verified live, read-only (2026-10-18), because the local migration snapshot for wfo_task is
-- stale (it still shows assigned_person_id -> wfo_person, a table this org no longer uses for
-- this):
--   * wfo.wfo_task really has assigned_employee_id uuid, a composite FK to
--     wfo_employee(organization_id, employee_id) -- not assigned_person_id/wfo_person.
--   * wfo_task_status_check: status in ('open','in_progress','blocked','done','cancelled').
--   * wfo_task_source_code_check: source_code in ('MANUAL','LIFECYCLE').
--   * The live wfo_task_select RLS policy gates a MANUAL row on holding WFO_TASKS READ
--     (org-wide); LIFECYCLE rows additionally fall back to "assigned_employee_id = me". There is
--     no "assigned to me" fallback for MANUAL today, so a plain employee holding no WFO_TASKS
--     privilege cannot currently see their own assigned ad-hoc task through RLS. This function
--     intentionally adds that fallback (see below) rather than reproducing the gap, since "my
--     own assigned work" is exactly what My Tasks is for; it does not touch the RLS policy
--     itself, so direct table access is unaffected -- only this function's output changes.
--   * admin.application_interface already has WFO_TASKS (interface_id 69, /wfo/tasks) as a real,
--     separate interface from WFO_HR_LIFECYCLE (68) and WFO_MY_TASK (137, /wfo/me/tasks,
--     registered by supabase/wfo012/06_wfo_my_task_registration.sql). Nothing here touches any
--     of those three rows.
--
-- wfo.fn_my_general_tasks() -- returns open (status not in done/cancelled) source_code='MANUAL'
-- wfo_task rows in the caller's organization, visible when:
--   (a) assigned_employee_id = the caller's own employee_id ("my own work"), or
--   (b) the assigned employee's manager_employee_id = the caller's employee_id ("my directs'
--       work" -- the same manager-of reach fn_pending_approvals already uses), or
--   (c) the caller holds WFO_TASKS READ in the active organization (the existing org-wide
--       reach for whoever administers ad-hoc HR tasks) -- matches the live RLS policy exactly.
-- Each row carries a best-effort "requested by" name, resolved by joining the task's
-- created_by_auth_user_id against wfo_employee.auth_user_id; a task created by a non-employee
-- app user (an HR admin not provisioned as an employee record) returns requested_by_name = null,
-- which the caller displays as "HR" or similar rather than guessing a name.
--
-- Records itself in supabase_migrations.schema_migrations as 20261018120000 inside the same
-- transaction. Its copy in supabase/migrations/20261018120000_wfo_my_general_tasks.sql is
-- identical.

begin;

do $preflight$
begin
  if not exists (
    select 1 from information_schema.columns
    where table_schema = 'wfo' and table_name = 'wfo_task' and column_name = 'assigned_employee_id'
  ) then
    raise exception 'wfo_task.assigned_employee_id not found -- schema has drifted from what this file expects. Nothing was changed.';
  end if;
  if not exists (
    select 1 from admin.application_interface where interface_code = 'WFO_TASKS' and status = true
  ) then
    raise exception 'WFO_TASKS interface not found or inactive. Nothing was changed.';
  end if;
end $preflight$;

CREATE OR REPLACE FUNCTION wfo.fn_my_general_tasks()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
  v_emp uuid   := wfo.fn_current_employee_id();
begin
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.'
      using errcode = '42501', hint = 'must_change_password';
  end if;
  if v_org is null then
    raise exception 'No active organization.' using errcode = '42501';
  end if;

  return coalesce((
    select jsonb_agg(
      jsonb_build_object(
        'task_id',            t.task_id,
        'task_number',        t.task_number,
        'title',               t.title,
        'description',         t.description,
        'status',              t.status,
        'priority',            t.priority,
        'due_date',            t.due_date,
        'assigned_employee_id', t.assigned_employee_id,
        'assigned_employee_name', ae.first_name || ' ' || ae.last_name,
        'requested_by_name',   case when rb.employee_id is not null then rb.first_name || ' ' || rb.last_name else null end,
        'created_at',          t.created_at
      ) order by t.due_date nulls last, t.created_at
    )
    from wfo.wfo_task t
    left join wfo.wfo_employee ae on ae.organization_id = t.organization_id and ae.employee_id = t.assigned_employee_id
    left join wfo.wfo_employee rb on rb.organization_id = t.organization_id and rb.auth_user_id = t.created_by_auth_user_id
    where t.organization_id = v_org
      and t.source_code = 'MANUAL'
      and t.status not in ('done', 'cancelled')
      and (
        (v_emp is not null and t.assigned_employee_id = v_emp)
        or (v_emp is not null and ae.manager_employee_id = v_emp)
        or admin.fn_has_interface_privilege_in_org(v_org, array['WFO_TASKS'], 'READ')
      )
  ), '[]'::jsonb);
end;
$function$
;

revoke execute on function wfo.fn_my_general_tasks() from public, anon;
grant execute on function wfo.fn_my_general_tasks() to authenticated;

do $postcheck$
begin
  if has_function_privilege('anon', 'wfo.fn_my_general_tasks()', 'EXECUTE') then
    raise exception 'Postcondition failed: anon can execute fn_my_general_tasks.';
  end if;
  if not has_function_privilege('authenticated', 'wfo.fn_my_general_tasks()', 'EXECUTE') then
    raise exception 'Postcondition failed: authenticated cannot execute fn_my_general_tasks.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name)
values ('20261018120000', 'wfo_my_general_tasks');

commit;

-- ── Read-only verify script (run after applying) ──────────────────────────────
-- select wfo.fn_my_general_tasks();
-- select proname, has_function_privilege('authenticated', oid, 'EXECUTE') as auth_can_exec,
--        has_function_privilege('anon', oid, 'EXECUTE') as anon_can_exec
-- from pg_proc where proname = 'fn_my_general_tasks' and pronamespace = 'wfo'::regnamespace;
