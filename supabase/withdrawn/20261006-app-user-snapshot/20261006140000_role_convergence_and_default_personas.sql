-- ⚠️ DO NOT APPLY AS WRITTEN (2026-10-06). Superseded by the staged app_user decommissioning plan (docs/APP-USER-DECOMMISSION-PLAN.md): the two re-issued function bodies still use admin.app_user / fn_legacy_user_id_for; the role-matrix half moves unchanged to Stage 7, the function edits are redone in Stage 6.
-- Druthion One -- role convergence and default personas.
--
-- WHAT THIS DOES (every statement is idempotent; every data change is logged for an exact rollback):
--   A. admin.application.default_admin_role_code for ROOT -> NULL. Migration 20260930250000 set it to DTS_CORE_ADMIN, contradicting the rule set by
--      20260930220000: DTS_CORE_ADMIN is a global Administration Hub TEMPLATE, never granted merely because Administration Hub is provisioned.
--      Live evidence (read 2026-10-06): every organization created since carries 24 DTS_CORE_ADMIN rows per administrator written in the SAME
--      statement as that administrator's ORG_ADMIN rows, each with an access_change_audit ASSIGN for role 38. That role includes
--      PRIVILEGES, ROLE_INTERFACES, APPLICATION_INTERFACES, APPLICATIONS and APPLICATION_MODULES -- the platform catalogue -- which no tenant
--      administrator should hold. fn_grant_application_admin_access_core already skips an application whose default is NULL.
--      THIS MIGRATION DOES NOT REVOKE the existing DTS_CORE_ADMIN assignments: that is a live data repair with its own preview
--      (supabase/repairs/20261006_role_repair_preview.sql) and needs explicit approval.
--   B. role_application rows for the standard persona roles that had none (EMPLOYEE, HRMANAGER, HRADMIN -> WFO; MFINAD -> MFIN).
--   C. Least-privilege interface grants for EMPLOYEE, HRMANAGER and HRADMIN, from docs/wfo-specs/18-wfo-remaining-screens-permissions-and-roadmap.md
--      (the authority). DEFER rows are NOT granted. HRADMIN's blanket FULL_ACCESS over 52 interfaces (ATS, My Workspace, Team...) is deactivated in
--      favour of that matrix. These three roles have ZERO active holders today (checked below -- the migration refuses otherwise), so no assignment moves.
--      WFO_ADMIN / MFIN_ADMIN / DRUTHIAI_ADMIN (full access to their OWN application), ORG_ADMIN, ADMIN, PLATFORM_ADMINISTRATOR are NOT touched.
--      MFINAD and ADUSER receive no interface grants: no specification in the repository defines them, so least privilege is none, and that is reported.
--   D. wfo.fn_provision_employee: a person who is given a LOGIN receives EMPLOYEE when Workforce Ops is effectively provisioned and EMPLOYEE is enabled
--      for the organization. admin.fn_complete_organization_setup: the new administrator also receives EMPLOYEE (and EMPLOYEE is enabled for the new
--      organization) when Workforce Ops is provisioned. Both function bodies are the EXACT live bodies of 2026-10-06 plus one clearly marked block.
--
-- Reversible: supabase/rollbacks/20261006140000_role_convergence_and_default_personas_rollback.sql (restores both function bodies, replays the log).
begin;

do $preflight$
declare v_n integer;
begin
  if (select count(*) from admin.application where application_code = 'ROOT') <> 1 then
    raise exception '20261006140000 requires exactly one ROOT application. Nothing was changed.';
  end if;
  select count(*) into v_n from admin.role where role_code in ('EMPLOYEE','HRMANAGER','HRADMIN','MFINAD') and organization_id is null;
  if v_n <> 4 then raise exception '20261006140000 expects exactly the 4 global roles EMPLOYEE, HRMANAGER, HRADMIN, MFINAD (found %). Nothing was changed.', v_n; end if;
  if exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id
             where r.role_code in ('EMPLOYEE','HRMANAGER','HRADMIN') and r.organization_id is null and ur.status = true) then
    raise exception '20261006140000 re-bases roles that must have NO active holders; one now has holders -- their rows would need fn_sync_role_holders. Nothing was changed.';
  end if;
end $preflight$;

create table if not exists admin.role_convergence_log (
  log_id        bigint generated always as identity primary key,
  migration     text not null,
  kind          text not null check (kind in ('role_application', 'role_interface_privilege', 'application_default_admin')),
  action        text not null check (action in ('INSERTED', 'REACTIVATED', 'DEACTIVATED', 'UPDATED')),
  role_id       bigint,
  row_id        text,
  detail        jsonb not null default '{}'::jsonb,
  created_at    timestamptz not null default now()
);
alter table admin.role_convergence_log enable row level security;
revoke all on admin.role_convergence_log from public, anon, authenticated;

-- ═══ A. ROOT has no automatic administrator role ═══
insert into admin.role_convergence_log (migration, kind, action, row_id, detail)
select '20261006140000', 'application_default_admin', 'UPDATED', a.application_id::text, jsonb_build_object('previous', a.default_admin_role_code)
from admin.application a
where a.application_code = 'ROOT' and a.default_admin_role_code is not null
  and not exists (select 1 from admin.role_convergence_log l where l.migration = '20261006140000' and l.kind = 'application_default_admin');
update admin.application set default_admin_role_code = null where application_code = 'ROOT' and default_admin_role_code is not null;

-- ═══ B. role_application ═══
create temporary table _ra (role_code text, application_code text) on commit drop;
insert into _ra values ('EMPLOYEE','WFO'), ('HRMANAGER','WFO'), ('HRADMIN','WFO'), ('MFINAD','MFIN');

with target as (
  select r.role_id, a.application_id from _ra x
  join admin.role r on r.role_code = x.role_code and r.organization_id is null
  join admin.application a on a.application_code = x.application_code
), reactivated as (
  update admin.role_application ra set status = true, updated_at = now()
  from target t where ra.role_id = t.role_id and ra.application_id = t.application_id and ra.status = false
  returning ra.role_application_id, ra.role_id
), logged_r as (
  insert into admin.role_convergence_log (migration, kind, action, role_id, row_id, detail)
  select '20261006140000', 'role_application', 'REACTIVATED', role_id, role_application_id::text, '{"previous_status": false}'::jsonb from reactivated
  returning 1
), inserted as (
  insert into admin.role_application (role_id, application_id, status)
  select t.role_id, t.application_id, true from target t
  where not exists (select 1 from admin.role_application ra where ra.role_id = t.role_id and ra.application_id = t.application_id)
  returning role_application_id, role_id
)
insert into admin.role_convergence_log (migration, kind, action, role_id, row_id)
select '20261006140000', 'role_application', 'INSERTED', role_id, role_application_id::text from inserted;

-- ═══ C. interface grants (docs/wfo-specs/18 ...) ═══
create temporary table _m (role_code text, interface_code text, privilege_code text) on commit drop;
insert into _m values
  ('EMPLOYEE','WFO_DASHBOARD','READ'),
  ('EMPLOYEE','WFO_MY_PROFILE','READ'),
  ('EMPLOYEE','WFO_MY_PROFILE','UPDATE'),
  ('EMPLOYEE','WFO_MY_PERSONAL','READ'),
  ('EMPLOYEE','WFO_MY_PERSONAL','UPDATE'),
  ('EMPLOYEE','WFO_MY_CONTACT','READ'),
  ('EMPLOYEE','WFO_MY_CONTACT','UPDATE'),
  ('EMPLOYEE','WFO_MY_SKILL','CREATE'),
  ('EMPLOYEE','WFO_MY_SKILL','READ'),
  ('EMPLOYEE','WFO_MY_SKILL','UPDATE'),
  ('EMPLOYEE','WFO_MY_CERTIFICATION','CREATE'),
  ('EMPLOYEE','WFO_MY_CERTIFICATION','READ'),
  ('EMPLOYEE','WFO_MY_CERTIFICATION','UPDATE'),
  ('EMPLOYEE','WFO_MY_RESUME','CREATE'),
  ('EMPLOYEE','WFO_MY_RESUME','READ'),
  ('EMPLOYEE','WFO_MY_RESUME','UPDATE'),
  ('EMPLOYEE','WFO_MY_TASK','CREATE'),
  ('EMPLOYEE','WFO_MY_TASK','READ'),
  ('EMPLOYEE','WFO_MY_TIMESHEET','CREATE'),
  ('EMPLOYEE','WFO_MY_TIMESHEET','READ'),
  ('EMPLOYEE','WFO_MY_TIMESHEET','UPDATE'),
  ('HRMANAGER','WFO_TEAM_OVERVIEW','READ'),
  ('HRMANAGER','WFO_TEAM_APPROVAL','READ'),
  ('HRMANAGER','WFO_TEAM_APPROVAL','APPROVE'),
  ('HRMANAGER','WFO_TEAM_TIMESHEET','READ'),
  ('HRMANAGER','WFO_TEAM_TIMESHEET','APPROVE'),
  ('HRMANAGER','WFO_TEAM_AVAILABILITY','READ'),
  ('HRMANAGER','WFO_HR_ORG_CHART','READ'),
  ('HRADMIN','WFO_CFG_DEPARTMENT','CREATE'),
  ('HRADMIN','WFO_CFG_DEPARTMENT','READ'),
  ('HRADMIN','WFO_CFG_DEPARTMENT','UPDATE'),
  ('HRADMIN','WFO_CFG_JOB','CREATE'),
  ('HRADMIN','WFO_CFG_JOB','READ'),
  ('HRADMIN','WFO_CFG_JOB','UPDATE'),
  ('HRADMIN','WFO_CFG_SKILL','CREATE'),
  ('HRADMIN','WFO_CFG_SKILL','READ'),
  ('HRADMIN','WFO_CFG_SKILL','UPDATE'),
  ('HRADMIN','WFO_CFG_PROCESS_TEMPLATE','CREATE'),
  ('HRADMIN','WFO_CFG_PROCESS_TEMPLATE','READ'),
  ('HRADMIN','WFO_CFG_PROCESS_TEMPLATE','UPDATE'),
  ('HRADMIN','WFO_CFG_PROCESS_TEMPLATE','DELETE'),
  ('HRADMIN','WFO_CFG_PROCESS_TEMPLATE','APPROVE'),
  ('HRADMIN','WFO_CFG_KNOWLEDGE','CREATE'),
  ('HRADMIN','WFO_CFG_KNOWLEDGE','READ'),
  ('HRADMIN','WFO_CFG_KNOWLEDGE','UPDATE'),
  ('HRADMIN','WFO_CFG_AUDIT','READ'),
  ('HRADMIN','WFO_HR_EMPLOYEE','CREATE'),
  ('HRADMIN','WFO_HR_EMPLOYEE','READ'),
  ('HRADMIN','WFO_HR_EMPLOYEE','UPDATE'),
  ('HRADMIN','WFO_HR_ORG_CHART','READ'),
  ('HRADMIN','WFO_HR_LIFECYCLE','CREATE'),
  ('HRADMIN','WFO_HR_LIFECYCLE','READ'),
  ('HRADMIN','WFO_HR_LIFECYCLE','UPDATE'),
  ('HRADMIN','WFO_HR_LIFECYCLE','APPROVE'),
  ('HRADMIN','WFO_HR_TIMESHEET','READ'),
  ('HRADMIN','WFO_HR_TIMESHEET','APPROVE'),
  ('HRADMIN','WFO_HR_DOC_COMPLIANCE','READ'),
  ('HRADMIN','WFO_HR_DOC_COMPLIANCE','APPROVE'),
  ('HRADMIN','WFO_HR_EMP_PERSONAL','CREATE'),
  ('HRADMIN','WFO_HR_EMP_PERSONAL','READ'),
  ('HRADMIN','WFO_HR_EMP_PERSONAL','UPDATE'),
  ('HRADMIN','WFO_HR_EMP_CONTACT','CREATE'),
  ('HRADMIN','WFO_HR_EMP_CONTACT','READ'),
  ('HRADMIN','WFO_HR_EMP_CONTACT','UPDATE'),
  ('HRADMIN','WFO_HR_EMP_SKILL','CREATE'),
  ('HRADMIN','WFO_HR_EMP_SKILL','READ'),
  ('HRADMIN','WFO_HR_EMP_SKILL','UPDATE'),
  ('HRADMIN','WFO_HR_EMP_COMPENSATION','CREATE'),
  ('HRADMIN','WFO_HR_EMP_COMPENSATION','READ'),
  ('HRADMIN','WFO_HR_EMP_COMPENSATION','UPDATE'),
  ('HRADMIN','WFO_HR_EMP_HISTORY','CREATE'),
  ('HRADMIN','WFO_HR_EMP_HISTORY','READ'),
  ('HRADMIN','WFO_HR_EMP_HISTORY','UPDATE'),
  ('HRADMIN','WFO_HR_EMP_LOGIN','CREATE'),
  ('HRADMIN','WFO_HR_EMP_LOGIN','READ'),
  ('HRADMIN','WFO_HR_EMP_LOGIN','UPDATE'),
  ('HRADMIN','WFO_RPT_HEADCOUNT','READ'),
  ('HRADMIN','WFO_RPT_UTILIZATION','READ'),
  ('HRADMIN','WFO_RPT_LEAVE','READ'),
  ('HRADMIN','WFO_RPT_TIMESHEET','READ'),
  ('HRADMIN','WFO_RES_PROJECT','READ'),
  ('HRADMIN','WFO_RES_BENCH','READ'),
  ('HRADMIN','WFO_RES_ASSIGNMENT','READ'),
  ('HRADMIN','WFO_RES_REQUIREMENT','READ'),
  ('HRADMIN','WFO_TASKS','CREATE'),
  ('HRADMIN','WFO_TASKS','READ'),
  ('HRADMIN','WFO_TASKS','UPDATE');

do $matrix$
declare v_bad text;
begin
  -- every code must resolve to exactly one WFO interface / one privilege, or nothing is written
  select string_agg(distinct m.interface_code, ', ') into v_bad from _m m
  where (select count(*) from admin.application_interface ai where ai.interface_code = m.interface_code
           and ai.application_id = (select application_id from admin.application where application_code = 'WFO') and ai.status) <> 1;
  if v_bad is not null then raise exception '20261006140000: interface code(s) not found exactly once in active WFO: %. Nothing was changed.', v_bad; end if;
  select string_agg(distinct m.privilege_code, ', ') into v_bad from _m m
  where not exists (select 1 from admin.privilege p where p.privilege_code = m.privilege_code and p.status);
  if v_bad is not null then raise exception '20261006140000: privilege code(s) not found: %. Nothing was changed.', v_bad; end if;
end $matrix$;

create temporary table _want on commit drop as
select r.role_id, ai.interface_id, p.privilege_id
from _m m
join admin.role r on r.role_code = m.role_code and r.organization_id is null
join admin.application_interface ai on ai.interface_code = m.interface_code
  and ai.application_id = (select application_id from admin.application where application_code = 'WFO')
join admin.privilege p on p.privilege_code = m.privilege_code;

-- HRADMIN's blanket grants not in the matrix are DEACTIVATED (kept as history, never deleted).
with off as (
  update admin.role_interface_privilege rip set status = false, updated_at = now()
  where rip.status = true
    and rip.role_id = (select role_id from admin.role where role_code = 'HRADMIN' and organization_id is null)
    and not exists (select 1 from _want w where w.role_id = rip.role_id and w.interface_id = rip.interface_id and w.privilege_id = rip.privilege_id)
  returning rip.role_interface_privilege_id, rip.role_id, rip.privilege_id, rip.effect
)
insert into admin.role_convergence_log (migration, kind, action, role_id, row_id, detail)
select '20261006140000', 'role_interface_privilege', 'DEACTIVATED', role_id, role_interface_privilege_id::text, jsonb_build_object('previous_status', true, 'previous_effect', effect) from off;

with old as (
  select rip.role_interface_privilege_id as id, rip.role_id, rip.status, rip.effect
  from admin.role_interface_privilege rip
  join _want w on w.role_id = rip.role_id and w.interface_id = rip.interface_id and w.privilege_id = rip.privilege_id
  where rip.status = false or rip.effect <> 'ALLOW'
), reactivated as (
  update admin.role_interface_privilege rip set status = true, effect = 'ALLOW', updated_at = now()
  where rip.role_interface_privilege_id in (select id from old)
  returning rip.role_interface_privilege_id
), logged as (
  insert into admin.role_convergence_log (migration, kind, action, role_id, row_id, detail)
  select '20261006140000', 'role_interface_privilege', 'REACTIVATED', o.role_id, o.id::text,
         jsonb_build_object('previous_status', o.status, 'previous_effect', o.effect)
  from old o join reactivated r on r.role_interface_privilege_id = o.id
  returning 1
), inserted as (
  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  select w.role_id, w.interface_id, w.privilege_id, 'ALLOW', true from _want w
  where not exists (select 1 from admin.role_interface_privilege rip where rip.role_id = w.role_id and rip.interface_id = w.interface_id and rip.privilege_id = w.privilege_id)
  returning role_interface_privilege_id, role_id
)
insert into admin.role_convergence_log (migration, kind, action, role_id, row_id)
select '20261006140000', 'role_interface_privilege', 'INSERTED', role_id, role_interface_privilege_id::text from inserted;

-- ═══ D. default personas ═══
CREATE OR REPLACE FUNCTION wfo.fn_provision_employee(p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare
  v_caller   uuid := auth.uid();
  v_org      bigint := admin.fn_caller_organization_id();
  v_emp_json jsonb := p_payload -> 'employee';
  v_mode     text := coalesce(nullif(btrim(p_payload -> 'login' ->> 'mode'), ''), 'none');
  v_auth     uuid := nullif(p_payload -> 'login' ->> 'auth_user_id', '')::uuid;
  v_login    text := lower(btrim(coalesce(p_payload -> 'login' ->> 'login_email', '')));
  v_access   jsonb := coalesce(p_payload -> 'access', '[]'::jsonb);
  v_entry    record;
  v_profile  bigint;
  v_emp      uuid;
  v_emp_no   text;
  v_assign   jsonb;
  v_rows     integer;
  v_granted  integer := 0;
  v_actor    bigint;
  v_display  text;
  v_req      text := nullif(btrim(p_payload -> 'login' ->> 'request_id'), '');
  v_emp_id   uuid := nullif(p_payload ->> 'employee_id', '')::uuid;
  v_found    record;
  v_client   uuid := nullif(p_payload ->> 'client_request_id', '')::uuid;
  v_replay   record;
  v_emp_role bigint;
  v_wfo_app  bigint;
begin
  if v_caller is null or v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  if v_mode not in ('none', 'new', 'add') then
    raise exception 'Unsupported login mode.' using errcode = '23514';
  end if;
  if not wfo.fn_can_provision_employee(v_mode <> 'none') then
    raise exception 'Not authorized to create an employee%.', case when v_mode <> 'none' then ' with an application login' else '' end
      using errcode = '42501';
  end if;
  -- IDEMPOTENCY (300000): the browser sends one client_request_id per submission attempt. A REPLAY of a request that already created an
  -- employee returns that employee ('none') or is refused ('new': the Edge Function has just minted an account and deletes it) -- never a duplicate.
  if v_client is not null and v_mode <> 'add' then
    select e.employee_id, e.employee_number, e.auth_user_id into v_replay
    from wfo.wfo_employee e where e.organization_id = v_org and e.creation_request_id = v_client;
    if found then
      if v_mode = 'none' then
        return jsonb_build_object('employee_id', v_replay.employee_id, 'employee_number', v_replay.employee_number,
          'login_mode', case when v_replay.auth_user_id is null then 'none' else 'new' end,
          'auth_user_id', v_replay.auth_user_id, 'roles_granted', 0, 'replayed', true);
      end if;
      raise exception 'This request was already processed.' using errcode = '23505';
    end if;
  end if;
  if v_mode = 'add' and v_emp_id is null then
    raise exception 'An employee is required.' using errcode = '23514';
  end if;
  if v_mode <> 'add' and v_emp_json is null then
    raise exception 'Employee details are required.' using errcode = '23514';
  end if;
  if v_mode = 'none' and jsonb_array_length(v_access) > 0 then
    raise exception 'Application roles require an application login.' using errcode = '23514';
  end if;
  if v_mode <> 'none' and v_auth is null then
    raise exception 'A login identity is required.' using errcode = '23514';
  end if;
  v_actor := admin.fn_legacy_user_id_for(v_caller);

  -- ── DEFAULT PERSONA (20261006140000): a person who gets a LOGIN receives EMPLOYEE when Workforce Ops is effectively provisioned ──
  -- Only when the global EMPLOYEE template is published (org_assignable), carries role_application WFO, and is ENABLED for this organization --
  -- never enabled here on the caller's behalf (enablement is the organization's decision; organization setup enables it for a new tenant), and a
  -- deliberately DISABLED enablement is respected, not overridden. Added to the access list BEFORE the checks below, so it passes the same
  -- organization / role_application / enablement / authority rules as any role the browser asked for. 'none' mode has no identity to hold a role.
  if v_mode in ('new', 'add') then
    select r.role_id, ra.application_id into v_emp_role, v_wfo_app
    from admin.role r
    join admin.role_application ra on ra.role_id = r.role_id and ra.status = true
    join admin.application a on a.application_id = ra.application_id and a.application_code = 'WFO' and a.status = true
    where r.role_code = 'EMPLOYEE' and r.organization_id is null and r.status = true and r.org_assignable;
    if v_emp_role is not null
       and admin.fn_effective_organization_application(v_org, v_wfo_app)
       and exists (select 1 from admin.organization_role oro where oro.organization_id = v_org and oro.role_id = v_emp_role and oro.status = true)
       and not exists (select 1 from jsonb_array_elements(v_access) e where (e ->> 'role_id')::bigint = v_emp_role) then
      v_access := v_access || jsonb_build_array(jsonb_build_object('application_id', v_wfo_app, 'role_id', v_emp_role));
    end if;
  end if;

  -- ── ORGANIZATION ISOLATION, checked BEFORE anything is written ──
  for v_entry in
    select distinct (e ->> 'application_id')::bigint as application_id, (e ->> 'role_id')::bigint as role_id
    from jsonb_array_elements(v_access) e
  loop
    if v_entry.application_id is null or v_entry.role_id is null then
      raise exception 'Every access entry needs an application and a role.' using errcode = '23514';
    end if;
    if not admin.fn_effective_organization_application(v_org, v_entry.application_id) then
      raise exception 'Application % is not provisioned to this organization.', v_entry.application_id using errcode = '42501';
    end if;
    if not exists (
      select 1 from admin.role r
      join admin.role_application ra on ra.role_id = r.role_id and ra.application_id = v_entry.application_id and ra.status = true
      where r.role_id = v_entry.role_id and r.status = true and r.role_code <> 'ADMIN'
        and (r.organization_id = v_org or (r.organization_id is null and r.org_assignable))
    ) then
      raise exception 'Role % cannot be assigned for application % in this organization.', v_entry.role_id, v_entry.application_id using errcode = '42501';
    end if;
    if not exists (select 1 from admin.organization_role oro where oro.organization_id = v_org and oro.role_id = v_entry.role_id and oro.status = true) then
      raise exception 'Role % is not enabled for this organization.', v_entry.role_id using errcode = '42501';
    end if;
    if not admin.fn_role_within_caller_authority(v_entry.role_id, v_org) then
      raise exception 'Role % is beyond your own authority and cannot be granted.', v_entry.role_id using errcode = '42501';
    end if;
  end loop;

  -- ── LOGIN ──
  if v_mode = 'new' then
    if v_login = '' then
      raise exception 'A login email is required.' using errcode = '23514';
    end if;
    -- PROVENANCE (270000): only an Auth user the provision-employee Edge Function minted for THIS call, for THIS caller,
    -- moments ago and still unlinked. A crafted call cannot adopt an arbitrary existing Auth user.
    perform wfo.fn_assert_login_provenance(v_auth, v_req);
    if exists (select 1 from admin.app_user au where au.auth_user_id = v_auth) then
      raise exception 'That login identity is already linked to an app user.' using errcode = '23505';
    end if;
    v_display := coalesce(nullif(btrim(coalesce(v_emp_json ->> 'preferred_name', '')), ''), btrim(coalesce(v_emp_json ->> 'first_name', '') || ' ' || coalesce(v_emp_json ->> 'last_name', '')));
    v_profile := admin.fn_create_login_profile(
      v_auth, v_org, v_login, v_emp_json ->> 'work_email', v_emp_json ->> 'work_email',
      v_display, v_emp_json ->> 'first_name', v_emp_json ->> 'last_name', v_emp_json ->> 'work_phone', 'ACTIVE'
    );
  elsif v_mode = 'add' then
    -- Add Login: the employee record is PRESERVED (locked, never duplicated) and the freshly minted identity is linked to
    -- it. The employee must belong to the caller's ACTIVE organization, have no login yet and not be terminated.
    if v_login = '' then
      raise exception 'A login email is required.' using errcode = '23514';
    end if;
    select e.employee_id, e.auth_user_id, e.employment_status, e.first_name, e.last_name, e.preferred_name, e.work_email, e.work_phone
      into v_found
    from wfo.wfo_employee e
    where e.employee_id = v_emp_id and e.organization_id = v_org
    for update;
    if not found then
      raise exception 'Employee not found in this organization.' using errcode = 'P0002';
    end if;
    if v_found.auth_user_id is not null then
      raise exception 'That employee already has a login.' using errcode = '23505';
    end if;
    if v_found.employment_status = 'terminated' then
      raise exception 'A terminated employee cannot be given a login.' using errcode = '23514';
    end if;
    perform wfo.fn_assert_login_provenance(v_auth, v_req);
    if exists (select 1 from admin.app_user au where au.auth_user_id = v_auth) then
      raise exception 'That login identity is already linked to an app user.' using errcode = '23505';
    end if;
    v_display := coalesce(nullif(btrim(coalesce(v_found.preferred_name, '')), ''), btrim(v_found.first_name || ' ' || v_found.last_name));
    v_profile := admin.fn_create_login_profile(
      v_auth, v_org, v_login, v_found.work_email, v_found.work_email,
      v_display, v_found.first_name, v_found.last_name, v_found.work_phone, 'ACTIVE'
    );
  end if;

  -- ── EMPLOYEE ──
  if v_mode = 'add' then
    -- Auth UUID is the login link. app_user_id is transitional legacy compatibility and this path never writes it.
    update wfo.wfo_employee set auth_user_id = v_auth where employee_id = v_emp_id and organization_id = v_org;
    v_emp := v_emp_id;
  else
    v_emp := wfo.fn_create_employee_record(v_org, case when v_mode = 'none' then null else v_auth end,
                                            null, v_emp_json);
    -- 300000: personal information, contacts and addresses, in the SAME transaction (a refusal rolls the employee back with them)
    perform wfo.fn_write_employee_profile(v_org, v_emp, p_payload);
    if v_client is not null then
      update wfo.wfo_employee set creation_request_id = v_client where employee_id = v_emp and organization_id = v_org;
    end if;
  end if;
  select e.employee_number into v_emp_no from wfo.wfo_employee e where e.employee_id = v_emp;

  -- ── ROLES, through the one materialization routine; every requested role must actually exist afterwards ──
  for v_entry in
    select distinct (e ->> 'application_id')::bigint as application_id, (e ->> 'role_id')::bigint as role_id
    from jsonb_array_elements(v_access) e order by 1, 2
  loop
    v_assign := wfo.fn_materialize_employee_role(v_auth, v_org, v_entry.role_id);
    v_rows := coalesce((v_assign ->> 'rows_created')::integer, 0);
    if v_rows > 0 then
      insert into admin.access_change_audit
        (action, actor_user_id, target_user_id, actor_auth_user_id, target_auth_user_id, organization_id, role_id,
         previous_role_ids, resulting_role_ids, rows_created)
      values ('ASSIGN', v_actor, v_profile, v_caller, v_auth, v_org, v_entry.role_id, '{}', array[v_entry.role_id], v_rows);
    end if;
    if not exists (select 1 from admin.user_role ur where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.role_id = v_entry.role_id and ur.status = true) then
      raise exception 'Role % could not be granted for application %.', v_entry.role_id, v_entry.application_id;
    end if;
    v_granted := v_granted + 1;
  end loop;

  -- ── THE CREATOR'S PASSWORD IS ALREADY SET (270000) -- so its authority is decided HERE, in the transaction ──
  -- The Edge Function created the account WITH the creator-typed password. The strict-dominance rule (240000: a creator must
  -- hold strictly more than the person they are creating, or they could sign in as them) is evaluated against the access
  -- just granted; a refusal raises, the whole transaction rolls back, and the Edge Function deletes the account it created.
  if v_mode in ('new', 'add') then
    if not wfo.fn_can_provision_employee_login(v_auth, v_org) then
      raise exception 'You cannot create this login: its access would equal or exceed your own, or you may not manage users in this organization.' using errcode = '42501';
    end if;
    insert into admin.user_activation_event (app_user_id, event_type, metadata)
    values (v_profile, 'PASSWORD_SET_BY_ADMIN', jsonb_build_object(
      'actor_user_id', v_actor, 'actor_auth_user_id', v_caller, 'must_change_password', true, 'via', 'provision-employee', 'request_id', v_req));
  end if;

  return jsonb_build_object(
    'employee_id', v_emp,
    'employee_number', v_emp_no,
    'login_mode', v_mode,
    'auth_user_id', case when v_mode = 'none' then null else v_auth end,
    'roles_granted', v_granted
  );
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_complete_organization_setup(p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller     uuid := auth.uid();
  v_org_json   jsonb := p_payload -> 'organization';
  v_admin      jsonb := p_payload -> 'admin';
  v_employee   jsonb := p_payload -> 'admin' -> 'employee';
  v_parent     bigint := nullif(p_payload -> 'organization' ->> 'parent_organization_id', '')::bigint;
  v_provider   bigint := admin.fn_provider_organization_id();
  v_code       text := upper(btrim(coalesce(p_payload -> 'organization' ->> 'code', '')));
  v_auth       uuid := nullif(p_payload -> 'admin' ->> 'auth_user_id', '')::uuid;
  v_login      text := lower(btrim(coalesce(p_payload -> 'admin' ->> 'login_email', '')));
  v_root_app   bigint;
  v_apps       bigint[];
  v_app        bigint;
  v_org        bigint;
  v_resumed    boolean := false;
  v_created    jsonb;
  v_user       bigint;
  v_role       bigint;
  v_assign     jsonb;
  v_rows       integer;
  v_emp        uuid;
  v_emp_number text;
  v_apps_out   jsonb;
  v_actor      bigint;
  v_emp_role   bigint;
  v_wfo_app    bigint;
begin
  if v_caller is null then
    raise exception 'Authentication is required.';
  end if;
  if not admin.fn_auth_user_is_active(v_caller) then
    raise exception 'No active account was found for the current session.';
  end if;
  if not admin.fn_can_create_organization(v_parent) then
    raise exception 'You are not authorized to create an organization under that parent.' using errcode = '42501';
  end if;
  v_actor := admin.fn_legacy_user_id_for(v_caller);

  if v_code = '' or coalesce(btrim(v_org_json ->> 'name'), '') = '' then
    raise exception 'Organization code and name are required.' using errcode = '23514';
  end if;
  if v_auth is null or v_login = '' or coalesce(btrim(v_admin ->> 'display_name'), '') = '' then
    raise exception 'The administrator''s login identity, login email and display name are required.' using errcode = '23514';
  end if;
  if v_employee is null then
    raise exception 'The administrator''s employee details are required.' using errcode = '23514';
  end if;

  -- The Administration Hub is mandatory for every operating organization. Resolved by application_code, never
  -- by a literal id, and added to whatever else was selected.
  select a.application_id into v_root_app from admin.application a where a.application_code = 'ROOT' and a.status = true;
  if v_root_app is null then
    raise exception 'The Administration Hub application is missing or inactive.';
  end if;
  select coalesce(array_agg(distinct x order by x), '{}') into v_apps
  from (
    select (jsonb_array_elements_text(coalesce(p_payload -> 'application_ids', '[]'::jsonb)))::bigint as x
    union
    select v_root_app
  ) t;
  if exists (select 1 from unnest(v_apps) a(id) where not exists (select 1 from admin.application ap where ap.application_id = a.id and ap.status = true)) then
    raise exception 'One or more selected applications are unknown or inactive.' using errcode = '23514';
  end if;

  -- The Auth identity must be the administrator's: same email, a live account.
  if not exists (select 1 from auth.users u where u.id = v_auth and lower(u.email) = v_login and u.deleted_at is null) then
    raise exception 'The administrator''s login identity does not match the login email.';
  end if;

  -- ── 1. ORGANIZATION (create, or recognise a completed earlier run of this same setup) ──
  select o.organization_id into v_org from admin.organization o where o.organization_code = v_code;
  if v_org is not null then
    if (select o.parent_organization_id from admin.organization o where o.organization_id = v_org) is distinct from coalesce(v_parent, v_provider)
       or not exists (
         select 1 from admin.user_role ur
         join admin.role r on r.role_id = ur.role_id and r.role_code = 'ORG_ADMIN' and r.organization_id is null
         where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.status = true
       ) then
      raise exception 'Organization code % is already in use.', v_code;
    end if;
    v_resumed := true;
    foreach v_app in array v_apps loop
      perform admin.fn_ensure_organization_application(v_org, v_app);
    end loop;
  else
    -- ⚠️ A FIRST RUN REQUIRES A FRESH LOGIN. An Auth identity that already has a profile belongs to somebody
    --    else's account (possibly in another tenant); accepting it here would let whoever creates an organization
    --    name any existing user -- by typing their email -- as its Organization Administrator. Reuse of an existing
    --    identity is legitimate ONLY for a repeat of THIS setup, which the branch above recognises by its natural
    --    keys (same code, same parent, this login already ORG_ADMIN there).
    if exists (select 1 from admin.app_user au where au.auth_user_id = v_auth) then
      raise exception 'That login identity is already linked to an app user.' using errcode = '23505';
    end if;
    v_created := admin.fn_provision_organization(
      v_parent, v_code, btrim(v_org_json ->> 'name'),
      coalesce(nullif(btrim(v_org_json ->> 'type'), ''), 'OPERATING_ENTITY'),
      nullif(v_org_json ->> 'country_id', '')::bigint, nullif(v_org_json ->> 'state_id', '')::bigint,
      nullif(v_org_json ->> 'city_id', '')::bigint, nullif(btrim(coalesce(v_org_json ->> 'time_zone', '')), ''),
      nullif(btrim(coalesce(v_org_json ->> 'currency_code', '')), ''), nullif(btrim(coalesce(v_org_json ->> 'currency_symbol', '')), ''),
      v_apps
    );
    v_org := (v_created ->> 'organization_id')::bigint;
    if v_org is null then
      raise exception 'Organization creation did not return an organization_id.';
    end if;
  end if;

  -- ── 2. LOGIN PROFILE + ACTIVE PRIMARY MEMBERSHIP (Auth UUID and legacy id written together) ──
  v_user := admin.fn_create_login_profile(
    v_auth, v_org, v_login, v_admin ->> 'invitation_email', v_employee ->> 'work_email',
    v_admin ->> 'display_name', v_admin ->> 'first_name', v_admin ->> 'last_name', v_admin ->> 'phone', 'ACTIVE'
  );

  -- ── 3. ORG_ADMIN, through the one materialization routine ──
  select r.role_id into v_role from admin.role r where r.role_code = 'ORG_ADMIN' and r.organization_id is null and r.status = true;
  if v_role is null then
    raise exception 'The global ORG_ADMIN template is missing or inactive.';
  end if;
  v_assign := admin.fn_assign_access(array[v_user], array[v_org], v_role);
  v_rows := coalesce((v_assign ->> 'rows_created')::integer, 0);
  if v_rows > 0 then
    insert into admin.access_change_audit
      (action, actor_user_id, target_user_id, actor_auth_user_id, target_auth_user_id, organization_id, role_id,
       previous_role_ids, resulting_role_ids, rows_created)
    values ('ASSIGN', v_actor, v_user, v_caller, v_auth, v_org, v_role, '{}', array[v_role], v_rows);
  end if;
  if not exists (select 1 from admin.user_role ur where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.role_id = v_role and ur.status = true) then
    raise exception 'The Organization Administrator role could not be granted.';
  end if;

  -- ── 4. EVERY SELECTED APPLICATION'S CONFIGURED ADMINISTRATOR ROLE, with its full interface set ──
  -- fn_grant_application_admin_access_core resolves the role from admin.application.default_admin_role_code,
  -- enables it for the organization, and materializes it for every active Organization Admin. It authorizes
  -- its caller itself (fn_can_create_organization on the parent) and audits only when rows were created.
  foreach v_app in array v_apps loop
    perform admin.fn_grant_application_admin_access_core(v_org, v_app);
  end loop;

  -- ── 5. THE ADMINISTRATOR'S WORKFORCE EMPLOYEE, keyed by the Auth UUID ──
  v_emp := wfo.fn_create_employee_record(
    v_org, v_auth, v_user,
    v_employee || jsonb_build_object('work_email', coalesce(nullif(btrim(v_employee ->> 'work_email'), ''), v_login))
  );
  select e.employee_number into v_emp_number from wfo.wfo_employee e where e.employee_id = v_emp;

  -- ── 5b. THE EMPLOYEE PERSONA (20261006140000): the administrator is also an employee, so when Workforce Ops is effectively provisioned to the new
  --        organization they hold the least-privilege EMPLOYEE role in addition to their administrator roles. EMPLOYEE is enabled for the organization
  --        here (the tenant's own opt-in, made at setup, exactly as a default administrator role is) and materialized through the same fn_assign_access. ──
  select r.role_id, ra.application_id into v_emp_role, v_wfo_app
  from admin.role r
  join admin.role_application ra on ra.role_id = r.role_id and ra.status = true
  join admin.application a on a.application_id = ra.application_id and a.application_code = 'WFO' and a.status = true
  where r.role_code = 'EMPLOYEE' and r.organization_id is null and r.status = true and r.org_assignable;
  if v_emp_role is not null and admin.fn_effective_organization_application(v_org, v_wfo_app) then
    insert into admin.organization_role (organization_id, role_id, status)
    select v_org, v_emp_role, true
    where not exists (select 1 from admin.organization_role oro where oro.organization_id = v_org and oro.role_id = v_emp_role);
    if exists (select 1 from admin.organization_role oro where oro.organization_id = v_org and oro.role_id = v_emp_role and oro.status = true) then
      v_assign := admin.fn_assign_access(array[v_user], array[v_org], v_emp_role);
      v_rows := coalesce((v_assign ->> 'rows_created')::integer, 0);
      if v_rows > 0 then
        insert into admin.access_change_audit
          (action, actor_user_id, target_user_id, actor_auth_user_id, target_auth_user_id, organization_id, role_id,
           previous_role_ids, resulting_role_ids, rows_created)
        values ('ASSIGN', v_actor, v_user, v_caller, v_auth, v_org, v_emp_role, '{}', array[v_emp_role], v_rows);
      end if;
      if not exists (select 1 from admin.user_role ur where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.role_id = v_emp_role and ur.status = true) then
        raise exception 'The Employee role could not be granted to the administrator.';
      end if;
    end if;
  end if;

  -- ── 6. VERIFY, then report. A configured administrator role that did not materialize fails the WHOLE
  --      transaction: an administrator who silently lacks an application they selected is worse than an error. ──
  select coalesce(jsonb_agg(jsonb_build_object(
           'application_id', a.application_id, 'application_code', a.application_code,
           'application_name', a.application_name, 'route', a.route,
           'admin_role_code', a.default_admin_role_code,
           'admin_role_granted', case when a.default_admin_role_code is null then null else exists (
              select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id
              where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.status = true
                and r.role_code = a.default_admin_role_code and r.organization_id is null) end
         ) order by a.display_order, a.application_id), '[]'::jsonb)
    into v_apps_out
  from admin.application a
  where a.application_id = any (v_apps);

  if exists (select 1 from jsonb_array_elements(v_apps_out) e where e ->> 'admin_role_granted' = 'false') then
    raise exception 'The administrator role for one or more selected applications could not be granted.';
  end if;

  return jsonb_build_object(
    'organization_id', v_org,
    'organization_code', v_code,
    'organization_name', (select o.organization_name from admin.organization o where o.organization_id = v_org),
    'parent_organization_id', (select o.parent_organization_id from admin.organization o where o.organization_id = v_org),
    'employee_id', v_emp,
    'employee_number', v_emp_number,
    'org_admin_role_id', v_role,
    'applications', v_apps_out,
    'resumed', v_resumed
  );
end;
$function$;

-- The two replaced functions keep their EXACT prior ACL: CREATE OR REPLACE preserves it, and nothing is regranted here.

do $post$
declare v_missing integer; v_extra integer; v_hr bigint := (select role_id from admin.role where role_code = 'HRADMIN' and organization_id is null);
begin
  if exists (select 1 from admin.application where application_code = 'ROOT' and default_admin_role_code is not null) then
    raise exception '20261006140000 post-condition failed: ROOT still has a default administrator role.';
  end if;
  select count(*) into v_missing from _want w
  where not exists (select 1 from admin.role_interface_privilege rip where rip.role_id = w.role_id and rip.interface_id = w.interface_id
                    and rip.privilege_id = w.privilege_id and rip.status and rip.effect = 'ALLOW');
  if v_missing > 0 then raise exception '20261006140000 post-condition failed: % matrix grant(s) are not active.', v_missing; end if;
  select count(*) into v_extra from admin.role_interface_privilege rip
  where rip.role_id = v_hr and rip.status and not exists (select 1 from _want w where w.role_id = rip.role_id and w.interface_id = rip.interface_id and w.privilege_id = rip.privilege_id);
  if v_extra > 0 then raise exception '20261006140000 post-condition failed: HRADMIN still holds % grant(s) outside the matrix.', v_extra; end if;
  if exists (select 1 from admin.role r join admin.role_interface_privilege rip on rip.role_id = r.role_id and rip.status
             join admin.application_interface ai on ai.interface_id = rip.interface_id
             where r.role_code in ('EMPLOYEE','HRMANAGER','HRADMIN') and r.organization_id is null and ai.application_id <> r.application_id) then
    raise exception '20261006140000 post-condition failed: a persona role references an interface of another application.';
  end if;
  if pg_get_functiondef('wfo.fn_provision_employee(jsonb)'::regprocedure) not like '%DEFAULT PERSONA (20261006140000)%'
     or pg_get_functiondef('admin.fn_complete_organization_setup(jsonb)'::regprocedure) not like '%5b. THE EMPLOYEE PERSONA (20261006140000)%' then
    raise exception '20261006140000 post-condition failed: a default-persona function body was not replaced.';
  end if;
end $post$;

commit;
notify pgrst, 'reload schema';
