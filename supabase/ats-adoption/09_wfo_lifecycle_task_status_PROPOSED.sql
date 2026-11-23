-- PROPOSED -- NOT APPLIED. Adds the missing persisted transition behind the lifecycle task
-- board's To do <-> Doing movement. Final completion remains exclusively owned by
-- wfo.fn_complete_lifecycle_task; approval position remains derived from a real PENDING row in
-- wfo_lifecycle_task_approval. This function therefore accepts only `open` and `in_progress`.
--
-- On owner approval, promote this file byte-for-byte to
-- supabase/migrations/20261018150000_wfo_lifecycle_task_status.sql and promote its paired
-- rollback. Do not run supabase db push; the owner applies the promoted file in SQL Editor.

begin;

do $preflight$
begin
  if to_regprocedure('admin.fn_caller_organization_id()') is null
     or to_regprocedure('admin.fn_session_must_change_password()') is null
     or to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null
     or to_regprocedure('wfo.fn_current_employee_id()') is null then
    raise exception 'Required organization, password, privilege or employee helper is missing. Nothing was changed.';
  end if;
  if to_regclass('wfo.wfo_lifecycle_task') is null
     or to_regclass('wfo.wfo_lifecycle_task_dependency') is null
     or to_regclass('wfo.wfo_lifecycle_task_approval') is null
     or to_regclass('wfo.wfo_employee_process') is null
     or to_regclass('wfo.wfo_task') is null then
    raise exception 'Required lifecycle runtime tables are missing. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_set_lifecycle_task_status(uuid,text)') is not null then
    raise exception 'wfo.fn_set_lifecycle_task_status(uuid,text) already exists. Refusing to overwrite it.';
  end if;
  if not exists (
    select 1 from pg_constraint c
    where c.conrelid = 'wfo.wfo_task'::regclass and c.contype = 'c'
      and pg_get_constraintdef(c.oid) ilike '%status%'
      and pg_get_constraintdef(c.oid) ilike '%open%'
      and pg_get_constraintdef(c.oid) ilike '%in_progress%'
      and pg_get_constraintdef(c.oid) ilike '%done%'
      and pg_get_constraintdef(c.oid) ilike '%cancelled%'
  ) then
    raise exception 'wfo_task_status has drifted from the expected status vocabulary. Nothing was changed.';
  end if;
end $preflight$;

create function wfo.fn_set_lifecycle_task_status(
  p_lifecycle_task_id uuid,
  p_status text
)
returns jsonb
language plpgsql
security definer
set search_path to 'pg_catalog', 'pg_temp'
as $function$
declare
  v_org       bigint;
  v_employee  uuid;
  v_lt        wfo.wfo_lifecycle_task%rowtype;
  v_task      wfo.wfo_task%rowtype;
  v_process   wfo.wfo_employee_process%rowtype;
  v_is_actor  boolean;
begin
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.'
      using errcode = '42501', hint = 'must_change_password';
  end if;
  if auth.uid() is null then
    raise exception 'No signed-in application user.' using errcode = '28000';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then
    raise exception 'No active organization.' using errcode = '42501';
  end if;
  if p_lifecycle_task_id is null or p_status is null then
    raise exception 'A lifecycle task and status are required.' using errcode = '22023';
  end if;
  if p_status not in ('open', 'in_progress') then
    raise exception 'Only open and in_progress are board-editable lifecycle states.' using errcode = '23514';
  end if;

  select lt.* into v_lt
  from wfo.wfo_lifecycle_task lt
  where lt.lifecycle_task_id = p_lifecycle_task_id and lt.organization_id = v_org;
  if not found then
    raise exception 'Lifecycle task not found.' using errcode = 'P0002';
  end if;

  select task.* into v_task
  from wfo.wfo_task task
  where task.task_id = v_lt.wfo_task_id and task.organization_id = v_org
  for update;
  if not found or v_task.source_code is distinct from 'LIFECYCLE' then
    raise exception 'Lifecycle task not found.' using errcode = 'P0002';
  end if;

  select process.* into v_process
  from wfo.wfo_employee_process process
  where process.employee_process_id = v_lt.employee_process_id and process.organization_id = v_org;
  if not found or v_process.process_status is distinct from 'ACTIVE' then
    raise exception 'The journey is not active.' using errcode = '23514';
  end if;

  v_employee := wfo.fn_current_employee_id();
  v_is_actor := (v_task.assigned_employee_id is not null and v_task.assigned_employee_id = v_employee)
    or admin.fn_has_interface_privilege_in_org(
      v_org,
      array['WFO_HR_LIFECYCLE','WFO_HR_ONBOARDING','WFO_HR_OFFBOARDING'],
      'UPDATE'
    );
  if not v_is_actor then
    raise exception 'Not authorized to move this lifecycle task.' using errcode = '42501';
  end if;

  if v_task.status = p_status then
    return jsonb_build_object(
      'lifecycle_task_id', v_lt.lifecycle_task_id,
      'status', v_task.status,
      'replayed', true
    );
  end if;
  if v_task.status not in ('open', 'in_progress') then
    raise exception 'A % task cannot move between To do and Doing.', v_task.status using errcode = '23514';
  end if;

  -- Work cannot start ahead of an installed dependency. Completion repeats this check and adds
  -- the evidence and current task-approval checks; those stronger final-state checks stay in
  -- fn_complete_lifecycle_task.
  if p_status = 'in_progress' and exists (
    select 1
    from wfo.wfo_lifecycle_task_dependency dependency
    join wfo.wfo_lifecycle_task predecessor
      on predecessor.lifecycle_task_id = dependency.depends_on_lifecycle_task_id
     and predecessor.organization_id = v_org
    join wfo.wfo_task predecessor_task
      on predecessor_task.task_id = predecessor.wfo_task_id
     and predecessor_task.organization_id = v_org
    where dependency.lifecycle_task_id = v_lt.lifecycle_task_id
      and (
        predecessor_task.status <> 'done'
        or (
          dependency.dependency_type = 'APPROVAL_REQUIRED'
          and not exists (
            select 1
            from wfo.wfo_lifecycle_task_approval approval
            where approval.lifecycle_task_id = predecessor.lifecycle_task_id
              and approval.organization_id = v_org
              and approval.approval_status = 'APPROVED'
          )
        )
      )
  ) then
    raise exception 'Dependencies are not satisfied.' using errcode = '23514';
  end if;

  update wfo.wfo_task
  set status = p_status,
      updated_by = null,
      updated_by_auth_user_id = auth.uid(),
      updated_at = now()
  where task_id = v_task.task_id;

  return jsonb_build_object(
    'lifecycle_task_id', v_lt.lifecycle_task_id,
    'status', p_status,
    'replayed', false
  );
end;
$function$;

revoke all on function wfo.fn_set_lifecycle_task_status(uuid, text) from public, anon, service_role;
grant execute on function wfo.fn_set_lifecycle_task_status(uuid, text) to authenticated;

do $postcheck$
declare
  v_definition text;
begin
  if has_function_privilege('anon', 'wfo.fn_set_lifecycle_task_status(uuid,text)', 'EXECUTE')
     or has_function_privilege('service_role', 'wfo.fn_set_lifecycle_task_status(uuid,text)', 'EXECUTE') then
    raise exception 'Postcondition failed: a non-authenticated client role can execute fn_set_lifecycle_task_status.';
  end if;
  if not has_function_privilege('authenticated', 'wfo.fn_set_lifecycle_task_status(uuid,text)', 'EXECUTE') then
    raise exception 'Postcondition failed: authenticated cannot execute fn_set_lifecycle_task_status.';
  end if;
  v_definition := pg_get_functiondef('wfo.fn_set_lifecycle_task_status(uuid,text)'::regprocedure);
  if v_definition not ilike '%fn_session_must_change_password%'
     or v_definition not ilike '%fn_caller_organization_id%'
     or v_definition not ilike '%fn_has_interface_privilege_in_org%'
     or v_definition not ilike '%WFO_HR_ONBOARDING%'
     or v_definition not ilike '%WFO_HR_OFFBOARDING%' then
    raise exception 'Postcondition failed: fn_set_lifecycle_task_status lost a required guard.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name)
values ('20261018150000', 'wfo_lifecycle_task_status');

commit;

-- Read-only verification after owner application:
-- select p.oid::regprocedure as function_name,
--        has_function_privilege('authenticated', p.oid, 'EXECUTE') as authenticated_can_execute,
--        has_function_privilege('anon', p.oid, 'EXECUTE') as anon_can_execute,
--        has_function_privilege('service_role', p.oid, 'EXECUTE') as service_role_can_execute
-- from pg_proc p
-- where p.oid = to_regprocedure('wfo.fn_set_lifecycle_task_status(uuid,text)');

