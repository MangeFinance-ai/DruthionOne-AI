-- Druthion One -- idempotent backfill: every EXISTING organization's default application-admin
-- role enablement is repaired to match what it is actually, effectively provisioned for, so its
-- role publication matches an organization onboarded today under 20260930360000.
--
-- ⚠️ NOT APPLIED. Written, reviewed and tested locally only.
--
-- ============================================================================================
-- SCOPE -- deliberately narrow
-- ============================================================================================
-- Only each provisioned application's OWN default_admin_role_code (DTS_CORE_ADMIN for ROOT,
-- WFO_ADMIN for WFO, MFIN_ADMIN for MFIN, DRUTHIAI_ADMIN for Dhruti.ai) is enabled here -- the same
-- single row admin.fn_complete_organization_onboarding/fn_complete_organization_setup already write
-- for a NEW organization at provisioning time. Every other standard persona role (ORG_ADMIN,
-- EMPLOYEE, HRMANAGER, MFINAD) is left exactly as it is: 20260930360000 already makes all eight
-- VISIBLE (org_assignable + provisioned) without any organization_role row at all, so there is
-- nothing to backfill for visibility -- an administrator enables a persona role for a specific
-- organization deliberately, via admin.fn_enable_role_for_organization, when that organization
-- actually needs it. This migration never assigns a role to an employee, and never enables a
-- persona role automatically -- matching this story's own instruction not to do either.
--
-- ============================================================================================
-- WHY A MIGRATION, NOT admin.fn_enable_role_for_organization ITSELF
-- ============================================================================================
-- fn_enable_role_for_organization requires auth.uid() (raises "Authentication is required." when
-- null) and admin.fn_can_create_role's authorization check -- both meaningless outside an
-- authenticated PostgREST request. This migration performs the exact same two-step idempotent
-- write that function does (reactivate an inactive row, else insert only when genuinely missing --
-- never a duplicate active row, per 20260930354000's own documented hazard) directly, as the
-- migration-applying role, with created_by/updated_by left NULL (nullable columns; no authenticated
-- actor exists in this context, and NULL here reads as "platform migration", not a fabricated user).
--
-- Reversible: supabase/rollbacks/20260930361000_organization_role_publication_backfill_rollback.sql

begin;

do $preflight$
begin
  if to_regclass('admin.organization_role') is null or to_regclass('admin.organization_application') is null then
    raise exception '20260930361000 requires admin.organization_role and admin.organization_application. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_effective_organization_application(bigint,bigint)') is null then
    raise exception '20260930361000 requires admin.fn_effective_organization_application(bigint,bigint). Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'application' and column_name = 'default_admin_role_code') then
    raise exception '20260930361000 requires admin.application.default_admin_role_code. Nothing was changed.';
  end if;
end $preflight$;

-- ============================================================================================
-- PROVENANCE LOG -- same convention as wfo.wfo_employee_backfill_log (20260930310000): a
-- PERMANENT (not temporary) record of exactly which organization_role rows THIS migration touched
-- and how, so the rollback can reactivate-vs-insert distinguish "restore to inactive" from
-- "delete entirely" without guessing from admin.organization_role's own state at rollback time
-- (which, by then, may carry other, unrelated changes an operator made in between).
-- ============================================================================================
create table if not exists admin.organization_role_publication_backfill_log (
  log_id bigint generated always as identity primary key,
  organization_id bigint not null references admin.organization(organization_id),
  role_id bigint not null references admin.role(role_id),
  action text not null check (action in ('reactivated', 'enabled')),
  backfilled_at timestamptz not null default now()
);

comment on table admin.organization_role_publication_backfill_log is
  '20260930361000: one row per admin.organization_role change this migration made -- ''reactivated'' (an existing disabled row was turned back on) or ''enabled'' (a brand-new row was inserted). The rollback deletes enabled rows and reverts reactivated ones to disabled, then drops this table only if it ends up empty -- exactly wfo.wfo_employee_backfill_log''s own convention.';

revoke all on table admin.organization_role_publication_backfill_log from public, anon, authenticated, service_role;

-- ============================================================================================
-- STEP A -- reactivate an existing but disabled enablement. Never a second active row.
-- ============================================================================================
with reactivated as (
  update admin.organization_role oro
  set status = true, updated_at = now()
  from admin.organization_application oa
  join admin.application a on a.application_id = oa.application_id and a.status = true
  join admin.role r on r.role_code = a.default_admin_role_code and r.organization_id is null and r.status = true
  where oro.organization_id = oa.organization_id
    and oro.role_id = r.role_id
    and oro.status = false
    and oa.status = true
    and admin.fn_effective_organization_application(oa.organization_id, oa.application_id)
  returning oro.organization_id, r.role_id
)
insert into admin.organization_role_publication_backfill_log (organization_id, role_id, action)
select organization_id, role_id, 'reactivated' from reactivated;

-- ============================================================================================
-- STEP B -- insert only when genuinely missing (no row at all, active or inactive).
-- ============================================================================================
with inserted as (
  insert into admin.organization_role (organization_id, role_id, status)
  select oa.organization_id, r.role_id, true
  from admin.organization_application oa
  join admin.application a on a.application_id = oa.application_id and a.status = true
  join admin.role r on r.role_code = a.default_admin_role_code and r.organization_id is null and r.status = true
  where oa.status = true
    and admin.fn_effective_organization_application(oa.organization_id, oa.application_id)
    and not exists (
      select 1 from admin.organization_role oro2
      where oro2.organization_id = oa.organization_id and oro2.role_id = r.role_id
    )
  returning organization_id, role_id
)
insert into admin.organization_role_publication_backfill_log (organization_id, role_id, action)
select organization_id, role_id, 'enabled' from inserted;

-- ============================================================================================
-- POSTCONDITIONS -- every effectively-provisioned (organization, default-admin-application) pair
-- now has an active enablement; nothing outside that scope was touched.
-- ============================================================================================
do $postcheck$
declare
  v_missing int;
  v_row record;
begin
  select count(*) into v_missing
  from admin.organization_application oa
  join admin.application a on a.application_id = oa.application_id and a.status = true
  join admin.role r on r.role_code = a.default_admin_role_code and r.organization_id is null and r.status = true
  where oa.status = true
    and admin.fn_effective_organization_application(oa.organization_id, oa.application_id)
    and not exists (
      select 1 from admin.organization_role oro
      where oro.organization_id = oa.organization_id and oro.role_id = r.role_id and oro.status = true
    );
  if v_missing > 0 then
    raise exception 'Postcondition failed: % (organization, default-admin-role) pair(s) still lack an active enablement after backfill. Rolling back.', v_missing;
  end if;

  raise notice '==================================================================';
  raise notice '20260930361000 backfill: % row(s) changed', (select count(*) from admin.organization_role_publication_backfill_log);
  raise notice '==================================================================';
  for v_row in
    select l.action, l.organization_id, o.organization_name, r.role_code
    from admin.organization_role_publication_backfill_log l
    join admin.organization o on o.organization_id = l.organization_id
    join admin.role r on r.role_id = l.role_id
    order by l.organization_id, r.role_code
  loop
    raise notice '% : org % (%) -- role %', v_row.action, v_row.organization_id, v_row.organization_name, v_row.role_code;
  end loop;
end $postcheck$;

commit;

notify pgrst, 'reload schema';
