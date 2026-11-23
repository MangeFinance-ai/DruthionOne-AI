-- PROPOSED -- NOT APPLIED. Fills the second gap documented live in LifecyclePage.tsx's
-- <PendingBackend> note: "Linking submitted evidence to a requirement... has no server function
-- yet. Tasks with document requirements cannot be completed until that exists." Lives outside
-- supabase/migrations/ on purpose so nothing auto-applies it. On approval it is promoted to a
-- timestamped migration with its rollback in supabase/ats-adoption/rollbacks/.
--
-- wfo.fn_link_lifecycle_evidence(p_lifecycle_requirement_id, p_employee_document_id) -- the
-- employee (or HR/Admin on their behalf) points an already-uploaded wfo_employee_document at one
-- of their journey's open requirements. Validates: same organization; the document's employee is
-- the journey's employee; the document's document_type_id is one of the requirement's
-- accepted_document_type_ids; the document is not REJECTED/EXPIRED/SUPERSEDED; no duplicate link
-- to the same requirement. wfo.fn_lifecycle_requirement_satisfied(...) (already live, unchanged)
-- is exactly what reads the row this function inserts -- that is the join this whole gap was
-- waiting on, nothing about that function changes here.
--
-- Records itself in supabase_migrations.schema_migrations as 20261018100000 inside the same
-- transaction. Its copy in supabase/migrations/20261018100000_wfo_lifecycle_evidence_link.sql is
-- identical.

begin;

do $preflight$
begin
  if to_regclass('wfo.wfo_lifecycle_task_evidence') is null
     or to_regclass('wfo.wfo_lifecycle_requirement') is null
     or to_regclass('wfo.wfo_employee_document') is null then
    raise exception 'Expected evidence/requirement tables not found. Nothing was changed.';
  end if;
end $preflight$;

CREATE OR REPLACE FUNCTION wfo.fn_link_lifecycle_evidence(
  p_lifecycle_requirement_id uuid,
  p_employee_document_id uuid
)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare
  v_org  bigint := admin.fn_caller_organization_id();
  v_emp  uuid   := wfo.fn_current_employee_id();
  v_req  wfo.wfo_lifecycle_requirement;
  v_doc  wfo.wfo_employee_document;
  v_proc wfo.wfo_employee_process;
  v_id   uuid;
begin
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.'
      using errcode = '42501', hint = 'must_change_password';
  end if;
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if auth.uid() is null then
    raise exception 'No signed-in application user.' using errcode = '28000';
  end if;
  if p_lifecycle_requirement_id is null or p_employee_document_id is null then
    raise exception 'A requirement and a document are required.' using errcode = '22023';
  end if;

  select * into v_req from wfo.wfo_lifecycle_requirement
  where lifecycle_requirement_id = p_lifecycle_requirement_id and organization_id = v_org;
  if not found then raise exception 'Requirement not found.' using errcode = 'P0002'; end if;

  select * into v_proc from wfo.wfo_employee_process
  where employee_process_id = v_req.employee_process_id and organization_id = v_org;
  if not found then raise exception 'Journey not found.' using errcode = 'P0002'; end if;

  -- The employee themselves, or anyone with WFO_HR_LIFECYCLE UPDATE (HR acting on their behalf).
  if not (
    v_proc.employee_id = v_emp
    or admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_LIFECYCLE'], 'UPDATE')
  ) then
    raise exception 'Not authorized to attach evidence to this requirement.' using errcode = '42501';
  end if;

  select * into v_doc from wfo.wfo_employee_document
  where employee_document_id = p_employee_document_id and organization_id = v_org;
  if not found then raise exception 'Document not found.' using errcode = 'P0002'; end if;

  if v_doc.employee_id is distinct from v_proc.employee_id then
    raise exception 'That document does not belong to this journey''s employee.' using errcode = '23514';
  end if;
  if v_doc.document_type_id is null or not (v_doc.document_type_id = any(v_req.accepted_document_type_ids)) then
    raise exception 'That document type is not accepted for this requirement.' using errcode = '23514';
  end if;
  if v_doc.review_status in ('REJECTED', 'EXPIRED', 'SUPERSEDED') then
    raise exception 'A % document cannot satisfy a requirement.', v_doc.review_status using errcode = '23514';
  end if;

  -- Idempotent: the same document already linked to the same requirement returns as-is.
  select lifecycle_task_evidence_id into v_id
  from wfo.wfo_lifecycle_task_evidence
  where lifecycle_requirement_id = p_lifecycle_requirement_id and employee_document_id = p_employee_document_id;
  if found then
    return jsonb_build_object('lifecycle_task_evidence_id', v_id, 'replayed', true);
  end if;

  insert into wfo.wfo_lifecycle_task_evidence (
    organization_id, lifecycle_requirement_id, employee_document_id, linked_by_auth_user_id)
  values (v_org, p_lifecycle_requirement_id, p_employee_document_id, auth.uid())
  returning lifecycle_task_evidence_id into v_id;

  return jsonb_build_object(
    'lifecycle_task_evidence_id', v_id,
    'requirement_satisfied', wfo.fn_lifecycle_requirement_satisfied(p_lifecycle_requirement_id),
    'replayed', false);
end;
$function$
;

revoke execute on function wfo.fn_link_lifecycle_evidence(uuid, uuid) from public, anon;
grant execute on function wfo.fn_link_lifecycle_evidence(uuid, uuid) to authenticated;

do $postcheck$
begin
  if has_function_privilege('anon', 'wfo.fn_link_lifecycle_evidence(uuid,uuid)', 'EXECUTE') then
    raise exception 'Postcondition failed: anon can execute fn_link_lifecycle_evidence.';
  end if;
  if not has_function_privilege('authenticated', 'wfo.fn_link_lifecycle_evidence(uuid,uuid)', 'EXECUTE') then
    raise exception 'Postcondition failed: authenticated cannot execute fn_link_lifecycle_evidence.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name)
values ('20261018100000', 'wfo_lifecycle_evidence_link');

commit;

-- ── Read-only verify script (run after applying) ──────────────────────────────
-- select proname, has_function_privilege('authenticated', oid, 'EXECUTE') as auth_can_exec,
--        has_function_privilege('anon', oid, 'EXECUTE') as anon_can_exec
-- from pg_proc where proname = 'fn_link_lifecycle_evidence' and pronamespace = 'wfo'::regnamespace;
