-- Druthion One -- STAGE 2 of the admin.app_user decommissioning: every ACTIVE login identity gets a canonical wfo.wfo_employee row.
--
-- WHY. The target model keeps the person on wfo.wfo_employee (keyed by auth_user_id). On 2026-10-06 production had 17 active app users and only 11 employee rows;
-- the other 6 (app_user 9-14, all in organization 3) would lose their profile the day admin.app_user is dropped. The read-only preview is
-- supabase/repairs/20261007_wfo_employee_backfill_preview.sql: 11 MATCHED, 6 MISSING, no conflicts.
--
-- HOW. Matching is by EXACT Auth UUID and organization -- never by email. For each active app_user with no employee in its organization:
--   first_name / last_name   the app_user's own (last name falls back to the rest of display_name, then '(not provided)')
--   work_email               the app_user's work_email, ELSE the login email (documented; recorded in the log as derived.work_email_source)
--   work_phone               the app_user's phone, if present
--   profile image metadata   copied if present
--   employment_type 'employee', employment_status 'active'
--   hire_date                NULL. The column is nullable and the creation FUNCTION requires one for NEW hires; a migration must not invent business history, so none is invented.
--   employee_number          assigned by the existing trigger wfo.fn_wfo_employee_assign_number (never supplied here)
--   department / job / manager / compensation / location: not invented.
-- created_at is the migration time (provenance), not a fabricated hire date.
-- ABORTS (changes nothing) if: an active app_user has no usable Auth account; the same Auth UUID already sits on an employee of ANOTHER organization; or the proposed
-- work email already belongs to a DIFFERENT employee of the same organization.
-- Every row written is logged in wfo.wfo_employee_backfill_log (the existing provenance table) and admin.identity_cutover_log (used by every cutover migration for
-- an exact rollback).
--
-- EMPLOYEE ROLE. Where Workforce Ops is effectively provisioned to the person's organization, each backfilled person also receives the least-privilege EMPLOYEE role
-- (enabled for the organization if no enablement row exists; a deliberately disabled row is respected). Existing role assignments are untouched and no other role is
-- invented. A person holding MFINADMIN keeps it. Existing employees who lack EMPLOYEE are NOT changed here -- that is the separately approved repair.
begin;

create table if not exists admin.identity_cutover_log (
  log_id     bigint generated always as identity primary key,
  migration  text not null,
  kind       text not null,
  action     text not null,
  row_id     text not null,
  detail     jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
alter table admin.identity_cutover_log enable row level security;
revoke all on admin.identity_cutover_log from public, anon, authenticated;

do $preflight$
declare v_n integer; v_msg text;
begin
  if to_regclass('admin.app_user') is null or to_regclass('wfo.wfo_employee_backfill_log') is null then
    raise exception '20261007110000 requires admin.app_user (source) and wfo.wfo_employee_backfill_log. Nothing was changed.';
  end if;
  -- an active app_user must have a live Auth account
  select string_agg(au.user_id::text, ', ') into v_msg
  from admin.app_user au left join auth.users u on u.id = au.auth_user_id
  where au.status and (u.id is null or u.deleted_at is not null);
  if v_msg is not null then raise exception '20261007110000: active app_user(s) without a live Auth account: %. Nothing was changed.', v_msg; end if;
  -- an active app_user must have an organization
  select string_agg(au.user_id::text, ', ') into v_msg from admin.app_user au where au.status and au.organization_id is null;
  if v_msg is not null then raise exception '20261007110000: active app_user(s) without an organization: %. Nothing was changed.', v_msg; end if;
  -- CONFLICT 1: the same Auth UUID already on an employee of ANOTHER organization
  select string_agg(au.user_id::text, ', ') into v_msg
  from admin.app_user au
  where au.status
    and not exists (select 1 from wfo.wfo_employee e where e.auth_user_id = au.auth_user_id and e.organization_id = au.organization_id)
    and exists (select 1 from wfo.wfo_employee e2 where e2.auth_user_id = au.auth_user_id);
  if v_msg is not null then raise exception '20261007110000: app_user(s) whose Auth UUID is already an employee of a DIFFERENT organization: %. Resolve by hand. Nothing was changed.', v_msg; end if;
  -- CONFLICT 2: the proposed work email already belongs to a DIFFERENT employee of the same organization
  select string_agg(au.user_id::text, ', ') into v_msg
  from admin.app_user au
  where au.status
    and not exists (select 1 from wfo.wfo_employee e where e.auth_user_id = au.auth_user_id and e.organization_id = au.organization_id)
    and exists (select 1 from wfo.wfo_employee e3 where e3.organization_id = au.organization_id
                and lower(e3.work_email) = lower(coalesce(nullif(btrim(au.work_email), ''), au.email)) and e3.auth_user_id is distinct from au.auth_user_id);
  if v_msg is not null then raise exception '20261007110000: proposed work email already used by another employee of the same organization (app_user %). Nothing was changed.', v_msg; end if;
end $preflight$;

do $backfill$
declare
  r        record;
  v_emp    uuid;
  v_first  text; v_last text; v_mail text; v_src text;
  v_role   bigint; v_wfo bigint; v_rows integer;
begin
  select ro.role_id, ra.application_id into v_role, v_wfo
  from admin.role ro
  join admin.role_application ra on ra.role_id = ro.role_id and ra.status
  join admin.application a on a.application_id = ra.application_id and a.application_code = 'WFO' and a.status
  where ro.role_code = 'EMPLOYEE' and ro.organization_id is null and ro.status and ro.org_assignable;

  for r in
    select au.* from admin.app_user au
    where au.status
      and not exists (select 1 from wfo.wfo_employee e where e.auth_user_id = au.auth_user_id and e.organization_id = au.organization_id)
    order by au.user_id
  loop
    v_first := coalesce(nullif(btrim(r.first_name), ''), nullif(split_part(btrim(r.display_name), ' ', 1), ''), '(not provided)');
    v_last  := coalesce(nullif(btrim(r.last_name), ''), nullif(btrim(substr(btrim(r.display_name), length(split_part(btrim(r.display_name), ' ', 1)) + 1)), ''), '(not provided)');
    v_src   := case when nullif(btrim(r.work_email), '') is null then 'login email (work email was null)' else 'work email' end;
    v_mail  := coalesce(nullif(btrim(r.work_email), ''), r.email);

    insert into wfo.wfo_employee (organization_id, auth_user_id, first_name, last_name, work_email, work_phone, employment_type, employment_status,
                                  profile_image_path, profile_image_updated_at)
    values (r.organization_id, r.auth_user_id, v_first, v_last, v_mail, nullif(btrim(r.phone), ''), 'employee', 'active',
            r.profile_image_path, r.profile_image_updated_at)
    returning employee_id into v_emp;

    insert into wfo.wfo_employee_backfill_log (employee_id, organization_id, auth_user_id, roles, derived, needs_review, migration, legacy_app_user_id)
    values (v_emp, r.organization_id, r.auth_user_id,
            coalesce((select array_agg(distinct ro.role_code order by ro.role_code) from admin.user_role ur join admin.role ro on ro.role_id = ur.role_id
                      where ur.auth_user_id = r.auth_user_id and ur.status), '{}'::text[]),
            jsonb_build_object('work_email_source', v_src, 'hire_date', null, 'source', 'admin.app_user', 'matched_by', 'exact auth_user_id + organization_id'),
            true, '20261007110000', r.user_id);
    insert into admin.identity_cutover_log (migration, kind, action, row_id, detail)
    values ('20261007110000', 'wfo_employee', 'INSERTED', v_emp::text, jsonb_build_object('organization_id', r.organization_id, 'legacy_app_user_id', r.user_id));

    -- EMPLOYEE persona, only when WFO is effectively provisioned to this organization
    if v_role is not null and admin.fn_effective_organization_application(r.organization_id, v_wfo) then
      if not exists (select 1 from admin.organization_role oro where oro.organization_id = r.organization_id and oro.role_id = v_role) then
        with ins as (insert into admin.organization_role (organization_id, role_id, status) values (r.organization_id, v_role, true) returning organization_role_id)
        insert into admin.identity_cutover_log (migration, kind, action, row_id, detail)
        select '20261007110000', 'organization_role', 'INSERTED', organization_role_id::text, jsonb_build_object('organization_id', r.organization_id) from ins;
      end if;
      if exists (select 1 from admin.organization_role oro where oro.organization_id = r.organization_id and oro.role_id = v_role and oro.status) then
        with ins as (
          insert into admin.user_role (user_id, auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status)
          select distinct r.user_id, r.auth_user_id, v_role, r.organization_id, ai.application_id, ai.module_id, ai.interface_id, true
          from admin.role_interface_privilege rip
          join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.status and ai.application_id = v_wfo
          join admin.application_module am on am.module_id = ai.module_id and am.application_id = ai.application_id and am.status
          where rip.role_id = v_role and rip.status and rip.effect = 'ALLOW'
            and admin.fn_is_valid_user_role_assignment(r.user_id, v_role, r.organization_id, ai.application_id, ai.module_id, ai.interface_id)
            and not exists (select 1 from admin.user_role x where x.auth_user_id = r.auth_user_id and x.organization_id = r.organization_id
                            and x.role_id = v_role and x.interface_id = ai.interface_id and x.status)
          returning user_role_id)
        insert into admin.identity_cutover_log (migration, kind, action, row_id, detail)
        select '20261007110000', 'user_role', 'INSERTED', user_role_id::text, jsonb_build_object('organization_id', r.organization_id, 'role', 'EMPLOYEE') from ins;
      end if;
    end if;
  end loop;
end $backfill$;

do $post$
declare v_missing integer; v_active integer; v_emps integer;
begin
  select count(*) into v_missing from admin.app_user au where au.status
    and not exists (select 1 from wfo.wfo_employee e where e.auth_user_id = au.auth_user_id and e.organization_id = au.organization_id);
  if v_missing > 0 then raise exception '20261007110000 post-condition failed: % active app_user(s) still have no employee.', v_missing; end if;
  select count(distinct au.auth_user_id) into v_active from admin.app_user au where au.status;
  select count(distinct e.auth_user_id) into v_emps from wfo.wfo_employee e join admin.app_user au on au.auth_user_id = e.auth_user_id and au.status and au.organization_id = e.organization_id;
  if v_active <> v_emps then raise exception '20261007110000 post-condition failed: % active identities but % map to a canonical employee.', v_active, v_emps; end if;
  if exists (select 1 from wfo.wfo_employee e where e.employee_number is null) then raise exception '20261007110000 post-condition failed: an employee has no employee_number.'; end if;
end $post$;

commit;
