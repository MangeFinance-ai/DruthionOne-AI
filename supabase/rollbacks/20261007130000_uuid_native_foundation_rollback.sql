-- Rollback for 20261007130000_uuid_native_foundation.sql. Restores the exact prior policies, trigger functions, triggers and views, and the structure.
-- The numeric user_id columns are restored to NOT NULL ONLY if no row has lost its value (rows written after the cutover carry NULL there; the rollback then
-- refuses and says so -- backfill user_id from app_user by auth_user_id first).
begin;
drop view if exists admin.v_organization_user_access;
create view admin.v_organization_user_access as SELECT o.organization_id,
    o.organization_code,
    o.organization_name,
    au.user_id,
    au.user_code,
    au.display_name,
    au.status AS user_status,
    r.role_id,
    r.role_code,
    r.role_name,
    a.application_id,
    a.application_code,
    a.application_name,
    ur.status AS access_active,
    ur.assigned_at,
    ur.deactivated_at
   FROM admin.organization o
     JOIN admin.user_role ur ON ur.organization_id = o.organization_id
     JOIN admin.app_user au ON au.user_id = ur.user_id
     JOIN admin.role r ON r.role_id = ur.role_id
     JOIN admin.application a ON a.application_id = ur.application_id;;
drop view if exists admin.v_user_effective_access;
create view admin.v_user_effective_access as SELECT au.user_id,
    au.user_code,
    au.display_name,
    au.email,
    ur.organization_id,
    o.organization_name,
    a.application_id,
    a.application_code,
    a.application_name,
    r.role_id,
    r.role_code,
    r.role_name,
    ai.interface_id,
    ai.interface_code,
    ai.interface_name,
    p.privilege_code,
    ur.status AS assignment_status
   FROM admin.user_role ur
     JOIN admin.app_user au ON au.user_id = ur.user_id
     JOIN admin.organization o ON o.organization_id = ur.organization_id
     JOIN admin.application a ON a.application_id = ur.application_id
     JOIN admin.role r ON r.role_id = ur.role_id
     JOIN admin.role_interface_privilege rip ON rip.role_id = ur.role_id AND rip.interface_id = ur.interface_id AND rip.status = true AND rip.effect::text = 'ALLOW'::text
     JOIN admin.application_interface ai ON ai.interface_id = rip.interface_id
     JOIN admin.privilege p ON p.privilege_id = rip.privilege_id AND p.status = true;;
revoke all on admin.v_organization_user_access, admin.v_user_effective_access from public, anon, authenticated;
grant select on admin.v_organization_user_access, admin.v_user_effective_access to service_role;

alter policy application_interface_select on admin.application_interface
  using (admin.fn_is_active_app_user());
alter policy application_module_select on admin.application_module
  using (admin.fn_is_active_app_user());
alter policy application_select on admin.application
  using (admin.fn_is_active_app_user());
alter policy city_select on admin.city
  using (admin.fn_is_active_app_user());
alter policy country_select on admin.country
  using (admin.fn_is_active_app_user());
alter policy mfin_code_list_select on admin.code_list
  using (( SELECT mfin.fn_mfin_is_active_app_user() AS fn_mfin_is_active_app_user));
alter policy mfin_code_value_select on admin.code_value
  using ((((organization_id IS NULL) AND ( SELECT mfin.fn_mfin_is_active_app_user() AS fn_mfin_is_active_app_user)) OR (organization_id = ANY (( SELECT mfin.fn_mfin_privileged_orgs(ARRAY['MFIN_ADM_CODELIST'::text, 'MFIN_MI_PAYMENT'::text, 'MFIN_MO_PAYMENT'::text], 'READ'::text) AS fn_mfin_privileged_orgs)::bigint[]))));
alter policy privilege_select on admin.privilege
  using (admin.fn_is_active_app_user());
alter policy role_application_select on admin.role_application
  using (admin.fn_is_active_app_user());
alter policy state_select on admin.state
  using (admin.fn_is_active_app_user());
alter policy user_context_select on admin.user_context
  using ((user_id = admin.fn_caller_user_id()));
alter policy user_creation_request_select on admin.user_creation_request
  using ((admin.fn_is_confirmed_administrator() OR (requested_by_user_id = admin.fn_caller_user_id()) OR (manager_user_id = admin.fn_caller_user_id())));
alter policy user_organization_select on admin.user_organization
  using (((user_id = admin.fn_caller_user_id()) OR admin.fn_is_confirmed_administrator_in_org(organization_id) OR (admin.fn_can_access_organization(organization_id) AND admin.fn_has_interface_privilege_in_org_or_ancestor(organization_id, ARRAY['APP_USERS'::text, 'USER_ROLES'::text, 'ACCESS_CONTROL'::text], 'READ'::text))));
alter policy user_role_select on admin.user_role
  using (((user_id = admin.fn_caller_user_id()) OR admin.fn_is_confirmed_administrator_in_org(organization_id) OR (admin.fn_can_access_organization(organization_id) AND admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['USER_ROLES'::text, 'ACCESS_ASSIGNMENTS'::text, 'ACCESS_USER_ASSIGNMENTS'::text, 'ROLE_INTERFACES'::text, 'ACCESS_ROLE_PERMISSIONS'::text], 'READ'::text))));
alter policy user_login_session_select on app_audit.user_login_session
  using ((admin.fn_is_confirmed_administrator() OR (app_user_id = admin.fn_caller_user_id())));
alter policy mfin_currency_select on mfin.currency
  using (mfin.fn_mfin_is_active_app_user());
alter policy wfo_employee_address_self_select on wfo.wfo_employee_address
  using ((admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_CONTACT'::text], 'READ'::text) AND (EXISTS ( SELECT 1
   FROM wfo.wfo_employee e
  WHERE ((e.organization_id = wfo_employee_address.organization_id) AND (e.employee_id = wfo_employee_address.employee_id) AND (e.app_user_id IS NOT NULL) AND (e.app_user_id = admin.fn_caller_user_id()))))));
alter policy wfo_employee_contact_self_select on wfo.wfo_employee_contact
  using ((admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_CONTACT'::text], 'READ'::text) AND (EXISTS ( SELECT 1
   FROM wfo.wfo_employee e
  WHERE ((e.organization_id = wfo_employee_contact.organization_id) AND (e.employee_id = wfo_employee_contact.employee_id) AND (e.app_user_id IS NOT NULL) AND (e.app_user_id = admin.fn_caller_user_id()))))));
alter policy wfo_employee_document_evidence_scope on wfo.wfo_employee_document
  with check (((document_type_id IS NULL) OR (admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_TASK'::text], 'CREATE'::text) AND (EXISTS ( SELECT 1
   FROM wfo.wfo_employee e
  WHERE ((e.organization_id = wfo_employee_document.organization_id) AND (e.employee_id = wfo_employee_document.employee_id) AND (e.app_user_id IS NOT NULL) AND (e.app_user_id = admin.fn_caller_user_id())))))));
alter policy wfo_employee_document_evidence_self_select on wfo.wfo_employee_document
  using (((document_type_id IS NOT NULL) AND (organization_id = ( SELECT admin.fn_caller_organization_id() AS fn_caller_organization_id)) AND admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_TASK'::text], 'READ'::text) AND (EXISTS ( SELECT 1
   FROM wfo.wfo_employee e
  WHERE ((e.organization_id = wfo_employee_document.organization_id) AND (e.employee_id = wfo_employee_document.employee_id) AND (e.app_user_id IS NOT NULL) AND (e.app_user_id = admin.fn_caller_user_id()))))));
alter policy wfo_employee_document_self_insert on wfo.wfo_employee_document
  with check ((admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_RESUME'::text], 'CREATE'::text) AND (EXISTS ( SELECT 1
   FROM wfo.wfo_employee e
  WHERE ((e.organization_id = wfo_employee_document.organization_id) AND (e.employee_id = wfo_employee_document.employee_id) AND (e.app_user_id IS NOT NULL) AND (e.app_user_id = admin.fn_caller_user_id()))))));
alter policy wfo_employee_document_self_update on wfo.wfo_employee_document
  using ((admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_RESUME'::text], 'UPDATE'::text) AND (EXISTS ( SELECT 1
   FROM wfo.wfo_employee e
  WHERE ((e.organization_id = wfo_employee_document.organization_id) AND (e.employee_id = wfo_employee_document.employee_id) AND (e.app_user_id IS NOT NULL) AND (e.app_user_id = admin.fn_caller_user_id()))))))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_RESUME'::text], 'UPDATE'::text));
alter policy wfo_employee_document_task_insert on wfo.wfo_employee_document
  with check (((document_type_id IS NOT NULL) AND admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_TASK'::text], 'CREATE'::text) AND (EXISTS ( SELECT 1
   FROM wfo.wfo_employee e
  WHERE ((e.organization_id = wfo_employee_document.organization_id) AND (e.employee_id = wfo_employee_document.employee_id) AND (e.app_user_id IS NOT NULL) AND (e.app_user_id = admin.fn_caller_user_id()))))));
alter policy wfo_employee_profile_select on wfo.wfo_employee
  using (((app_user_id IS NOT NULL) AND (app_user_id = admin.fn_caller_user_id()) AND admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_PROFILE'::text], 'READ'::text)));
alter policy wfo_employee_skill_self_insert on wfo.wfo_employee_skill
  with check (((is_verified = false) AND admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_SKILL'::text], 'CREATE'::text) AND (EXISTS ( SELECT 1
   FROM wfo.wfo_employee e
  WHERE ((e.organization_id = wfo_employee_skill.organization_id) AND (e.employee_id = wfo_employee_skill.employee_id) AND (e.app_user_id IS NOT NULL) AND (e.app_user_id = admin.fn_caller_user_id()))))));
alter policy wfo_employee_skill_self_select on wfo.wfo_employee_skill
  using ((admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_SKILL'::text], 'READ'::text) AND (EXISTS ( SELECT 1
   FROM wfo.wfo_employee e
  WHERE ((e.organization_id = wfo_employee_skill.organization_id) AND (e.employee_id = wfo_employee_skill.employee_id) AND (e.app_user_id IS NOT NULL) AND (e.app_user_id = admin.fn_caller_user_id()))))));
alter policy wfo_employee_skill_self_update on wfo.wfo_employee_skill
  using ((admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_SKILL'::text], 'UPDATE'::text) AND (EXISTS ( SELECT 1
   FROM wfo.wfo_employee e
  WHERE ((e.organization_id = wfo_employee_skill.organization_id) AND (e.employee_id = wfo_employee_skill.employee_id) AND (e.app_user_id IS NOT NULL) AND (e.app_user_id = admin.fn_caller_user_id()))))))
  with check (((is_verified = false) AND admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_SKILL'::text], 'UPDATE'::text)));

CREATE OR REPLACE FUNCTION wfo.fn_wfo_department_stamp_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_user_id bigint;
begin
  v_user_id := admin.fn_caller_user_id();

  if tg_op = 'INSERT' then
    new.created_by := v_user_id;
    new.created_at := now();
  else
    if new.department_id is distinct from old.department_id then
      raise exception 'wfo_department.department_id is immutable.' using errcode = '23514';
    end if;
    if new.organization_id is distinct from old.organization_id then
      raise exception 'wfo_department.organization_id is immutable: a department cannot move between organizations.'
        using errcode = '23514';
    end if;
    new.created_by := old.created_by;
    new.created_at := old.created_at;
  end if;

  new.updated_by := v_user_id;
  new.updated_at := now();
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_employee_certification_stamp_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
begin
  if tg_op = 'INSERT' then
    new.created_by := admin.fn_caller_user_id();
    new.updated_by := admin.fn_caller_user_id();
  else
    new.updated_by := admin.fn_caller_user_id();
    new.created_by := old.created_by;
  end if;
  new.updated_at := now();
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_employee_document_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare v_client boolean := current_user in ('authenticated', 'anon');
begin
  if tg_op = 'DELETE' then
    if old.document_type_id is not null and old.review_status <> 'SUBMITTED' then
      raise exception 'Reviewed evidence is never deleted; it is superseded by a new version.' using errcode = '42501';
    end if;
    return old;
  end if;

  if tg_op = 'INSERT' then
    if new.document_type_id is null then return new; end if;  -- resume row: legacy behaviour
    if v_client and (new.reviewed_by is not null or new.reviewed_at is not null or new.rejection_reason is not null
                     or coalesce(new.review_status, 'SUBMITTED') <> 'SUBMITTED') then
      raise exception 'New evidence must start as SUBMITTED.' using errcode = '42501';
    end if;
    new.review_status := 'SUBMITTED';
    new.reviewed_by := null; new.reviewed_at := null; new.rejection_reason := null;
    new.submitted_by := admin.fn_caller_user_id();
    new.version_number := wfo.fn_wfo_next_evidence_version(new.organization_id, new.employee_id, new.document_type_id);
    if not wfo.fn_wfo_storage_object_exists('employee-documents', new.storage_path) then
      raise exception 'Upload the file before registering its evidence row.' using errcode = '23503';
    end if;
    return new;
  end if;

  -- UPDATE. Identity of the row never changes, for either kind (closes the legacy self_update gap
  -- whose WITH CHECK does not re-assert own-row ownership).
  if (new.employee_id, new.organization_id, new.document_type, new.document_type_id)
     is distinct from (old.employee_id, old.organization_id, old.document_type, old.document_type_id) then
    raise exception 'Document owner and type are immutable.' using errcode = '42501';
  end if;
  if new.document_type_id is null then return new; end if;  -- resume row: file may be replaced in place

  if (new.storage_path, new.file_name, new.mime_type, new.file_size, new.version_number, new.issuing_country_code,
      new.expires_on, new.submitted_by, new.uploaded_at)
     is distinct from
     (old.storage_path, old.file_name, old.mime_type, old.file_size, old.version_number, old.issuing_country_code,
      old.expires_on, old.submitted_by, old.uploaded_at) then
    raise exception 'Evidence content is immutable; submit a new version instead.' using errcode = '42501';
  end if;
  if v_client and (new.review_status, new.reviewed_by, new.reviewed_at, new.rejection_reason)
        is distinct from (old.review_status, old.reviewed_by, old.reviewed_at, old.rejection_reason) then
    raise exception 'Review fields change only through wfo.fn_review_employee_document.' using errcode = '42501';
  end if;
  return new;
end $function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_employee_document_stamp_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
begin
  if tg_op = 'INSERT' then
    new.created_by := admin.fn_caller_user_id();
    new.updated_by := admin.fn_caller_user_id();
  else
    new.updated_by := admin.fn_caller_user_id();
    new.created_by := old.created_by;
  end if;
  new.updated_at := now();
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_employee_job_history_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_user_id bigint := admin.fn_caller_user_id();
begin
  if tg_op = 'INSERT' then
    new.created_by := v_user_id;
    new.created_at := now();
  else
    if new.employee_job_history_id is distinct from old.employee_job_history_id
       or new.employee_id is distinct from old.employee_id
       or new.organization_id is distinct from old.organization_id then
      raise exception 'wfo_employee_job_history: the row id, employee and organization are immutable.'
        using errcode = '23514';
    end if;
    new.created_by := old.created_by;
    new.created_at := old.created_at;
  end if;
  new.updated_by := v_user_id;
  new.updated_at := now();

  -- Checked here, not only by the CHECK constraint: constraints run AFTER this trigger, and
  -- daterange() below would otherwise fail with a less useful message.
  if new.effective_to is not null and new.effective_to < new.effective_from then
    raise exception 'wfo_employee_job_history_period: effective_to (%) is before effective_from (%).',
      new.effective_to, new.effective_from using errcode = '23514';
  end if;

  -- Serialize every period change for this employee, then refuse any overlap.
  perform pg_advisory_xact_lock(hashtextextended('wfo.wfo_employee_job_history:' || new.employee_id::text, 0));
  if exists (
    select 1 from wfo.wfo_employee_job_history h
    where h.employee_id = new.employee_id
      and h.employee_job_history_id <> new.employee_job_history_id
      and daterange(h.effective_from, h.effective_to, '[]') && daterange(new.effective_from, new.effective_to, '[]')
  ) then
    raise exception 'Job history for employee % would overlap an existing period (% .. %).',
      new.employee_id, new.effective_from, coalesce(new.effective_to::text, 'open')
      using errcode = '23P01';
  end if;
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_employee_manager_history_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_user_id bigint := admin.fn_caller_user_id();
begin
  if tg_op = 'INSERT' then
    new.created_by := v_user_id;
    new.created_at := now();
  else
    if new.employee_manager_history_id is distinct from old.employee_manager_history_id
       or new.employee_id is distinct from old.employee_id
       or new.organization_id is distinct from old.organization_id then
      raise exception 'wfo_employee_manager_history: the row id, employee and organization are immutable.'
        using errcode = '23514';
    end if;
    new.created_by := old.created_by;
    new.created_at := old.created_at;
  end if;
  new.updated_by := v_user_id;
  new.updated_at := now();

  -- Checked here, not only by the CHECK constraint: constraints run AFTER this trigger, and
  -- daterange() below would otherwise fail with a less useful message.
  if new.effective_to is not null and new.effective_to < new.effective_from then
    raise exception 'wfo_employee_manager_history_period: effective_to (%) is before effective_from (%).',
      new.effective_to, new.effective_from using errcode = '23514';
  end if;

  -- Serialize every period change for this employee, then refuse any overlap.
  perform pg_advisory_xact_lock(hashtextextended('wfo.wfo_employee_manager_history:' || new.employee_id::text, 0));
  if exists (
    select 1 from wfo.wfo_employee_manager_history h
    where h.employee_id = new.employee_id
      and h.employee_manager_history_id <> new.employee_manager_history_id
      and daterange(h.effective_from, h.effective_to, '[]') && daterange(new.effective_from, new.effective_to, '[]')
  ) then
    raise exception 'Manager history for employee % would overlap an existing period (% .. %).',
      new.employee_id, new.effective_from, coalesce(new.effective_to::text, 'open')
      using errcode = '23P01';
  end if;
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_employee_personal_stamp_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_user_id bigint := admin.fn_caller_user_id();
  v_col     text;
begin
  if tg_op = 'INSERT' then
    new.created_by := v_user_id;
    new.created_at := now();
  else
    if new.organization_id is distinct from old.organization_id then
      raise exception '%.organization_id is immutable.', tg_table_name using errcode = '23514';
    end if;
    foreach v_col in array coalesce(tg_argv, '{}'::text[]) loop
      if (to_jsonb(new) ->> v_col) is distinct from (to_jsonb(old) ->> v_col) then
        raise exception '%.% is immutable.', tg_table_name, v_col using errcode = '23514';
      end if;
    end loop;
    new.created_by := old.created_by;
    new.created_at := old.created_at;
  end if;
  new.updated_by := v_user_id;
  new.updated_at := now();
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_employee_project_stamp_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_user_id bigint := admin.fn_caller_user_id();
begin
  if tg_op = 'INSERT' then
    new.created_by := v_user_id;
    new.created_at := now();
  else
    if new.employee_project_id is distinct from old.employee_project_id
       or new.organization_id is distinct from old.organization_id
       or new.employee_id is distinct from old.employee_id
       or new.project_id is distinct from old.project_id then
      raise exception 'wfo_employee_project: the row id, organization, employee and project are immutable.' using errcode = '23514';
    end if;
    new.created_by := old.created_by;
    new.created_at := old.created_at;
  end if;
  new.updated_by := v_user_id;
  new.updated_at := now();
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_employee_stamp_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_user_id bigint;
begin
  -- The platform's canonical caller resolver -- not a re-implementation of it.
  -- admin.app_user does not enforce UNIQUE (auth_user_id) live, so a local lookup
  -- could diverge from what every policy in this file already trusts.
  v_user_id := admin.fn_caller_user_id();

  if tg_op = 'INSERT' then
    new.created_by := v_user_id;
    new.created_at := now();
  else
    if new.employee_id is distinct from old.employee_id then
      raise exception 'wfo_employee.employee_id is immutable.' using errcode = '23514';
    end if;
    if new.organization_id is distinct from old.organization_id then
      raise exception 'wfo_employee.organization_id is immutable: an employee record cannot move between organizations.'
        using errcode = '23514';
    end if;
    new.created_by := old.created_by;
    new.created_at := old.created_at;
  end if;

  new.updated_by := v_user_id;
  new.updated_at := now();
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_job_stamp_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_user_id bigint;
begin
  v_user_id := admin.fn_caller_user_id();

  if tg_op = 'INSERT' then
    new.created_by := v_user_id;
    new.created_at := now();
  else
    if new.job_id is distinct from old.job_id then
      raise exception 'wfo_job.job_id is immutable.' using errcode = '23514';
    end if;
    if new.organization_id is distinct from old.organization_id then
      raise exception 'wfo_job.organization_id is immutable: a job cannot move between organizations.'
        using errcode = '23514';
    end if;
    new.created_by := old.created_by;
    new.created_at := old.created_at;
  end if;

  new.updated_by := v_user_id;
  new.updated_at := now();
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_operations_stamp_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_user_id bigint := admin.fn_caller_user_id();
  v_col     text;
begin
  if tg_op = 'INSERT' then
    new.created_by := v_user_id;
    new.created_at := now();
  else
    if new.organization_id is distinct from old.organization_id then
      raise exception '%.organization_id is immutable.', tg_table_name using errcode = '23514';
    end if;
    foreach v_col in array tg_argv loop
      if (to_jsonb(new) ->> v_col) is distinct from (to_jsonb(old) ->> v_col) then
        raise exception '%.% is immutable.', tg_table_name, v_col using errcode = '23514';
      end if;
    end loop;
    new.created_by := old.created_by;
    new.created_at := old.created_at;
  end if;
  new.updated_by := v_user_id;
  new.updated_at := now();
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_skill_stamp_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_user_id bigint := admin.fn_caller_user_id();
  v_col     text;
begin
  if tg_op = 'INSERT' then
    new.created_by := v_user_id;
    new.created_at := now();
  else
    if new.organization_id is distinct from old.organization_id then
      raise exception '%.organization_id is immutable.', tg_table_name using errcode = '23514';
    end if;
    foreach v_col in array tg_argv loop
      if (to_jsonb(new) ->> v_col) is distinct from (to_jsonb(old) ->> v_col) then
        raise exception '%.% is immutable.', tg_table_name, v_col using errcode = '23514';
      end if;
    end loop;
    new.created_by := old.created_by;
    new.created_at := old.created_at;
  end if;
  new.updated_by := v_user_id;
  new.updated_at := now();
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_timesheet_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
begin
  if tg_op = 'INSERT' then
    if new.status <> 'draft' then raise exception 'Timesheets are created as draft.' using errcode = '23514'; end if;
    new.total_hours := 0; new.revision_number := 1;
    new.submitted_at := null; new.submitted_by := null; new.decided_at := null; new.decided_by := null; new.rejection_reason := null;
    return new;
  end if;
  if new.week_start is distinct from old.week_start then raise exception 'wfo_timesheet.week_start is immutable.' using errcode = '23514'; end if;

  -- The weekly total is never client-supplied. Frozen rows keep theirs (legacy rows may carry hours without entries).
  if old.status in ('submitted','approved') then new.total_hours := old.total_hours;
  else select coalesce(sum(hours), 0) into new.total_hours from wfo.wfo_timesheet_entry where timesheet_id = new.timesheet_id;
  end if;

  if new.status = old.status then
    if old.status in ('submitted','approved') then
      if new.note is distinct from old.note or new.submitted_at is distinct from old.submitted_at or new.submitted_by is distinct from old.submitted_by
         or new.decided_at is distinct from old.decided_at or new.decided_by is distinct from old.decided_by
         or new.rejection_reason is distinct from old.rejection_reason or new.revision_number is distinct from old.revision_number then
        raise exception 'A % timesheet is locked.', old.status using errcode = '55000';
      end if;
    else  -- draft / rejected: only the note and the computed total may move
      new.submitted_at := old.submitted_at; new.submitted_by := old.submitted_by; new.decided_at := old.decided_at;
      new.decided_by := old.decided_by; new.rejection_reason := old.rejection_reason; new.revision_number := old.revision_number;
    end if;
    return new;
  end if;

  if (old.status, new.status) not in (('draft','submitted'), ('submitted','approved'), ('submitted','rejected'), ('rejected','draft')) then
    raise exception 'Invalid timesheet status change % -> %.', old.status, new.status using errcode = '23514';
  end if;
  new.revision_number := old.revision_number; new.submitted_at := old.submitted_at; new.submitted_by := old.submitted_by;
  new.decided_at := old.decided_at; new.decided_by := old.decided_by;
  if new.status = 'submitted' then
    if not exists (select 1 from wfo.wfo_timesheet_entry where timesheet_id = new.timesheet_id) then
      raise exception 'An empty timesheet cannot be submitted.' using errcode = '23514';
    end if;
    new.submitted_at := now(); new.submitted_by := admin.fn_caller_user_id();
    new.decided_at := null; new.decided_by := null; new.rejection_reason := null;
  elsif new.status in ('approved','rejected') then
    if auth.uid() is not null and exists (select 1 from wfo.wfo_employee e where e.employee_id = new.employee_id and e.auth_user_id = auth.uid()) then
      raise exception 'You cannot review your own timesheet.' using errcode = '42501';
    end if;
    if new.status = 'rejected' then
      new.rejection_reason := nullif(btrim(coalesce(new.rejection_reason, '')), '');
      if new.rejection_reason is null then raise exception 'A rejection needs a reason.' using errcode = '23514'; end if;
    else new.rejection_reason := null; end if;
    new.decided_at := now(); new.decided_by := admin.fn_caller_user_id();
  else  -- rejected -> draft
    new.revision_number := old.revision_number + 1;
  end if;
  return new;
end $function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_timesheet_record_history()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare v_event text;
begin
  if tg_op = 'INSERT' then v_event := 'created';
  elsif new.status is distinct from old.status then
    v_event := case new.status when 'submitted' then 'submitted' when 'approved' then 'approved' when 'rejected' then 'rejected' else 'reopened' end;
  else return null; end if;
  insert into wfo.wfo_timesheet_history (organization_id, timesheet_id, employee_id, event_type, from_status, to_status,
    total_hours, revision_number, reason, actor_user_id, actor_auth_user_id)
  values (new.organization_id, new.timesheet_id, new.employee_id, v_event, case when tg_op = 'UPDATE' then old.status end, new.status,
    new.total_hours, new.revision_number, case when new.status = 'rejected' then new.rejection_reason end,
    admin.fn_caller_user_id(), auth.uid());
  return null;
end $function$
;

CREATE OR REPLACE FUNCTION admin.fn_stamp_org_theme_settings_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
    v_user_id bigint;
begin
    select au.user_id
      into v_user_id
    from admin.app_user au
    where au.auth_user_id = auth.uid();

    new.updated_by := v_user_id;
    new.updated_at := now();

    return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION admin.fn_stamp_theme_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
    v_user_id bigint;
begin
    select au.user_id
      into v_user_id
    from admin.app_user au
    where au.auth_user_id = auth.uid();

    if tg_op = 'INSERT' then
        new.created_by := v_user_id;
    end if;

    new.updated_at := now();

    return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION admin.fn_protect_user_organization()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$

BEGIN

    -- ---------------------------------------------------------------
    -- Active memberships require active user + active organization.
    -- ---------------------------------------------------------------

    IF NEW.status = true
       AND NOT admin.fn_is_valid_user_organization(
           NEW.user_id,
           NEW.organization_id
       )
    THEN
        RAISE EXCEPTION
            'Cannot create an active membership for user % and organization %.',
            NEW.user_id,
            NEW.organization_id;
    END IF;


    -- ---------------------------------------------------------------
    -- Customer administrators cannot move a membership between
    -- users or organizations.
    --
    -- Delete/deactivate old membership + create another explicitly.
    -- ---------------------------------------------------------------

    IF TG_OP = 'UPDATE'
       AND (
           NEW.user_id IS DISTINCT FROM OLD.user_id
           OR NEW.organization_id IS DISTINCT FROM OLD.organization_id
       )
       AND NOT admin.fn_is_confirmed_administrator()
    THEN
        RAISE EXCEPTION
            'Only a Platform Administrator may change membership ownership.';
    END IF;


    -- ---------------------------------------------------------------
    -- Audit fields
    -- ---------------------------------------------------------------

    IF TG_OP = 'INSERT' THEN

        IF NEW.assigned_by IS NULL THEN
            NEW.assigned_by := auth.uid();
        END IF;

        IF NEW.created_by IS NULL THEN
            NEW.created_by := auth.uid();
        END IF;

    ELSE

        NEW.updated_by := auth.uid();
        NEW.updated_at := now();

    END IF;


    RETURN NEW;

END;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_cleanup_membership_access()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$

DECLARE
    v_user_id bigint;
    v_organization_id bigint;
BEGIN

    IF TG_OP = 'DELETE' THEN

        v_user_id := OLD.user_id;
        v_organization_id := OLD.organization_id;

    ELSE

        v_user_id := NEW.user_id;
        v_organization_id := NEW.organization_id;

    END IF;


    IF TG_OP = 'DELETE'
       OR (
           OLD.status = true
           AND NEW.status = false
       )
    THEN

        DELETE FROM admin.user_role ur
        WHERE ur.user_id = v_user_id
          AND ur.organization_id = v_organization_id;

    END IF;


    RETURN CASE
        WHEN TG_OP = 'DELETE' THEN OLD
        ELSE NEW
    END;

END;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_validate_user_role_assignment()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
BEGIN

    IF NEW.status = true
       AND NOT admin.fn_is_valid_user_role_assignment(
           NEW.user_id,
           NEW.role_id,
           NEW.organization_id,
           NEW.application_id,
           NEW.module_id,
           NEW.interface_id
       )
    THEN

        RAISE EXCEPTION
            'Invalid user role assignment.'
        USING DETAIL =
            jsonb_build_object(
                'user_id', NEW.user_id,
                'role_id', NEW.role_id,
                'organization_id', NEW.organization_id,
                'application_id', NEW.application_id,
                'module_id', NEW.module_id,
                'interface_id', NEW.interface_id
            )::text;

    END IF;

    RETURN NEW;

END;
$function$;

drop trigger if exists trg_validate_user_role_assignment on admin.user_role;
create trigger trg_validate_user_role_assignment before insert or update of user_id, role_id, organization_id, application_id, module_id, interface_id, status
  on admin.user_role for each row execute function admin.fn_validate_user_role_assignment();
create trigger trg_assert_identity_pair before insert or update of user_id, auth_user_id on admin.user_role for each row execute function admin.fn_assert_identity_pair();
create trigger trg_assert_identity_pair before insert or update of user_id, auth_user_id on admin.user_organization for each row execute function admin.fn_assert_identity_pair();
create trigger trg_assert_identity_pair before insert or update of user_id, auth_user_id on admin.user_context for each row execute function admin.fn_assert_identity_pair();
create constraint trigger trg_validate_user_organization_primary after insert or delete or update on admin.user_organization deferrable initially deferred for each row execute function admin.fn_validate_primary_organization_consistency();
drop index if exists admin.uq_user_organization_active_primary_auth;

alter table admin.user_context drop constraint user_context_pkey;
create unique index user_context_auth_user_id_key on admin.user_context (auth_user_id);
do $r$ begin
  if exists (select 1 from admin.user_role where user_id is null) or exists (select 1 from admin.user_organization where user_id is null) or exists (select 1 from admin.user_context where user_id is null) then
    raise exception 'Rollback refused: rows with a NULL legacy user_id exist (written after the cutover). Backfill user_id from admin.app_user by auth_user_id first.';
  end if;
end $r$;
alter table admin.user_role alter column user_id set not null;
alter table admin.user_organization alter column user_id set not null;
alter table admin.user_context alter column user_id set not null;
alter table admin.user_context add constraint user_context_pkey primary key (user_id);

drop function if exists admin.fn_is_valid_user_role_assignment(uuid, bigint, bigint, bigint, bigint, bigint);
drop function if exists admin.fn_is_valid_user_organization(uuid, bigint);
drop function if exists admin.fn_display_name_for(uuid, bigint);
drop function if exists admin.fn_session_account_usable();
CREATE OR REPLACE FUNCTION admin.fn_auth_user_is_active(p_auth_user_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
  select p_auth_user_id is not null
    and exists (
      select 1
      from auth.users u
      where u.id = p_auth_user_id
        and u.deleted_at is null
        and (u.banned_until is null or u.banned_until <= now())
    )
    and coalesce(
      (select au.status from admin.app_user au where au.auth_user_id = p_auth_user_id),
      true
    );
$function$;
CREATE OR REPLACE FUNCTION admin.fn_user_holds_admin_role(p_auth_user_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
    select admin.fn_auth_user_is_active(p_auth_user_id)
       and exists (
        select 1
        from admin.user_role ur
        join admin.role r
          on r.role_id = ur.role_id
         and r.role_code = 'ADMIN'
         and r.organization_id is null
         and r.status = true
        join admin.organization o
          on o.organization_id = ur.organization_id
         and o.organization_id = admin.fn_provider_organization_id()
         and o.parent_organization_id is null
         and o.status = true
        where ur.auth_user_id = p_auth_user_id
          and ur.status = true
    );
$function$;
commit;
notify pgrst, 'reload schema';
