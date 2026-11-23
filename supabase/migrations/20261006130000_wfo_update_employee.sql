-- ✓ Compatible with the app_user decommissioning plan (no app_user dependency); kept for Stage 5 (docs/APP-USER-DECOMMISSION-PLAN.md). Still UNAPPLIED.
-- Druthion One -- wfo.fn_update_employee: the caller-bound, verifiable employee edit.
--
-- THE DEFECT. The browser edited wfo.wfo_employee with a plain UPDATE filtered only by employee_id and never asked for the row back. Row-level
-- security turns "this row is not yours to update" into "0 rows updated, no error", so a refused or cross-organization edit looked like success.
--
-- THE CONTRACT.
--   * The organization is the CALLER'S ACTIVE organization (admin.fn_caller_organization_id()); it is never a parameter.
--   * Authority: WFO_HR_EMPLOYEE UPDATE in that organization (the same predicate wfo_employee_update uses).
--   * The employee must belong to that organization; otherwise P0002 -- the same answer whether it does not exist or belongs elsewhere, so ids of
--     other organizations cannot be probed.
--   * Only the allow-listed profile fields can change. auth_user_id, employee_number, employment_status, organization_id and every other column are
--     NOT reachable from here (employment_status moves through a lifecycle workflow). An unknown key is an error, never silently ignored.
--   * A key that is PRESENT sets the field (null clears it); an ABSENT key leaves it alone -- so a form that cannot offer work_location_id (before 260000)
--     simply omits it.
--   * Zero rows updated raises. The updated canonical row is returned.
--   * The existing linkage triggers still run (department / job / manager / work location must be this organization's and active).
--
-- DELIBERATE DECISIONS (to confirm):
--   * Name and work-email edits do NOT write to admin.app_user. The canonical name lives on wfo_employee (the Administration directory already derives
--     display_name from it); app_user.display_name is the login-profile label and is changed only through the Administration profile screens.
--   * The Supabase LOGIN email is never changed by editing work_email.
--
-- Reversible: supabase/rollbacks/20261006130000_wfo_update_employee_rollback.sql
begin;

do $preflight$
begin
  if to_regclass('wfo.wfo_employee') is null or to_regprocedure('admin.fn_caller_organization_id()') is null
     or to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null then
    raise exception '20261006130000 requires wfo.wfo_employee, admin.fn_caller_organization_id and admin.fn_has_interface_privilege_in_org. Nothing was changed.';
  end if;
end $preflight$;

create or replace function wfo.fn_update_employee(p_employee_id uuid, p_changes jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = wfo, admin, pg_temp
as $fn$
declare
  v_org     bigint := admin.fn_caller_organization_id();
  v_unknown text;
  v_row     wfo.wfo_employee%rowtype;
  v_count   integer;
begin
  if auth.uid() is null then
    raise exception 'Authentication is required.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  if v_org is null then
    raise exception 'No active organization.' using errcode = '42501';
  end if;
  if p_employee_id is null or p_changes is null or jsonb_typeof(p_changes) <> 'object' then
    raise exception 'An employee and an object of changes are required.' using errcode = '23514';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMPLOYEE']::text[], 'UPDATE') then
    raise exception 'You do not have permission to update employees in the active organization.' using errcode = '42501';
  end if;

  select string_agg(k, ', ') into v_unknown
  from jsonb_object_keys(p_changes) k
  where k not in ('first_name','middle_name','last_name','preferred_name','work_email','work_phone','title',
                  'department_id','job_id','manager_employee_id','employment_type','hire_date','work_location_id');
  if v_unknown is not null then
    raise exception 'These fields cannot be changed here: %', v_unknown using errcode = '23514';
  end if;
  if p_changes ? 'first_name' and btrim(coalesce(p_changes->>'first_name','')) = '' then
    raise exception 'First name is required.' using errcode = '23514';
  end if;
  if p_changes ? 'last_name' and btrim(coalesce(p_changes->>'last_name','')) = '' then
    raise exception 'Last name is required.' using errcode = '23514';
  end if;

  update wfo.wfo_employee e set
    first_name          = case when p_changes ? 'first_name'          then btrim(p_changes->>'first_name')            else e.first_name end,
    middle_name         = case when p_changes ? 'middle_name'         then nullif(btrim(p_changes->>'middle_name'),'') else e.middle_name end,
    last_name           = case when p_changes ? 'last_name'           then btrim(p_changes->>'last_name')             else e.last_name end,
    preferred_name      = case when p_changes ? 'preferred_name'      then nullif(btrim(p_changes->>'preferred_name'),'') else e.preferred_name end,
    work_email          = case when p_changes ? 'work_email'          then nullif(btrim(p_changes->>'work_email'),'') else e.work_email end,
    work_phone          = case when p_changes ? 'work_phone'          then nullif(btrim(p_changes->>'work_phone'),'') else e.work_phone end,
    title               = case when p_changes ? 'title'               then nullif(btrim(p_changes->>'title'),'')      else e.title end,
    department_id       = case when p_changes ? 'department_id'       then nullif(p_changes->>'department_id','')::uuid else e.department_id end,
    job_id              = case when p_changes ? 'job_id'              then nullif(p_changes->>'job_id','')::uuid      else e.job_id end,
    manager_employee_id = case when p_changes ? 'manager_employee_id' then nullif(p_changes->>'manager_employee_id','')::uuid else e.manager_employee_id end,
    employment_type     = case when p_changes ? 'employment_type'     then p_changes->>'employment_type'              else e.employment_type end,
    hire_date           = case when p_changes ? 'hire_date'           then nullif(p_changes->>'hire_date','')::date   else e.hire_date end,
    work_location_id    = case when p_changes ? 'work_location_id'    then nullif(p_changes->>'work_location_id','')::uuid else e.work_location_id end
  where e.employee_id = p_employee_id
    and e.organization_id = v_org
  returning e.* into v_row;

  get diagnostics v_count = row_count;
  if v_count <> 1 then
    raise exception 'Employee not found in the active organization.' using errcode = 'P0002';
  end if;

  return to_jsonb(v_row);
end;
$fn$;

comment on function wfo.fn_update_employee(uuid, jsonb) is
  'Caller-bound employee edit: active organization from the session, WFO_HR_EMPLOYEE UPDATE required, allow-listed fields only, raises on zero rows, returns the canonical row. 20261006130000.';

revoke all on function wfo.fn_update_employee(uuid, jsonb) from public, anon, service_role;
grant execute on function wfo.fn_update_employee(uuid, jsonb) to authenticated;

do $post$
begin
  if has_function_privilege('anon', 'wfo.fn_update_employee(uuid,jsonb)', 'execute') then raise exception '20261006130000 post-condition failed: anon can execute fn_update_employee.'; end if;
  if not has_function_privilege('authenticated', 'wfo.fn_update_employee(uuid,jsonb)', 'execute') then raise exception '20261006130000 post-condition failed: authenticated cannot execute fn_update_employee.'; end if;
end $post$;

commit;
notify pgrst, 'reload schema';
