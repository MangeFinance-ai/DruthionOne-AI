-- Druthion One -- complete the WFO_ADMIN template (a role convergence the cutover exposed). (docs/APP-USER-DECOMMISSION-PLAN.md)
--
-- FINDING (live, read-only, 2026-10-06): WFO_ADMIN grants FULL_ACCESS on 53 of the 56 active Workforce interfaces. The three it lacks were registered AFTER the template was
-- seeded: WFO_MY_TIMESHEET (138), WFO_MY_TASK (137), WFO_MY_LEAVE (139). Consequences today: a Workforce administrator has no My Timesheet / My Tasks / My Leave, and --
-- because wfo.fn_provision_employee requires the caller to hold at least what a role grants -- a Workforce administrator cannot grant EMPLOYEE (which includes those three).
-- Application administrators are specified to hold FULL access to THEIR OWN application, so the template is completed here. MFIN_ADMIN (41/41) and DRUTHIAI_ADMIN (1/1) are complete.
-- (ORG_ADMIN and DTS_CORE_ADMIN deliberately lack the platform-catalogue interfaces; they are not changed.)
--
-- WHAT IT DOES: (1) adds the missing FULL_ACCESS grants to the global WFO_ADMIN template, (2) materializes them for the CURRENT active WFO_ADMIN holders -- one user_role row
-- per distinct interface, by auth_user_id, validated by the same predicate every assignment uses -- exactly what fn_sync_role_holders does after a template change. Every row
-- is logged in admin.identity_cutover_log for an exact rollback. It does not touch any other role and assigns WFO_ADMIN to nobody.
begin;
do $pre$ begin
  if to_regclass('admin.identity_cutover_log') is null or to_regprocedure('admin.fn_is_valid_user_role_assignment(uuid,bigint,bigint,bigint,bigint,bigint)') is null then
    raise exception '20261007195000 requires the earlier cutover migrations. Nothing was changed.';
  end if;
  if (select count(*) from admin.role where role_code = 'WFO_ADMIN' and organization_id is null) <> 1 then
    raise exception '20261007195000 expects exactly one global WFO_ADMIN. Nothing was changed.';
  end if;
end $pre$;

create temporary table _wfo_missing on commit drop as
select r.role_id, ai.interface_id, ai.application_id, ai.module_id
from admin.role r
join admin.application a on a.application_id = r.application_id and a.application_code = 'WFO'
join admin.application_interface ai on ai.application_id = a.application_id and ai.status = true
where r.role_code = 'WFO_ADMIN' and r.organization_id is null and r.status = true
  and not exists (select 1 from admin.role_interface_privilege p where p.role_id = r.role_id and p.interface_id = ai.interface_id and p.status = true and p.effect = 'ALLOW');

with full_access as (select privilege_id from admin.privilege where privilege_code = 'FULL_ACCESS'),
ins as (
  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  select m.role_id, m.interface_id, f.privilege_id, 'ALLOW', true from _wfo_missing m, full_access f
  returning role_interface_privilege_id, role_id
)
insert into admin.identity_cutover_log (migration, kind, action, row_id, detail)
select '20261007195000', 'role_interface_privilege', 'INSERTED', role_interface_privilege_id::text, jsonb_build_object('role_id', role_id) from ins;

with holders as (
  select distinct ur.auth_user_id, ur.organization_id, ur.role_id from admin.user_role ur
  join _wfo_missing m on m.role_id = ur.role_id where ur.status = true
), ins as (
  insert into admin.user_role (auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status)
  select distinct h.auth_user_id, h.role_id, h.organization_id, m.application_id, m.module_id, m.interface_id, true
  from holders h join _wfo_missing m on m.role_id = h.role_id
  where admin.fn_is_valid_user_role_assignment(h.auth_user_id, h.role_id, h.organization_id, m.application_id, m.module_id, m.interface_id)
    and not exists (select 1 from admin.user_role x where x.auth_user_id = h.auth_user_id and x.organization_id = h.organization_id and x.role_id = h.role_id and x.interface_id = m.interface_id and x.status)
  returning user_role_id, organization_id
)
insert into admin.identity_cutover_log (migration, kind, action, row_id, detail)
select '20261007195000', 'user_role', 'INSERTED', user_role_id::text, jsonb_build_object('organization_id', organization_id, 'role', 'WFO_ADMIN') from ins;

do $post$
begin
  if exists (select 1 from _wfo_missing m where not exists (select 1 from admin.role_interface_privilege p where p.role_id = m.role_id and p.interface_id = m.interface_id and p.status and p.effect = 'ALLOW')) then
    raise exception '20261007195000 post-condition failed: a missing WFO interface is still not granted to WFO_ADMIN.';
  end if;
end $post$;
commit;
