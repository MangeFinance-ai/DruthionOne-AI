-- WFO-012 / 05 -- Server-side lifecycle contracts. NOT APPLIED. Prerequisites: 01-04.
-- Rollback: rollbacks/05_wfo_lifecycle_functions_rollback.sql
--
-- Every function resolves the organization from admin.fn_caller_organization_id() -- never from an
-- argument -- and checks interface privileges itself (SECURITY DEFINER bypasses RLS).
-- Rehearse on a scratch project first (supabase/REHEARSAL-BACKEND-PHASE-1.md conventions).
begin;

-- ---------------------------------------------------------------- publish / retire a template
create or replace function wfo.fn_publish_process_template(p_process_template_id uuid, p_action text, p_make_default boolean default false)
returns jsonb language plpgsql security definer set search_path = wfo, pg_temp as $$
declare v_org bigint := admin.fn_caller_organization_id(); v_t wfo.wfo_process_template;
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_CFG_PROCESS_TEMPLATE'], 'APPROVE') then
    raise exception 'Not authorized to publish templates.' using errcode = '42501';
  end if;
  select * into v_t from wfo.wfo_process_template where process_template_id = p_process_template_id and organization_id = v_org for update;
  if not found then raise exception 'Template not found.' using errcode = 'P0002'; end if;
  perform set_config('wfo.publish_context', 'on', true);
  if p_action = 'PUBLISH' then
    if v_t.publication_status <> 'DRAFT' then raise exception 'Only drafts can be published.' using errcode = '23514'; end if;
    if not exists (select 1 from wfo.wfo_process_template_task where process_template_id = v_t.process_template_id and is_active) then
      raise exception 'A template needs at least one active task.' using errcode = '23514';
    end if;
    if exists (select 1 from wfo.wfo_process_template_requirement r where r.process_template_id = v_t.process_template_id
               and not exists (select 1 from wfo.wfo_process_template_requirement_type rt where rt.process_template_requirement_id = r.process_template_requirement_id)) then
      raise exception 'Every requirement needs at least one accepted document type.' using errcode = '23514';
    end if;
    if p_make_default then
      update wfo.wfo_process_template set is_default = false
       where organization_id = v_org and journey_type = v_t.journey_type and country_code = v_t.country_code
         and worker_type = v_t.worker_type and is_default and publication_status = 'PUBLISHED';
    end if;
    update wfo.wfo_process_template set publication_status = 'PUBLISHED', is_default = p_make_default,
      published_by = admin.fn_caller_user_id(), published_at = now() where process_template_id = v_t.process_template_id;
  elsif p_action = 'RETIRE' then
    update wfo.wfo_process_template set publication_status = 'RETIRED', is_default = false where process_template_id = v_t.process_template_id;
  else
    raise exception 'Unknown action.' using errcode = '22023';
  end if;
  perform set_config('wfo.publish_context', 'off', true);
  return jsonb_build_object('process_template_id', v_t.process_template_id, 'action', p_action);
end $$;

-- ---------------------------------------------------------------- start a journey (idempotent)
-- p_context keys (trusted employment context; NOT residential address):
--   country_code, worker_type, planned_start_date, effective_date, is_urgent_revocation,
--   plus boolean engagement flags referenced by condition_jsonb (e.g. needs_corporate_account).
-- condition_jsonb matching: every key in the condition must equal the context value (jsonb containment).
create or replace function wfo.fn_start_employee_journey(p_employee_id uuid, p_journey_type text, p_client_request_id uuid, p_context jsonb)
returns jsonb language plpgsql security definer set search_path = wfo, pg_temp as $$
declare
  v_org bigint := admin.fn_caller_organization_id();
  v_existing wfo.wfo_employee_process; v_tpl wfo.wfo_process_template; v_proc uuid;
  v_country text := p_context->>'country_code'; v_worker text := p_context->>'worker_type';
  v_episode integer; v_tt record; v_task uuid; v_lt uuid; v_n integer := 0;
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_LIFECYCLE'], 'CREATE') then
    raise exception 'Not authorized to start journeys.' using errcode = '42501';
  end if;
  select * into v_existing from wfo.wfo_employee_process where organization_id = v_org and client_request_id = p_client_request_id;
  if found then
    return jsonb_build_object('employee_process_id', v_existing.employee_process_id, 'replayed', true);
  end if;
  if not exists (select 1 from wfo.wfo_employee where organization_id = v_org and employee_id = p_employee_id) then
    raise exception 'Employee not found in the active organization.' using errcode = 'P0002';
  end if;
  select * into v_tpl from wfo.wfo_process_template
   where organization_id = v_org and journey_type = p_journey_type and publication_status = 'PUBLISHED'
     and country_code in (v_country, 'COMMON') and worker_type in (v_worker, 'ALL')
     and (effective_from is null or effective_from <= coalesce((p_context->>'planned_start_date')::date, current_date))
     and (effective_to is null or effective_to >= coalesce((p_context->>'planned_start_date')::date, current_date))
   order by (country_code = v_country) desc, (worker_type = v_worker) desc, is_default desc, version_number desc limit 1;
  if not found then raise exception 'No eligible published template for this context.' using errcode = 'P0002'; end if;

  select coalesce(max(employment_episode), 0) + case when p_journey_type = 'ONBOARDING' then 1 else 0 end
    into v_episode from wfo.wfo_employee_process where organization_id = v_org and employee_id = p_employee_id;
  v_episode := greatest(v_episode, 1);

  insert into wfo.wfo_employee_process (organization_id, employee_id, process_template_id, template_version_number, journey_type,
    country_code, worker_type, employment_episode, is_urgent_revocation, planned_start_date, effective_date, client_request_id, snapshot_jsonb)
  values (v_org, p_employee_id, v_tpl.process_template_id, v_tpl.version_number, p_journey_type, v_country, v_worker, v_episode,
    coalesce((p_context->>'is_urgent_revocation')::boolean, false), (p_context->>'planned_start_date')::date,
    (p_context->>'effective_date')::date, p_client_request_id,
    jsonb_build_object('context', p_context, 'template_code', v_tpl.template_code, 'template_version', v_tpl.version_number))
  returning employee_process_id into v_proc;

  for v_tt in select * from wfo.wfo_process_template_task
              where process_template_id = v_tpl.process_template_id and is_active and p_context @> condition_jsonb
              order by phase_order, task_order loop
    v_n := v_n + 1;
    insert into wfo.wfo_task (organization_id, title, status, priority, due_date, task_number, source_code)
    values (v_org, v_tt.title, 'open', 'medium',
      case when v_tt.relative_due_offset is not null then
        coalesce((p_context->>'planned_start_date')::date, current_date) + (v_tt.relative_due_offset *
          case v_tt.relative_due_unit when 'WEEK' then 7 else 1 end) end,
      'LC-' || left(replace(v_proc::text, '-', ''), 8) || '-' || lpad(v_n::text, 3, '0'), 'LIFECYCLE')
    returning task_id into v_task;
    insert into wfo.wfo_lifecycle_task (organization_id, employee_process_id, wfo_task_id, source_template_task_id, task_code,
      phase_code, phase_order, task_order, swim_lane_persona, task_kind, requires_approval, approval_strategy, is_security_revocation)
    values (v_org, v_proc, v_task, v_tt.process_template_task_id, v_tt.task_code, v_tt.phase_code, v_tt.phase_order, v_tt.task_order,
      v_tt.swim_lane_persona, v_tt.task_kind, v_tt.requires_approval, v_tt.approval_strategy, v_tt.is_security_revocation)
    returning lifecycle_task_id into v_lt;
    insert into wfo.wfo_lifecycle_requirement (organization_id, employee_process_id, lifecycle_task_id, source_requirement_id,
      requirement_code, requirement_name, requirement_level, satisfaction_rule, min_accepted, accepted_document_type_ids,
      checkpoint_phase_code, requires_review, allow_reuse_of_accepted)
    select v_org, v_proc, v_lt, r.process_template_requirement_id, r.requirement_code, r.requirement_name,
      case when r.requirement_level = 'OPTIONAL' then 'OPTIONAL' else 'REQUIRED' end,
      r.satisfaction_rule, r.min_accepted,
      array(select rt.document_type_id from wfo.wfo_process_template_requirement_type rt where rt.process_template_requirement_id = r.process_template_requirement_id),
      r.checkpoint_phase_code, r.requires_review, r.allow_reuse_of_accepted
    from wfo.wfo_process_template_requirement r
    where r.process_template_task_id = v_tt.process_template_task_id
      and (r.requirement_level <> 'CONDITIONAL' or p_context @> r.condition_jsonb);
  end loop;

  insert into wfo.wfo_lifecycle_task_dependency (organization_id, employee_process_id, lifecycle_task_id, depends_on_lifecycle_task_id, dependency_type)
  select v_org, v_proc, a.lifecycle_task_id, b.lifecycle_task_id, d.dependency_type
  from wfo.wfo_process_template_task_dependency d
  join wfo.wfo_lifecycle_task a on a.employee_process_id = v_proc and a.source_template_task_id = d.task_id
  join wfo.wfo_lifecycle_task b on b.employee_process_id = v_proc and b.source_template_task_id = d.depends_on_task_id
  where d.process_template_id = v_tpl.process_template_id;

  insert into wfo.wfo_integration_event (organization_id, employee_process_id, event_type, correlation_id, idempotency_key, payload)
  select v_org, v_proc, p_journey_type || '_JOURNEY_STARTED', p.correlation_id, 'start:' || v_proc,
         jsonb_build_object('employee_process_id', v_proc, 'template_version', v_tpl.version_number)
  from wfo.wfo_employee_process p where p.employee_process_id = v_proc;

  return jsonb_build_object('employee_process_id', v_proc, 'replayed', false, 'tasks_created', v_n);
exception when unique_violation then
  -- Concurrent equivalent request won the race: return its result rather than a duplicate.
  select * into v_existing from wfo.wfo_employee_process where organization_id = v_org and client_request_id = p_client_request_id;
  if found then return jsonb_build_object('employee_process_id', v_existing.employee_process_id, 'replayed', true); end if;
  raise;
end $$;

-- ---------------------------------------------------------------- review evidence
create or replace function wfo.fn_review_employee_document(p_employee_document_id uuid, p_decision text, p_reason text default null)
returns jsonb language plpgsql security definer set search_path = wfo, pg_temp as $$
declare v_org bigint := admin.fn_caller_organization_id(); v_doc wfo.wfo_employee_document;
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_DOC_COMPLIANCE'], 'APPROVE') then
    raise exception 'Not authorized to review documents.' using errcode = '42501';
  end if;
  if p_decision not in ('UNDER_REVIEW','ACCEPTED','REJECTED') then raise exception 'Unknown decision.' using errcode = '22023'; end if;
  if p_decision = 'REJECTED' and btrim(coalesce(p_reason, '')) = '' then raise exception 'A rejection needs a reason.' using errcode = '23514'; end if;
  select * into v_doc from wfo.wfo_employee_document where employee_document_id = p_employee_document_id and organization_id = v_org for update;
  if not found then raise exception 'Document not found.' using errcode = 'P0002'; end if;
  -- Corrective pass: only evidence rows are reviewable, and only while undecided. A decided version is
  -- never re-decided; changed content arrives as a new version (02 supersedes the old one).
  if v_doc.document_type_id is null then raise exception 'Resumes are not reviewable evidence.' using errcode = '22023'; end if;
  if v_doc.review_status not in ('SUBMITTED','UNDER_REVIEW') then
    raise exception 'This version is already %; a new version must be submitted.', v_doc.review_status using errcode = '55000';
  end if;
  -- Reviewers do not review their own uploads.
  if v_doc.submitted_by = admin.fn_caller_user_id() then raise exception 'You cannot review your own submission.' using errcode = '42501'; end if;
  -- No session flag: the 02 guard trusts this function because it runs as its owner, not as a client role.
  update wfo.wfo_employee_document set review_status = p_decision,
    reviewed_by = case when p_decision = 'UNDER_REVIEW' then null else admin.fn_caller_user_id() end,
    reviewed_at = case when p_decision = 'UNDER_REVIEW' then null else now() end,
    rejection_reason = case when p_decision = 'REJECTED' then p_reason end
  where employee_document_id = v_doc.employee_document_id;
  return jsonb_build_object('employee_document_id', v_doc.employee_document_id, 'review_status', p_decision);
end $$;

-- ---------------------------------------------------------------- is a requirement satisfied?
create or replace function wfo.fn_lifecycle_requirement_satisfied(p_lifecycle_requirement_id uuid)
returns boolean language sql stable security definer set search_path = wfo, pg_temp as $$
  with r as (select * from wfo.wfo_lifecycle_requirement where lifecycle_requirement_id = p_lifecycle_requirement_id),
  ok as (
    select distinct d.document_type_id
    from r join wfo.wfo_lifecycle_task_evidence e on e.lifecycle_requirement_id = r.lifecycle_requirement_id
    join wfo.wfo_employee_document d on d.employee_document_id = e.employee_document_id
    where d.document_type_id = any(r.accepted_document_type_ids)
      and (d.expires_on is null or d.expires_on >= current_date)
      and d.review_status = case when r.requires_review then 'ACCEPTED' else d.review_status end
      and d.review_status not in ('REJECTED','EXPIRED','SUPERSEDED'))
  select case
    when r.requirement_level = 'OPTIONAL' or r.exception_approved_by is not null then true
    when r.satisfaction_rule = 'ONE_OF' then (select count(*) from ok) >= 1
    when r.satisfaction_rule = 'ALL_OF' then (select count(*) from ok) >= cardinality(r.accepted_document_type_ids)
    else (select count(*) from ok) >= r.min_accepted end
  from r
$$;

-- ---------------------------------------------------------------- complete a lifecycle task
create or replace function wfo.fn_complete_lifecycle_task(p_lifecycle_task_id uuid, p_urgent_override_reason text default null)
returns jsonb language plpgsql security definer set search_path = wfo, pg_temp as $$
declare
  v_org bigint := admin.fn_caller_organization_id(); v_lt wfo.wfo_lifecycle_task; v_task wfo.wfo_task;
  v_proc wfo.wfo_employee_process; v_is_assignee boolean; v_override boolean := false;
begin
  select * into v_lt from wfo.wfo_lifecycle_task where lifecycle_task_id = p_lifecycle_task_id and organization_id = v_org;
  if not found then raise exception 'Task not found.' using errcode = 'P0002'; end if;
  select * into v_task from wfo.wfo_task where task_id = v_lt.wfo_task_id for update;
  select * into v_proc from wfo.wfo_employee_process where employee_process_id = v_lt.employee_process_id;
  v_is_assignee := v_task.assigned_employee_id is not null and v_task.assigned_employee_id = wfo.fn_current_employee_id();
  if not (v_is_assignee or admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_LIFECYCLE'], 'UPDATE')) then
    raise exception 'Not authorized to complete this task.' using errcode = '42501';
  end if;
  if v_task.status in ('done','cancelled') then
    return jsonb_build_object('lifecycle_task_id', v_lt.lifecycle_task_id, 'status', v_task.status, 'replayed', true);
  end if;
  if v_proc.process_status not in ('ACTIVE') then raise exception 'Journey is not active.' using errcode = '23514'; end if;

  -- Urgent security revocation may skip ordinary predecessors, never silently: authorized + reasoned.
  if v_lt.is_security_revocation and v_proc.is_urgent_revocation and p_urgent_override_reason is not null then
    if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_LIFECYCLE'], 'APPROVE') then
      raise exception 'Urgent override requires lifecycle APPROVE.' using errcode = '42501';
    end if;
    v_override := true;
  end if;

  if not v_override and exists (
    select 1 from wfo.wfo_lifecycle_task_dependency d join wfo.wfo_lifecycle_task p on p.lifecycle_task_id = d.depends_on_lifecycle_task_id
    join wfo.wfo_task t on t.task_id = p.wfo_task_id
    where d.lifecycle_task_id = v_lt.lifecycle_task_id
      and (t.status <> 'done' or (d.dependency_type = 'APPROVAL_REQUIRED' and not exists (
        select 1 from wfo.wfo_lifecycle_task_approval a where a.lifecycle_task_id = p.lifecycle_task_id and a.approval_status = 'APPROVED')))) then
    raise exception 'Dependencies are not satisfied.' using errcode = '23514';
  end if;
  if exists (select 1 from wfo.wfo_lifecycle_requirement r where r.lifecycle_task_id = v_lt.lifecycle_task_id
             and not wfo.fn_lifecycle_requirement_satisfied(r.lifecycle_requirement_id)) then
    raise exception 'Required evidence is missing, rejected, expired or unreviewed.' using errcode = '23514';
  end if;
  if v_lt.requires_approval and not exists (select 1 from wfo.wfo_lifecycle_task_approval a
      where a.lifecycle_task_id = v_lt.lifecycle_task_id and a.approval_status = 'APPROVED') then
    raise exception 'Approval is required before completion.' using errcode = '23514';
  end if;

  update wfo.wfo_lifecycle_task_evidence e set satisfied_completion = true
   from wfo.wfo_lifecycle_requirement r where r.lifecycle_requirement_id = e.lifecycle_requirement_id and r.lifecycle_task_id = v_lt.lifecycle_task_id;
  update wfo.wfo_task set status = 'done', completed_at = now(), completed_by = admin.fn_caller_user_id() where task_id = v_task.task_id;

  insert into wfo.wfo_integration_event (organization_id, employee_process_id, event_type, correlation_id, idempotency_key, payload)
  values (v_org, v_proc.employee_process_id, 'LIFECYCLE_TASK_COMPLETED', v_proc.correlation_id, 'complete:' || v_lt.lifecycle_task_id,
          jsonb_build_object('lifecycle_task_id', v_lt.lifecycle_task_id, 'task_code', v_lt.task_code, 'urgent_override', v_override))
  on conflict (organization_id, idempotency_key) do nothing;
  -- The override reason goes to the audit trail, not the outbox payload (it may contain free text).
  if v_override then
    raise log 'wfo urgent override lifecycle_task=% by user=%', v_lt.lifecycle_task_id, admin.fn_caller_user_id();
  end if;
  return jsonb_build_object('lifecycle_task_id', v_lt.lifecycle_task_id, 'status', 'done', 'urgent_override', v_override);
end $$;

revoke all on function wfo.fn_publish_process_template(uuid, text, boolean) from public, anon;
revoke all on function wfo.fn_start_employee_journey(uuid, text, uuid, jsonb) from public, anon;
revoke all on function wfo.fn_review_employee_document(uuid, text, text) from public, anon;
revoke all on function wfo.fn_lifecycle_requirement_satisfied(uuid) from public, anon;
revoke all on function wfo.fn_complete_lifecycle_task(uuid, text) from public, anon;
grant execute on function wfo.fn_publish_process_template(uuid, text, boolean) to authenticated;
grant execute on function wfo.fn_start_employee_journey(uuid, text, uuid, jsonb) to authenticated;
grant execute on function wfo.fn_review_employee_document(uuid, text, text) to authenticated;
grant execute on function wfo.fn_complete_lifecycle_task(uuid, text) to authenticated;

commit;
notify pgrst, 'reload schema';
