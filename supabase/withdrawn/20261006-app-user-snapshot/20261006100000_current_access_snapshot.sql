-- ═════════════════════════════════════════════════════════════════════════════
-- admin.fn_current_access_snapshot(p_organization_id) -- the ONE caller-bound read for post-login access.
-- ═════════════════════════════════════════════════════════════════════════════
-- WHY. Sign-in used to rebuild authorization in the browser from five RLS-protected tables (user_role,
-- role_interface_privilege, organization, application*, user_organization) keyed on the LEGACY numeric user_id, while the
-- authoritative engine (admin.fn_effective_interface_privileges(uuid,bigint)) is keyed on auth.uid(). Two engines, one
-- of them evaluated per-row through RLS policies (role_interface_privilege_select calls fn_can_view_role_interface_privilege
-- per row: ~3 s for a 5-role employee on a 1,076-row table, measured live 2026-10-06). That is a performance and consistency
-- hazard; it is NOT claimed here to be the confirmed cause of any specific production error -- the exact production exception
-- has not been captured.
--
-- CONTRACT.
--   * Identity comes from auth.uid() ONLY. The one parameter is an ORGANIZATION, never a user: it selects which of the
--     CALLER's own organizations to expand, and an organization the caller does not belong to raises (fails closed).
--   * The internal UUID evaluator stays non-executable by clients; only this wrapper is granted to `authenticated`.
--   * Applications returned = effectively provisioned to the organization (ancestor ceiling included, via the evaluator)
--     AND carrying at least one effective interface for this caller. FULL_ACCESS is already expanded to CREATE/READ/UPDATE/
--     DELETE by the evaluator; DENY semantics and the admin bypass live in the evaluator, not re-implemented here.
--   * A global System Administrator (ADMIN, provider organization) needs NO employee row and NO app_user.organization_id.
--   * role_codes are informational (org-scoped), never used for a gate.
-- ⚠️ ERRORS carry SQLSTATE 42501 and a hint of the form access_snapshot:<reason>, with a correlation id in DETAIL, so a
--    future failure is attributable without logging tokens or employee data.

begin;

create or replace function admin.fn_current_access_snapshot(p_organization_id bigint default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = admin, auth, pg_temp
as $fn$
declare
  v_uid       uuid := auth.uid();
  v_corr      text := gen_random_uuid()::text;
  v_user      admin.app_user%rowtype;
  v_is_admin  boolean;
  v_orgs      jsonb;
  v_org_ids   bigint[];
  v_any       boolean := false;
  v_org       bigint;
  v_apps      jsonb := '[]'::jsonb;
  v_ctx       jsonb;
begin
  if v_uid is null then
    raise exception 'Not authenticated' using errcode = '42501', hint = 'access_snapshot:no_session', detail = 'correlation_id=' || v_corr;
  end if;
  if not admin.fn_auth_user_is_active(v_uid) then
    raise exception 'Account is not active' using errcode = '42501', hint = 'access_snapshot:inactive_auth_user', detail = 'correlation_id=' || v_corr;
  end if;
  select * into v_user from admin.app_user where auth_user_id = v_uid;
  if not found or v_user.status is not true then
    raise exception 'No active application user for this account' using errcode = '42501', hint = 'access_snapshot:no_active_app_user', detail = 'correlation_id=' || v_corr;
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password first' using errcode = '42501', hint = 'must_change_password', detail = 'correlation_id=' || v_corr;
  end if;

  v_is_admin := admin.fn_user_holds_admin_role(v_uid);

  -- Organizations: active UUID-linked memberships and active UUID-linked role holdings; an administrator also sees the
  -- provider-root picker set. Only organizations that are themselves active are offered (ancestors are checked below, per
  -- application, by the evaluator).
  with member_orgs as (
    select uo.organization_id, bool_or(uo.is_primary) as is_primary, true as is_member
    from admin.user_organization uo where uo.auth_user_id = v_uid and uo.status = true group by 1
    union all
    select ur.organization_id, false, false from admin.user_role ur where ur.auth_user_id = v_uid and ur.status = true group by 1
    union all
    select p.organization_id, false, false from admin.fn_platform_root_organization_picker() p
  ), merged as (
    select organization_id, bool_or(is_primary) as is_primary, bool_or(is_member) as is_member from member_orgs group by 1
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'organization_id', o.organization_id, 'organization_name', o.organization_name,
           'organization_code', o.organization_code, 'logo_path', o.logo_path,
           'logo_updated_at', o.logo_updated_at, 'status', o.status, 'is_primary', m.is_primary, 'is_member', m.is_member)
         order by o.organization_name), '[]'::jsonb),
         coalesce(array_agg(o.organization_id), '{}')
    into v_orgs, v_org_ids
  from merged m join admin.organization o on o.organization_id = m.organization_id and o.status = true;

  if p_organization_id is not null and not (p_organization_id = any (v_org_ids)) then
    raise exception 'Organization is not one of the caller''s organizations' using errcode = '42501', hint = 'access_snapshot:organization_not_permitted', detail = 'correlation_id=' || v_corr;
  end if;

  -- "Does this caller hold access ANYWHERE" -- the sign-in decision -- and, when no organization was asked for, WHICH organization to
  -- expand: the caller's primary one if it carries access, else the first (alphabetical) that does. An administrator's access is
  -- computed, so they always hold it; they start in their primary organization, else the provider root.
  if p_organization_id is null then
    if v_is_admin then
      v_any := true;
      v_org := coalesce(
        (select (e->>'organization_id')::bigint from jsonb_array_elements(v_orgs) e where (e->>'is_primary')::boolean limit 1),
        admin.fn_provider_organization_id());
    else
      for v_org in
        select (e->>'organization_id')::bigint from jsonb_array_elements(v_orgs) e
        order by (e->>'is_primary')::boolean desc, e->>'organization_name'
      loop
        if exists (select 1 from admin.fn_effective_interface_privileges(v_uid, v_org)) then v_any := true; exit; end if;
        v_org := null;
      end loop;
    end if;
  else
    v_org := p_organization_id;
    v_any := v_is_admin or exists (select 1 from admin.fn_effective_interface_privileges(v_uid, v_org));
  end if;
  if v_org is not null and not (v_org = any (v_org_ids)) then v_org := null; end if;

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
    select coalesce(jsonb_agg(app_j order by (app_j->>'application_name')), '[]'::jsonb) into v_apps
    from (
      select jsonb_build_object(
        'application_id', a.application_id, 'application_code', a.application_code, 'application_name', a.application_name,
        'route', a.route, 'display_order', a.display_order, 'is_navigable', coalesce(a.is_navigable, true),
        'is_default', coalesce(oa.is_default, false),
        'role_codes', (select coalesce(to_jsonb(array_agg(distinct c order by c)), '[]'::jsonb)
                       from unnest((case when v_is_admin then array['ADMIN']::text[] else '{}'::text[] end) || coalesce(rl.codes, '{}'::text[])) c),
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

  select to_jsonb(c) into v_ctx from (
    select active_organization_id, active_application_id from admin.user_context where auth_user_id = v_uid
  ) c;

  return jsonb_build_object(
    'identity', jsonb_build_object('auth_user_id', v_uid, 'user_id', v_user.user_id, 'organization_id', v_user.organization_id,
                                   'is_system_administrator', v_is_admin),
    'has_access_anywhere', v_any,
    'organizations', v_orgs,
    'active_context', v_ctx,
    'expanded_organization_id', v_org,
    'applications', v_apps
  );
end;
$fn$;

comment on function admin.fn_current_access_snapshot(bigint) is
  'Caller-bound (auth.uid()) post-login access snapshot. Accepts an organization of the CALLER, never a user. 20261006100000.';

revoke all on function admin.fn_current_access_snapshot(bigint) from public, anon;
grant execute on function admin.fn_current_access_snapshot(bigint) to authenticated;

-- Postcondition: the snapshot is executable by `authenticated` and the UUID evaluator is NOT.
do $post$
begin
  if not has_function_privilege('authenticated', 'admin.fn_current_access_snapshot(bigint)', 'execute') then
    raise exception 'postcondition failed: authenticated cannot execute fn_current_access_snapshot';
  end if;
  if has_function_privilege('authenticated', 'admin.fn_effective_interface_privileges(uuid,bigint)', 'execute') then
    raise exception 'postcondition failed: the UUID evaluator must stay internal';
  end if;
end $post$;

commit;
