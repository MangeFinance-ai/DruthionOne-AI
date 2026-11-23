-- ⚠️ RE-KEYED FOR THE AUTH-UUID MODEL: this script now uses only Auth UUIDs and the UUID overloads (fn_auth_account_usable, fn_user_holds_admin_role(uuid), fn_is_valid_user_role_assignment(uuid, ...)).
--    Apply it AFTER the 20261007 cutover migrations (admin.app_user and the numeric user_id columns no longer exist by then). It was verified only as far as the scratch database below allows.
-- Druthion One -- PROPOSED live data repair. ⚠️ NOT APPLIED. REQUIRES EXPLICIT APPROVAL. Run only after 20261006140000 is live and verified, and only
-- after supabase/repairs/20261006_role_repair_preview.sql has been re-run and its counts still match what was approved.
--
-- Two repairs, each idempotent, each recording every row it touches in admin.role_repair_log so the rollback block at the bottom is exact:
--   R1. Deactivate the DTS_CORE_ADMIN assignments that were written AUTOMATICALLY at organization creation. "Automatic" is established per
--       (user, organization) by BOTH of: (a) the DTS_CORE_ADMIN rows carry the same created_at as that user's ORG_ADMIN rows in that organization (one
--       statement wrote both), and (b) admin.access_change_audit holds an ASSIGN for the role in that organization at that instant. A manual assignment
--       fails (a) or (b) and is NEVER touched. Rows are deactivated (status=false, deactivated_at), not deleted. organization_role enablement of the
--       template is left alone -- that is the organization's own state.
--   R2. Where Workforce Ops is effectively provisioned: enable the EMPLOYEE template for the organization (if no enablement row exists; a deliberately
--       DISABLED row is respected) and give EMPLOYEE to every login-holding employee who lacks it -- EXCEPT a holder of the global ADMIN role (the System
--       Administrator is a platform identity, not an ordinary employee). Materialized exactly as wfo.fn_materialize_employee_role does (same joins,
--       same fn_is_valid_user_role_assignment gate, same no-duplicate rule), keyed by Auth UUID.
-- Ambiguous identity links are NOT repaired by this file. The preview found none (P1-P4, P6 all zero on 2026-10-06).
begin;

create table if not exists admin.role_repair_log (
  log_id     bigint generated always as identity primary key,
  repair     text not null,
  action     text not null check (action in ('USER_ROLE_DEACTIVATED', 'USER_ROLE_INSERTED', 'ORGANIZATION_ROLE_INSERTED')),
  row_id     text not null,
  detail     jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
alter table admin.role_repair_log enable row level security;
revoke all on admin.role_repair_log from public, anon, authenticated;

-- ═══ R1 ═══
with core as (select role_id from admin.role where role_code = 'DTS_CORE_ADMIN' and organization_id is null),
auto as (
  select distinct ur.auth_user_id, ur.organization_id, ur.created_at
  from admin.user_role ur join core on core.role_id = ur.role_id
  where ur.status
    and exists (select 1 from admin.user_role o join admin.role r on r.role_id = o.role_id and r.role_code = 'ORG_ADMIN' and r.organization_id is null
                where o.auth_user_id = ur.auth_user_id and o.organization_id = ur.organization_id and o.created_at = ur.created_at)
    and exists (select 1 from admin.access_change_audit a join core c on c.role_id = a.role_id
                where a.organization_id = ur.organization_id and a.action = 'ASSIGN' and a.created_at = ur.created_at)
), off as (
  update admin.user_role ur set status = false, deactivated_at = now(), updated_at = now()
  from auto, core
  where ur.role_id = core.role_id and ur.status and ur.auth_user_id = auto.auth_user_id and ur.organization_id = auto.organization_id and ur.created_at = auto.created_at
  returning ur.user_role_id, ur.organization_id
)
insert into admin.role_repair_log (repair, action, row_id, detail)
select 'R1 20261006', 'USER_ROLE_DEACTIVATED', user_role_id::text, jsonb_build_object('organization_id', organization_id) from off;

-- ═══ R2 ═══
create temporary table _emp_role on commit drop as
select r.role_id, wa.application_id from admin.role r
join admin.application wa on wa.application_code = 'WFO' and wa.status
where r.role_code = 'EMPLOYEE' and r.organization_id is null and r.status and r.org_assignable;

with orgs as (
  select o.organization_id from admin.organization o, _emp_role er
  where o.status and admin.fn_effective_organization_application(o.organization_id, er.application_id)
    and not exists (select 1 from admin.organization_role oro where oro.organization_id = o.organization_id and oro.role_id = er.role_id)
), ins as (
  insert into admin.organization_role (organization_id, role_id, status)
  select orgs.organization_id, er.role_id, true from orgs, _emp_role er
  returning organization_role_id, organization_id
)
insert into admin.role_repair_log (repair, action, row_id, detail)
select 'R2 20261006', 'ORGANIZATION_ROLE_INSERTED', organization_role_id::text, jsonb_build_object('organization_id', organization_id) from ins;

with ins as (
  insert into admin.user_role (auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status, assigned_by_auth_user_id)
  select e.auth_user_id, er.role_id, e.organization_id, ai.application_id, ai.module_id, ai.interface_id, true, null
  from wfo.wfo_employee e
  cross join _emp_role er
  join admin.user_organization uo on uo.auth_user_id = e.auth_user_id and uo.organization_id = e.organization_id and uo.status
  join admin.organization_role oro on oro.organization_id = e.organization_id and oro.role_id = er.role_id and oro.status
  join admin.role_application ra on ra.role_id = er.role_id and ra.application_id = er.application_id and ra.status
  join admin.role_interface_privilege rip on rip.role_id = er.role_id and rip.status and rip.effect = 'ALLOW'
  join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.status and ai.application_id = er.application_id
  join admin.application_module am on am.module_id = ai.module_id and am.application_id = ai.application_id and am.status
  where e.auth_user_id is not null
    and e.employment_status not in ('terminated')
    and admin.fn_auth_account_usable(e.auth_user_id)
    and admin.fn_effective_organization_application(e.organization_id, er.application_id)
    and not admin.fn_user_holds_admin_role(e.auth_user_id)
    and admin.fn_is_valid_user_role_assignment(e.auth_user_id, er.role_id, e.organization_id, ai.application_id, ai.module_id, ai.interface_id)
    and not exists (select 1 from admin.user_role x where x.auth_user_id = e.auth_user_id and x.organization_id = e.organization_id
                    and x.role_id = er.role_id and x.interface_id = ai.interface_id and x.status)
  returning user_role_id, organization_id
)
insert into admin.role_repair_log (repair, action, row_id, detail)
select 'R2 20261006', 'USER_ROLE_INSERTED', user_role_id::text, jsonb_build_object('organization_id', organization_id) from ins;

-- Post-check inside the transaction: the repair must leave no provably-automatic DTS_CORE_ADMIN assignment active.
do $post$ begin
  if exists (select 1 from admin.role_repair_log where repair = 'R1 20261006') and exists (
    select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'DTS_CORE_ADMIN' and ur.status
    where exists (select 1 from admin.access_change_audit a where a.role_id = r.role_id and a.organization_id = ur.organization_id and a.action = 'ASSIGN' and a.created_at = ur.created_at)) then
    raise exception 'R1 post-check failed: an automatic DTS_CORE_ADMIN assignment is still active.';
  end if;
end $post$;

commit;

-- ═══ ROLLBACK (run as its own transaction) ═══
-- begin;
--   update admin.user_role set status = true, deactivated_at = null, updated_at = now()
--     where user_role_id::text in (select row_id from admin.role_repair_log where repair = 'R1 20261006' and action = 'USER_ROLE_DEACTIVATED');
--   delete from admin.user_role where user_role_id::text in (select row_id from admin.role_repair_log where repair = 'R2 20261006' and action = 'USER_ROLE_INSERTED');
--   delete from admin.organization_role where organization_role_id::text in (select row_id from admin.role_repair_log where repair = 'R2 20261006' and action = 'ORGANIZATION_ROLE_INSERTED');
--   drop table admin.role_repair_log;
-- commit;
