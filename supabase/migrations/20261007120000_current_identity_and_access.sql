-- Druthion One -- STAGE 3 of the admin.app_user decommissioning: the caller-bound identity + access function, with NO admin.app_user dependency.
--
--   admin.fn_current_identity_and_access(p_organization_id bigint default null) returns jsonb
--
-- CONTRACT.
--   * The caller is auth.uid() and nothing else. The one parameter names an ORGANIZATION OF THE CALLER (never a user); a foreign organization raises 42501.
--   * Account usable = the Auth user exists, is not deleted, is not banned, and the password-change guard is clear. NO app_user read, NO email-based authority.
--   * Global System Administrator = an ACTIVE global ADMIN (role_id 1 template, organization_id NULL) assignment in the provider organization, held through
--     user_role.auth_user_id. NO employee row is required, and an inactive or missing employee row never affects it.
--   * Everyone else needs, per organization: an active membership (user_organization.auth_user_id) AND an employee row (wfo.wfo_employee.auth_user_id) in THAT
--     organization whose employment_status permits access (prospective, active, on_leave, on_notice). A terminated or suspended employee loses THAT organization only;
--     the same Auth identity keeps whatever it legitimately holds elsewhere.
--   * Privileges come from the internal UUID evaluator admin.fn_effective_interface_privileges(uuid, bigint) (provisioning ancestry, FULL_ACCESS expansion, DENY, the
--     admin bypass) -- re-implemented nowhere. The evaluator stays non-executable by clients; only this wrapper is granted, to `authenticated`.
--   * The profile comes from wfo.wfo_employee (the employee of the expanded organization, else the first permitting one); a global ADMIN with no employee gets a safe
--     platform identity (login email from auth.users, display name from Auth metadata or 'System Administrator').
--   * Errors are SQLSTATE 42501 with hint 'identity_access:<reason>' and DETAIL 'correlation_id=<uuid>'.
--
-- Also adds the small Auth-only predicates the cutover builds on (none reads app_user):
--   admin.fn_auth_account_usable(uuid), admin.fn_global_admin_principal(uuid), admin.fn_employee_status_permits_access(text), admin.fn_principal_can_access_organization(uuid,bigint).
-- Reversible: supabase/rollbacks/20261007120000_current_identity_and_access_rollback.sql
begin;

do $preflight$
begin
  if to_regprocedure('admin.fn_effective_interface_privileges(uuid,bigint)') is null or to_regprocedure('admin.fn_provider_organization_id()') is null
     or to_regprocedure('admin.fn_effective_organization_application(bigint,bigint)') is null or to_regprocedure('admin.fn_session_must_change_password()') is null
     or to_regclass('wfo.wfo_employee') is null then
    raise exception '20261007120000 requires the UUID evaluator, provider lookup, provisioning oracle, password-change guard and wfo.wfo_employee. Nothing was changed.';
  end if;
end $preflight$;

create or replace function admin.fn_auth_account_usable(p_auth_user_id uuid)
returns boolean language sql stable security definer set search_path = admin, auth, pg_temp as $$
  select p_auth_user_id is not null and exists (
    select 1 from auth.users u
    where u.id = p_auth_user_id and u.deleted_at is null and (u.banned_until is null or u.banned_until <= now()));
$$;

create or replace function admin.fn_global_admin_principal(p_auth_user_id uuid)
returns boolean language sql stable security definer set search_path = admin, auth, pg_temp as $$
  select admin.fn_auth_account_usable(p_auth_user_id) and exists (
    select 1
    from admin.user_role ur
    join admin.role r on r.role_id = ur.role_id and r.role_code = 'ADMIN' and r.organization_id is null and r.status = true
    join admin.organization o on o.organization_id = ur.organization_id and o.organization_id = admin.fn_provider_organization_id()
                              and o.parent_organization_id is null and o.status = true
    where ur.auth_user_id = p_auth_user_id and ur.status = true);
$$;

create or replace function admin.fn_employee_status_permits_access(p_status text)
returns boolean language sql immutable as $$ select p_status in ('prospective', 'active', 'on_leave', 'on_notice') $$;

-- May this Auth identity work in this organization? A global administrator: yes (organization active). Anyone else: usable account + active membership +
-- an employee record IN THAT ORGANIZATION whose status permits access. Employee status is evaluated per organization, never globally.
create or replace function admin.fn_principal_can_access_organization(p_auth_user_id uuid, p_organization_id bigint)
returns boolean language sql stable security definer set search_path = admin, wfo, auth, pg_temp as $$
  select admin.fn_auth_account_usable(p_auth_user_id)
     and exists (select 1 from admin.organization o where o.organization_id = p_organization_id and o.status = true)
     and ( admin.fn_global_admin_principal(p_auth_user_id)
           or ( exists (select 1 from admin.user_organization uo where uo.auth_user_id = p_auth_user_id and uo.organization_id = p_organization_id and uo.status = true)
                and exists (select 1 from wfo.wfo_employee e where e.auth_user_id = p_auth_user_id and e.organization_id = p_organization_id
                            and admin.fn_employee_status_permits_access(e.employment_status)) ) );
$$;

revoke all on function admin.fn_auth_account_usable(uuid), admin.fn_global_admin_principal(uuid), admin.fn_principal_can_access_organization(uuid, bigint) from public, anon, authenticated;
grant execute on function admin.fn_employee_status_permits_access(text) to authenticated;

create or replace function admin.fn_current_identity_and_access(p_organization_id bigint default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = admin, wfo, auth, pg_temp
as $fn$
declare
  v_uid      uuid := auth.uid();
  v_corr     text := gen_random_uuid()::text;
  v_admin    boolean;
  v_orgs     jsonb;
  v_org_ids  bigint[];
  v_org      bigint;
  v_any      boolean := false;
  v_apps     jsonb := '[]'::jsonb;
  v_ctx      jsonb;
  v_profile  jsonb;
  v_email    text;
  v_blockers text[] := '{}';
begin
  if v_uid is null then
    raise exception 'Not authenticated' using errcode = '42501', hint = 'identity_access:no_session', detail = 'correlation_id=' || v_corr;
  end if;
  if not admin.fn_auth_account_usable(v_uid) then
    raise exception 'This account is not active' using errcode = '42501', hint = 'identity_access:account_not_usable', detail = 'correlation_id=' || v_corr;
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password first' using errcode = '42501', hint = 'must_change_password', detail = 'correlation_id=' || v_corr;
  end if;

  v_admin := admin.fn_global_admin_principal(v_uid);
  select u.email into v_email from auth.users u where u.id = v_uid;

  -- Organizations this identity may work in. An administrator: every active organization (the provider-root picker's set). Everyone else: active memberships
  -- the per-organization predicate accepts. Anything held only through a ROLE (no membership) or through a membership without a usable employee record is
  -- reported as a blocker, never offered.
  with member_orgs as (
    select uo.organization_id, bool_or(uo.is_primary) as is_primary
    from admin.user_organization uo where uo.auth_user_id = v_uid and uo.status = true group by 1
  ), candidate as (
    select m.organization_id, m.is_primary from member_orgs m
    union
    select o.organization_id, false from admin.organization o where v_admin and o.status = true
  ), merged as (
    select organization_id, bool_or(is_primary) as is_primary from candidate group by 1
  ), allowed as (
    select m.organization_id, m.is_primary from merged m where admin.fn_principal_can_access_organization(v_uid, m.organization_id)
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'organization_id', o.organization_id, 'organization_name', o.organization_name, 'organization_code', o.organization_code,
           'logo_path', o.logo_path, 'logo_updated_at', o.logo_updated_at, 'status', o.status, 'is_primary', a.is_primary,
           'is_member', exists (select 1 from member_orgs mo where mo.organization_id = o.organization_id))
         order by o.organization_name), '[]'::jsonb),
         coalesce(array_agg(o.organization_id), '{}')
    into v_orgs, v_org_ids
  from allowed a join admin.organization o on o.organization_id = a.organization_id and o.status = true;

  if not v_admin then
    if exists (select 1 from admin.user_role ur where ur.auth_user_id = v_uid and ur.status = true
               and not exists (select 1 from admin.user_organization uo where uo.auth_user_id = v_uid and uo.organization_id = ur.organization_id and uo.status = true)) then
      v_blockers := v_blockers || 'ROLE_WITHOUT_MEMBERSHIP'::text;
    end if;
    if exists (select 1 from admin.user_organization uo where uo.auth_user_id = v_uid and uo.status = true
               and not exists (select 1 from wfo.wfo_employee e where e.auth_user_id = v_uid and e.organization_id = uo.organization_id)) then
      v_blockers := v_blockers || 'MEMBERSHIP_WITHOUT_EMPLOYEE_RECORD'::text;
    end if;
    if exists (select 1 from admin.user_organization uo join wfo.wfo_employee e on e.auth_user_id = v_uid and e.organization_id = uo.organization_id
               where uo.auth_user_id = v_uid and uo.status = true and not admin.fn_employee_status_permits_access(e.employment_status)) then
      v_blockers := v_blockers || 'EMPLOYEE_NOT_ACTIVE'::text;
    end if;
  end if;

  if p_organization_id is not null and not (p_organization_id = any (v_org_ids)) then
    raise exception 'Organization is not one of the caller''s accessible organizations' using errcode = '42501', hint = 'identity_access:organization_not_permitted', detail = 'correlation_id=' || v_corr;
  end if;

  -- Which organization's tree to expand: the requested one; else (sign-in) the caller's primary organization if it carries access, else the first that does.
  if p_organization_id is not null then
    v_org := p_organization_id;
    v_any := v_admin or exists (select 1 from admin.fn_effective_interface_privileges(v_uid, v_org));
  elsif v_admin then
    v_any := true;
    v_org := coalesce((select (e ->> 'organization_id')::bigint from jsonb_array_elements(v_orgs) e where (e ->> 'is_primary')::boolean limit 1), admin.fn_provider_organization_id());
    if not (v_org = any (v_org_ids)) then v_org := null; end if;
  else
    for v_org in
      select (e ->> 'organization_id')::bigint from jsonb_array_elements(v_orgs) e order by (e ->> 'is_primary')::boolean desc, e ->> 'organization_name'
    loop
      if exists (select 1 from admin.fn_effective_interface_privileges(v_uid, v_org)) then v_any := true; exit; end if;
      v_org := null;
    end loop;
  end if;

  if v_org is not null then
    with eff as (
      select e.interface_id, e.privilege_id from admin.fn_effective_interface_privileges(v_uid, v_org) e
    ), eff_i as (
      select ai.*, array_agg(distinct eff.privilege_id order by eff.privilege_id) as privilege_ids,
             array_agg(distinct pr.privilege_code order by pr.privilege_code) as privilege_codes
      from eff
      join admin.application_interface ai on ai.interface_id = eff.interface_id and ai.status = true
      join admin.privilege pr on pr.privilege_id = eff.privilege_id
      group by ai.interface_id
    ), roles as (
      select r.application_id, array_agg(distinct r.role_code order by r.role_code) as codes
      from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.status = true
      where ur.auth_user_id = v_uid and ur.organization_id = v_org and ur.status = true
      group by r.application_id
    )
    select coalesce(jsonb_agg(app_j order by (app_j ->> 'application_name')), '[]'::jsonb) into v_apps
    from (
      select jsonb_build_object(
        'application_id', a.application_id, 'application_code', a.application_code, 'application_name', a.application_name,
        'route', a.route, 'display_order', a.display_order, 'is_navigable', coalesce(a.is_navigable, true),
        'is_default', coalesce(oa.is_default, false),
        'role_codes', (select coalesce(to_jsonb(array_agg(distinct c order by c)), '[]'::jsonb)
                       from unnest((case when v_admin then array['ADMIN']::text[] else '{}'::text[] end) || coalesce(rl.codes, '{}'::text[])) c),
        'modules', (
          select coalesce(jsonb_agg(jsonb_build_object(
              'module_id', m.module_id, 'module_code', m.module_code, 'module_name', m.module_name,
              'parent_module_id', m.parent_module_id, 'route', m.route, 'display_order', m.display_order,
              'is_navigable', coalesce(m.is_navigable, true), 'icon', m.icon_path,
              'interfaces', (
                select coalesce(jsonb_agg(jsonb_build_object(
                    'interface_id', i.interface_id, 'interface_code', i.interface_code, 'interface_name', i.interface_name,
                    'parent_interface_id', i.parent_interface_id, 'route', i.route, 'component_key', i.component_key,
                    'is_navigable', coalesce(i.is_navigable, true), 'interface_type', i.interface_type,
                    'display_order', i.display_order, 'icon', i.icon_path,
                    'privilege_ids', to_jsonb(i.privilege_ids), 'privilege_codes', to_jsonb(i.privilege_codes))
                  order by i.interface_id), '[]'::jsonb)
                from eff_i i where i.module_id = m.module_id)
            ) order by m.module_id), '[]'::jsonb)
          from admin.application_module m
          where m.application_id = a.application_id and m.status = true
            and exists (select 1 from eff_i i where i.module_id = m.module_id))
      ) as app_j
      from admin.application a
      left join admin.organization_application oa on oa.organization_id = v_org and oa.application_id = a.application_id and oa.status = true
      left join roles rl on rl.application_id = a.application_id
      where a.status = true
        and admin.fn_effective_organization_application(v_org, a.application_id)
        and exists (select 1 from eff_i i where i.application_id = a.application_id)
    ) q;
  end if;

  -- The canonical profile: the employee record of the expanded organization, else the first permitting employee record; else a platform identity.
  select jsonb_build_object(
           'source', 'EMPLOYEE', 'employee_id', e.employee_id, 'employee_number', e.employee_number, 'organization_id', e.organization_id,
           'first_name', e.first_name, 'last_name', e.last_name, 'preferred_name', e.preferred_name, 'work_email', e.work_email,
           'display_name', coalesce(nullif(btrim(e.preferred_name), ''), btrim(e.first_name || ' ' || e.last_name)),
           'employment_status', e.employment_status, 'profile_image_path', e.profile_image_path, 'profile_image_updated_at', e.profile_image_updated_at)
    into v_profile
  from wfo.wfo_employee e
  where e.auth_user_id = v_uid and admin.fn_employee_status_permits_access(e.employment_status)
  order by (e.organization_id = v_org) desc nulls last, e.created_at
  limit 1;
  if v_profile is null then
    v_profile := jsonb_build_object('source', 'PLATFORM', 'employee_id', null, 'employee_number', null, 'organization_id', null,
      'first_name', null, 'last_name', null, 'preferred_name', null, 'work_email', null,
      'display_name', coalesce(nullif(btrim((select u.raw_user_meta_data ->> 'full_name' from auth.users u where u.id = v_uid)), ''), case when v_admin then 'System Administrator' else v_email end),
      'employment_status', null, 'profile_image_path', null, 'profile_image_updated_at', null);
  end if;

  select to_jsonb(c) into v_ctx from (select uc.active_organization_id, uc.active_application_id from admin.user_context uc where uc.auth_user_id = v_uid) c;

  return jsonb_build_object(
    'principal', jsonb_build_object('auth_user_id', v_uid, 'login_email', v_email, 'is_system_administrator', v_admin, 'profile', v_profile),
    'has_access', v_any,
    'access_blockers', to_jsonb(v_blockers),
    'organizations', v_orgs,
    'active_context', v_ctx,
    'expanded_organization_id', v_org,
    'applications', v_apps
  );
end;
$fn$;

comment on function admin.fn_current_identity_and_access(bigint) is
  'Caller-bound (auth.uid()) identity + access. Accepts an organization of the CALLER, never a user. Reads no admin.app_user. 20261007120000.';

revoke all on function admin.fn_current_identity_and_access(bigint) from public, anon;
grant execute on function admin.fn_current_identity_and_access(bigint) to authenticated;

do $post$
begin
  if not has_function_privilege('authenticated', 'admin.fn_current_identity_and_access(bigint)', 'execute') then raise exception '20261007120000 post-condition failed: authenticated cannot execute the function.'; end if;
  if has_function_privilege('authenticated', 'admin.fn_effective_interface_privileges(uuid,bigint)', 'execute') then raise exception '20261007120000 post-condition failed: the UUID evaluator must stay internal.'; end if;
  if pg_get_functiondef('admin.fn_current_identity_and_access(bigint)'::regprocedure) ~* 'app_user' then raise exception '20261007120000 post-condition failed: the function references app_user.'; end if;
  if pg_get_functiondef('admin.fn_principal_can_access_organization(uuid,bigint)'::regprocedure) ~* 'app_user' or pg_get_functiondef('admin.fn_global_admin_principal(uuid)'::regprocedure) ~* 'app_user' then
    raise exception '20261007120000 post-condition failed: a predicate references app_user.';
  end if;
end $post$;

commit;
notify pgrst, 'reload schema';
