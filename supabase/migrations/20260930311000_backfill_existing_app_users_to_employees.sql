-- Backfill every legacy Administration profile into the canonical Workforce employee table.
--
-- Identity and access are deliberately NOT copied:
--   auth.users.id                   remains the login identity;
--   admin.user_organization        remains organization membership;
--   admin.organization_application remains application provisioning; and
--   admin.user_role                remains effective role/interface grant materialization.
--
-- One employee is created for every active organization membership. A profile's home organization
-- is also preserved when that membership is missing/inactive, without creating a membership.
-- Multi-organization users therefore receive one employee row per organization while keeping the
-- exact RBAC already stored for that organization. New rows keep app_user_id NULL.
--
-- Depends on 20260930305000 and 20260930310000.

begin;

do $$
begin
  if to_regclass('admin.app_user') is null
     or to_regclass('wfo.wfo_employee_backfill_log') is null
     or to_regprocedure('wfo.fn_create_employee_record(bigint,uuid,bigint,jsonb)') is null then
    raise exception '20260930311000 requires admin.app_user and migrations 305000/310000.';
  end if;
end $$;

-- 310000 only logged Auth-linked administrators. The complete backfill also records profiles
-- without a login, so rollback and later reconciliation do not need wfo_employee.app_user_id.
alter table wfo.wfo_employee_backfill_log alter column auth_user_id drop not null;
alter table wfo.wfo_employee_backfill_log add column if not exists legacy_app_user_id bigint;
create unique index if not exists wfo_employee_backfill_log_org_legacy_key
  on wfo.wfo_employee_backfill_log (organization_id, legacy_app_user_id)
  where legacy_app_user_id is not null;

create or replace function wfo.fn_backfill_existing_app_users(p_dry_run boolean default true)
returns table (
  auth_user_id uuid,
  organization_id bigint,
  outcome text,
  reason text,
  needs_review boolean,
  employee_id uuid,
  employee_number text,
  derived jsonb
)
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  c record;
  v_existing record;
  v_first text;
  v_last text;
  v_display text;
  v_work text;
  v_phone text;
  v_hire date;
  v_hire_source text;
  v_employment_status text;
  v_new uuid;
  v_number text;
  v_flag boolean;
begin
  for c in
    with membership_contexts as (
      select distinct
        au.user_id as legacy_user_id,
        au.auth_user_id as auid,
        uo.organization_id as org,
        true as has_active_membership,
        coalesce(uo.is_primary, false) as is_primary
      from admin.app_user au
      join admin.user_organization uo
        on uo.status = true
       and ((au.auth_user_id is not null and uo.auth_user_id = au.auth_user_id)
            or (uo.auth_user_id is null and uo.user_id = au.user_id))
      where uo.organization_id is not null
    ),
    home_contexts as (
      select au.user_id, au.auth_user_id, au.organization_id, false, false
      from admin.app_user au
      where au.organization_id is not null
        and not exists (
          select 1 from membership_contexts mc
          where mc.legacy_user_id = au.user_id and mc.org = au.organization_id
        )
    ),
    unscoped_contexts as (
      select au.user_id, au.auth_user_id, null::bigint, false, false
      from admin.app_user au
      where au.organization_id is null
        and not exists (select 1 from membership_contexts mc where mc.legacy_user_id = au.user_id)
    ),
    contexts (legacy_user_id, auid, org, has_active_membership, is_primary) as (
      select * from membership_contexts
      union all select * from home_contexts
      union all select * from unscoped_contexts
    )
    select
      cx.legacy_user_id, cx.auid, cx.org, cx.has_active_membership, cx.is_primary,
      au.status as profile_status, au.account_state, au.first_name, au.last_name,
      au.display_name, au.work_email, au.email as profile_email, au.phone,
      au.profile_image_path, au.profile_image_updated_at, au.activated_at,
      au.created_at as profile_created_at,
      u.email::text as login_email, u.created_at as auth_created_at,
      u.deleted_at as auth_deleted_at,
      coalesce(u.raw_app_meta_data, '{}'::jsonb) as auth_metadata,
      (select count(*) from admin.app_user same_profile where same_profile.auth_user_id = cx.auid) as profiles_for_auth,
      coalesce((
        select array_agg(distinct r.role_code::text order by r.role_code::text)
        from admin.user_role ur
        join admin.role r on r.role_id = ur.role_id and r.status = true
        where cx.org is not null and ur.organization_id = cx.org and ur.status = true
          and ((cx.auid is not null and ur.auth_user_id = cx.auid)
               or (ur.auth_user_id is null and ur.user_id = cx.legacy_user_id))
      ), '{}'::text[]) as roles,
      coalesce((
        select array_agg(distinct a.application_code::text order by a.application_code::text)
        from admin.user_role ur
        join admin.application a on a.application_id = ur.application_id and a.status = true
        where cx.org is not null and ur.organization_id = cx.org and ur.status = true
          and ((cx.auid is not null and ur.auth_user_id = cx.auid)
               or (ur.auth_user_id is null and ur.user_id = cx.legacy_user_id))
      ), '{}'::text[]) as applications
    from contexts cx
    join admin.app_user au on au.user_id = cx.legacy_user_id
    left join auth.users u on u.id = cx.auid
    order by cx.org nulls last, cx.legacy_user_id
  loop
    auth_user_id := c.auid;
    organization_id := c.org;
    outcome := null;
    reason := null;
    needs_review := false;
    employee_id := null;
    employee_number := null;
    derived := jsonb_build_object(
      'legacy_app_user_id', c.legacy_user_id,
      'roles', to_jsonb(c.roles),
      'applications', to_jsonb(c.applications),
      'organization_membership', case when c.has_active_membership then 'existing_active_membership' else 'legacy_home_only' end,
      'is_primary_membership', c.is_primary,
      'account_state', c.account_state
    );

    -- Never guess an organization, a duplicate Auth/profile mapping, or an explicitly non-human identity.
    if c.org is null then
      outcome := 'needs_review'; reason := 'organization_missing'; needs_review := true;
    elsif not exists (select 1 from admin.organization o where o.organization_id = c.org) then
      outcome := 'needs_review'; reason := 'organization_not_found'; needs_review := true;
    elsif (c.auth_metadata ->> 'non_employee') = 'true'
       or (c.auth_metadata ->> 'account_kind') in ('service', 'technical') then
      outcome := 'excluded'; reason := 'explicit_non_employee_identity';
    elsif c.auid is not null and c.profiles_for_auth > 1 then
      outcome := 'needs_review'; reason := 'ambiguous_duplicate_profiles_for_auth_user'; needs_review := true;
    elsif c.auid is not null and c.login_email is null then
      outcome := 'needs_review'; reason := 'auth_user_missing'; needs_review := true;
    end if;
    if outcome is not null then return next; continue; end if;

    -- Auth-linked rows are idempotent by (organization, Auth UUID). A no-login profile is keyed
    -- by its private migration-log mapping; e-mail is deliberately never treated as identity.
    if c.auid is not null then
      select e.employee_id, e.employee_number, e.employment_status into v_existing
      from wfo.wfo_employee e
      where e.organization_id = c.org and e.auth_user_id = c.auid
      order by (e.employment_status = 'terminated'), e.created_at desc limit 1;
    else
      select e.employee_id, e.employee_number, e.employment_status into v_existing
      from wfo.wfo_employee_backfill_log l
      join wfo.wfo_employee e on e.employee_id = l.employee_id
      where l.organization_id = c.org and l.legacy_app_user_id = c.legacy_user_id
      order by (e.employment_status = 'terminated'), e.created_at desc limit 1;
    end if;
    if found then
      employee_id := v_existing.employee_id;
      employee_number := v_existing.employee_number;
      if v_existing.employment_status = 'terminated' then
        outcome := 'needs_review'; reason := 'terminated_employee_record_exists'; needs_review := true;
      else
        outcome := 'has_employee'; reason := 'employee_record_exists';
      end if;
      return next; continue;
    end if;

    -- Existing unlinked employee candidates are review items, never silently duplicated.
    if exists (
      select 1 from wfo.wfo_employee e
      where e.organization_id = c.org and e.auth_user_id is null
        and (e.app_user_id = c.legacy_user_id
             or (e.work_email is not null and lower(e.work_email) in (
               nullif(lower(coalesce(c.login_email, '')), ''),
               nullif(lower(coalesce(c.work_email, '')), ''),
               nullif(lower(coalesce(c.profile_email, '')), '')
             )))
    ) then
      outcome := 'needs_review'; reason := 'possible_existing_employee_not_linked'; needs_review := true;
      return next; continue;
    end if;

    v_flag := not c.has_active_membership or c.auid is null;
    v_first := nullif(regexp_replace(btrim(coalesce(c.first_name, '')), '[[:space:]]+', ' ', 'g'), '');
    v_last := nullif(regexp_replace(btrim(coalesce(c.last_name, '')), '[[:space:]]+', ' ', 'g'), '');
    v_display := nullif(regexp_replace(btrim(coalesce(c.display_name, '')), '[[:space:]]+', ' ', 'g'), '');
    if v_first is null and v_display is not null then
      v_first := split_part(v_display, ' ', 1);
      derived := derived || jsonb_build_object('first_name', 'legacy_profile.display_name');
    elsif v_first is not null then
      derived := derived || jsonb_build_object('first_name', 'legacy_profile.first_name');
    end if;
    if v_last is null and v_display is not null and position(' ' in v_display) > 0 then
      v_last := btrim(substr(v_display, position(' ' in v_display) + 1));
      derived := derived || jsonb_build_object('last_name', 'legacy_profile.display_name');
    elsif v_last is not null then
      derived := derived || jsonb_build_object('last_name', 'legacy_profile.last_name');
    end if;
    if v_first is null then
      v_first := initcap(regexp_replace(split_part(coalesce(c.login_email, c.profile_email, 'employee'), '@', 1), '[^A-Za-z0-9]+', ' ', 'g'));
      derived := derived || jsonb_build_object('first_name', 'DEFAULT:email_local_part');
      v_flag := true;
    end if;
    if v_last is null then
      v_last := '(not recorded)';
      derived := derived || jsonb_build_object('last_name', 'DEFAULT:not_recorded');
      v_flag := true;
    end if;

    v_work := lower(coalesce(nullif(btrim(c.work_email), ''), nullif(btrim(c.login_email), ''), nullif(btrim(c.profile_email), '')));
    if v_work is null then
      outcome := 'needs_review'; reason := 'work_email_not_derivable'; needs_review := true;
      return next; continue;
    end if;
    derived := derived || jsonb_build_object('work_email', case
      when nullif(btrim(c.work_email), '') is not null then 'legacy_profile.work_email'
      when nullif(btrim(c.login_email), '') is not null then 'FALLBACK:login_email'
      else 'FALLBACK:profile_email' end);
    v_phone := nullif(regexp_replace(btrim(coalesce(c.phone, '')), '[[:space:]]+', ' ', 'g'), '');
    derived := derived || jsonb_build_object('work_phone',
      case when v_phone is null then 'NOT_DERIVABLE:left_empty' else 'legacy_profile.phone' end);

    v_hire := least(current_date, coalesce(c.activated_at::date, c.profile_created_at::date, c.auth_created_at::date, current_date));
    v_hire_source := case
      when c.activated_at is not null then 'PROXY:legacy_profile.activated_at'
      when c.profile_created_at is not null then 'PROXY:legacy_profile.created_at'
      when c.auth_created_at is not null then 'PROXY:auth.users.created_at'
      else 'DEFAULT:migration_date' end;
    if v_hire_source = 'DEFAULT:migration_date' then v_flag := true; end if;
    v_employment_status := case when c.profile_status is true then 'active' else 'suspended' end;
    derived := derived || jsonb_build_object(
      'hire_date', v_hire_source,
      'employment_type', 'DEFAULT:employee',
      'employment_status', case when c.profile_status is true then 'legacy_profile.active' else 'legacy_profile.inactive_to_suspended' end,
      'auth_status', case when c.auid is null then 'NO_LOGIN' when c.auth_deleted_at is not null then 'AUTH_DELETED' else coalesce(c.account_state, 'UNKNOWN') end,
      'profile_image', case when c.profile_image_path is null then 'NOT_DERIVABLE:left_empty' else 'legacy_profile.profile_image_path' end,
      'not_migrated', jsonb_build_array('personal_email', 'free_text_address', 'department', 'job', 'manager', 'work_location')
    );
    needs_review := v_flag;

    if p_dry_run then
      outcome := 'would_create'; reason := 'legacy_profile_organization_without_employee';
      return next; continue;
    end if;

    v_new := wfo.fn_create_employee_record(
      c.org, c.auid, null::bigint,
      jsonb_build_object(
        'first_name', v_first, 'last_name', v_last, 'work_email', v_work,
        'work_phone', v_phone, 'employment_type', 'employee',
        'employment_status', v_employment_status, 'hire_date', v_hire::text
      )
    );
    if c.profile_image_path is not null then
      update wfo.wfo_employee
      set profile_image_path = c.profile_image_path,
          profile_image_updated_at = c.profile_image_updated_at
      where wfo_employee.employee_id = v_new;
    end if;
    select e.employee_number into v_number from wfo.wfo_employee e where e.employee_id = v_new;

    insert into wfo.wfo_employee_backfill_log
      (employee_id, organization_id, auth_user_id, legacy_app_user_id, roles, derived, needs_review, migration)
    values
      (v_new, c.org, c.auid, c.legacy_user_id, c.roles, derived, v_flag, '20260930311000');

    employee_id := v_new;
    employee_number := v_number;
    outcome := 'created';
    reason := 'legacy_profile_organization_without_employee';
    return next;
  end loop;
end;
$function$;

revoke all on function wfo.fn_backfill_existing_app_users(boolean) from public, anon, authenticated, service_role;
grant execute on function wfo.fn_backfill_existing_app_users(boolean) to postgres;

do $$
declare
  r record;
  v_counts jsonb := '{}'::jsonb;
  v_remaining integer;
  v_memberships_before bigint;
  v_roles_before bigint;
  v_org_apps_before bigint;
begin
  select count(*) into v_memberships_before from admin.user_organization;
  select count(*) into v_roles_before from admin.user_role;
  select count(*) into v_org_apps_before from admin.organization_application;

  for r in select * from wfo.fn_backfill_existing_app_users(false) loop
    v_counts := jsonb_set(v_counts, array[r.outcome || ':' || r.reason],
      to_jsonb(coalesce((v_counts ->> (r.outcome || ':' || r.reason))::integer, 0) + 1));
    if r.outcome = 'created' then
      raise notice '20260930311000: created employee % in organization % (needs_review=%).', r.employee_number, r.organization_id, r.needs_review;
    elsif r.outcome = 'needs_review' then
      raise notice '20260930311000: NEEDS REVIEW auth user % organization % (%); nothing was guessed.', r.auth_user_id, r.organization_id, r.reason;
    end if;
  end loop;
  raise notice '20260930311000: outcomes = %', v_counts;

  select count(*) into v_remaining from wfo.fn_backfill_existing_app_users(true) where outcome = 'would_create';
  if v_remaining > 0 then
    raise exception '20260930311000 post-condition failed: % deterministic profile/organization pair(s) still need an employee.', v_remaining;
  end if;
  if (select count(*) from admin.user_organization) <> v_memberships_before
     or (select count(*) from admin.user_role) <> v_roles_before
     or (select count(*) from admin.organization_application) <> v_org_apps_before then
    raise exception '20260930311000 post-condition failed: membership, role, or application provisioning rows changed.';
  end if;
end $$;

do $$
declare v_role text;
begin
  foreach v_role in array array['public', 'anon', 'authenticated', 'service_role'] loop
    if has_function_privilege(v_role, 'wfo.fn_backfill_existing_app_users(boolean)'::regprocedure, 'EXECUTE') then
      raise exception '20260930311000 post-condition failed: role % can execute the backfill.', v_role;
    end if;
  end loop;
  if exists (
    select 1
    from wfo.wfo_employee_backfill_log l
    left join wfo.wfo_employee e on e.employee_id = l.employee_id
      and e.organization_id = l.organization_id
      and e.auth_user_id is not distinct from l.auth_user_id
    where l.migration = '20260930311000' and e.employee_id is null
  ) then
    raise exception '20260930311000 post-condition failed: a logged employee does not match its identity and organization.';
  end if;
  if exists (
    select 1 from wfo.wfo_employee where auth_user_id is not null
    group by organization_id, auth_user_id having count(*) > 1
  ) then
    raise exception '20260930311000 post-condition failed: duplicate employees exist for an Auth identity in one organization.';
  end if;
end $$;

commit;
