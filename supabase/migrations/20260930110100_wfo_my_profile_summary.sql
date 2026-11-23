-- Druthion One -- one read model for My Profile's header, so an ordinary employee (who holds no
-- org-tier Departments/Jobs/Resources grant at all) can still see their own department name, job
-- title and manager name without those being separately readable tables to them.
--
-- ⚠️ WHY A FUNCTION, NOT WIDER RLS. wfo_department_select / wfo_job_select / wfo_employee's own
--    org-tier select are all gated on WFO_DEPARTMENTS / WFO_JOBS / WFO_RESOURCES -- interfaces an
--    ordinary WFO_EMPLOYEE persona does not hold. Adding a self-tier arm to those three policies
--    would mean "can read the row" for department/job in general, which is a wider grant than "my
--    profile header shows three labels" needs. This is SECURITY DEFINER precisely so it can join
--    across that boundary for the caller's OWN three foreign keys only, without opening the
--    underlying tables themselves.
--
-- Schema: wfo. Reversible:
--   supabase/rollbacks/20260930110100_wfo_my_profile_summary_rollback.sql

begin;

set local check_function_bodies = off;

do $$
begin
  if to_regclass('wfo.wfo_employee') is null then raise exception 'wfo.wfo_employee is missing. Nothing was changed.'; end if;
  if not exists (select 1 from information_schema.routines where routine_schema = 'admin' and routine_name = 'fn_caller_user_id') then
    raise exception 'admin.fn_caller_user_id is missing. Nothing was changed.';
  end if;
end $$;

create or replace function wfo.fn_my_profile_summary()
returns table (
  employee_id uuid,
  first_name text,
  last_name text,
  employee_number text,
  work_email text,
  title text,
  employment_status text,
  department_name text,
  job_title text,
  manager_name text,
  profile_image_path text,
  profile_image_updated_at timestamptz
)
language sql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
  select
    e.employee_id, e.first_name, e.last_name, e.employee_number, e.work_email, e.title, e.employment_status,
    d.department_name, j.job_title,
    case when m.employee_id is not null then m.first_name || ' ' || m.last_name else null end,
    e.profile_image_path, e.profile_image_updated_at
  from wfo.wfo_employee e
  left join wfo.wfo_department d on d.department_id = e.department_id
  left join wfo.wfo_job j on j.job_id = e.job_id
  left join wfo.wfo_employee m on m.employee_id = e.manager_employee_id
  where e.app_user_id = admin.fn_caller_user_id();
$function$;

revoke all on function wfo.fn_my_profile_summary() from public;
grant execute on function wfo.fn_my_profile_summary() to authenticated;

do $$
begin
  if to_regprocedure('wfo.fn_my_profile_summary()') is null then
    raise exception 'POST-CONDITION FAILED: fn_my_profile_summary was not created.';
  end if;
  if not has_function_privilege('authenticated', 'wfo.fn_my_profile_summary()', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated cannot execute it.';
  end if;
  if has_function_privilege('anon', 'wfo.fn_my_profile_summary()', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: anon can execute it -- it must not.';
  end if;
end $$;

commit;

notify pgrst, 'reload schema';
