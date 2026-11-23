-- Druthion One -- STAGE 7 (data half) of the admin.app_user decommissioning: role definitions and least-privilege matrices. No app_user dependency.
--   A. ROOT default_admin_role_code -> NULL (DTS_CORE_ADMIN is never granted merely because Administration Hub is provisioned).
--   B. role_application rows for EMPLOYEE / HRMANAGER / HRADMIN (WFO) and MFINAD (MFIN).
--   C. Least-privilege interface grants for EMPLOYEE, HRMANAGER, HRADMIN from docs/wfo-specs/18-wfo-remaining-screens-permissions-and-roadmap.md (DEFER rows not granted);
--      HRADMIN's blanket FULL_ACCESS is deactivated. These three roles must have ZERO active holders (checked; refuses otherwise).
--   WFO_ADMIN / MFIN_ADMIN / DRUTHIAI_ADMIN / ORG_ADMIN / ADMIN / PLATFORM_ADMINISTRATOR are NOT touched. MFINAD and ADUSER get no interface grants (no approved matrix).
--   The default-persona behaviour (EMPLOYEE on provisioning) lives in the UUID-native provisioning migration, not here.
-- Every data change is logged in admin.role_convergence_log for an exact rollback.
begin;

do $preflight$
declare v_n integer;
begin
  if (select count(*) from admin.application where application_code = 'ROOT') <> 1 then
    raise exception '20261007105000 requires exactly one ROOT application. Nothing was changed.';
  end if;
  select count(*) into v_n from admin.role where role_code in ('EMPLOYEE','HRMANAGER','HRADMIN','MFINAD') and organization_id is null;
  if v_n <> 4 then raise exception '20261007105000 expects exactly the 4 global roles EMPLOYEE, HRMANAGER, HRADMIN, MFINAD (found %). Nothing was changed.', v_n; end if;
  if exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id
             where r.role_code in ('EMPLOYEE','HRMANAGER','HRADMIN') and r.organization_id is null and ur.status = true) then
    raise exception '20261007105000 re-bases roles that must have NO active holders; one now has holders -- their rows would need fn_sync_role_holders. Nothing was changed.';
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
select '20261007105000', 'application_default_admin', 'UPDATED', a.application_id::text, jsonb_build_object('previous', a.default_admin_role_code)
from admin.application a
where a.application_code = 'ROOT' and a.default_admin_role_code is not null
  and not exists (select 1 from admin.role_convergence_log l where l.migration = '20261007105000' and l.kind = 'application_default_admin');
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
  select '20261007105000', 'role_application', 'REACTIVATED', role_id, role_application_id::text, '{"previous_status": false}'::jsonb from reactivated
  returning 1
), inserted as (
  insert into admin.role_application (role_id, application_id, status)
  select t.role_id, t.application_id, true from target t
  where not exists (select 1 from admin.role_application ra where ra.role_id = t.role_id and ra.application_id = t.application_id)
  returning role_application_id, role_id
)
insert into admin.role_convergence_log (migration, kind, action, role_id, row_id)
select '20261007105000', 'role_application', 'INSERTED', role_id, role_application_id::text from inserted;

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
  if v_bad is not null then raise exception '20261007105000: interface code(s) not found exactly once in active WFO: %. Nothing was changed.', v_bad; end if;
  select string_agg(distinct m.privilege_code, ', ') into v_bad from _m m
  where not exists (select 1 from admin.privilege p where p.privilege_code = m.privilege_code and p.status);
  if v_bad is not null then raise exception '20261007105000: privilege code(s) not found: %. Nothing was changed.', v_bad; end if;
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
select '20261007105000', 'role_interface_privilege', 'DEACTIVATED', role_id, role_interface_privilege_id::text, jsonb_build_object('previous_status', true, 'previous_effect', effect) from off;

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
  select '20261007105000', 'role_interface_privilege', 'REACTIVATED', o.role_id, o.id::text,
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
select '20261007105000', 'role_interface_privilege', 'INSERTED', role_id, role_interface_privilege_id::text from inserted;

do $post$
declare v_missing integer; v_extra integer; v_hr bigint := (select role_id from admin.role where role_code = 'HRADMIN' and organization_id is null);
begin
  if exists (select 1 from admin.application where application_code = 'ROOT' and default_admin_role_code is not null) then
    raise exception '20261007105000 post-condition failed: ROOT still has a default administrator role.';
  end if;
  select count(*) into v_missing from _want w
  where not exists (select 1 from admin.role_interface_privilege rip where rip.role_id = w.role_id and rip.interface_id = w.interface_id
                    and rip.privilege_id = w.privilege_id and rip.status and rip.effect = 'ALLOW');
  if v_missing > 0 then raise exception '20261007105000 post-condition failed: % matrix grant(s) are not active.', v_missing; end if;
  select count(*) into v_extra from admin.role_interface_privilege rip
  where rip.role_id = v_hr and rip.status and not exists (select 1 from _want w where w.role_id = rip.role_id and w.interface_id = rip.interface_id and w.privilege_id = rip.privilege_id);
  if v_extra > 0 then raise exception '20261007105000 post-condition failed: HRADMIN still holds % grant(s) outside the matrix.', v_extra; end if;
  if exists (select 1 from admin.role r join admin.role_interface_privilege rip on rip.role_id = r.role_id and rip.status
             join admin.application_interface ai on ai.interface_id = rip.interface_id
             where r.role_code in ('EMPLOYEE','HRMANAGER','HRADMIN') and r.organization_id is null and ai.application_id <> r.application_id) then
    raise exception '20261007105000 post-condition failed: a persona role references an interface of another application.';
  end if;
end $post$;

commit;
notify pgrst, 'reload schema';
