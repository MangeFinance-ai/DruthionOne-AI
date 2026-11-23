-- Druthion One -- one authorized operation for "create an organization and entitle it".
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Creating a usable organization currently takes three separate client round-trips: create it
-- (fn_provider_create_organization or fn_create_descendant_organization), provision its
-- applications (fn_save_organization_application, once per application), and enable a role for
-- it (admin.organization_role, written directly). Nothing binds them, so a half-provisioned
-- organization is the ordinary outcome of a dropped connection, and the entitlement ceiling is
-- checked nowhere on the create path at all -- a parent could provision a child with an
-- application the parent does not itself hold.
--
-- This is one transaction that does all three, with the authorization and the ceiling enforced
-- server-side.
--
-- ⚠️ IT DOES NOT CREATE AN ADMIN USER, AND MUST NOT. A Supabase Auth identity cannot be created
--    from inside Postgres -- that call belongs to an Edge Function holding the service-role key
--    (see supabase/functions/create-app-user). Organization provisioning and admin bootstrap are
--    therefore two operations the UI performs in sequence, never one transaction, because the
--    Auth step cannot live inside either of them.
--
-- ⚠️ ORGANIZATION CREATION IS DELEGATED, NOT REIMPLEMENTED. fn_provider_create_organization and
--    fn_create_descendant_organization already own code/name validation, the display_order
--    sequencing, the parent-type rules and the M-F hierarchy trigger. Reimplementing any of that
--    here would be a second, divergent definition of what an organization is.
--
-- ⚠️ THE PARENT IS NOT TRUSTED FROM THE CALLER. p_parent_organization_id is validated against
--    fn_can_create_organization -- the SAME oracle the Organization Hub button's visibility is
--    now wired to -- so a caller cannot pass an out-of-subtree parent and have it honoured. A
--    NULL parent means "under the provider", and fn_can_create_organization already refuses that
--    for everyone except a confirmed administrator.
--
-- Schema: admin. Reversible:
--   supabase/rollbacks/20260929100200_provision_organization_rollback.sql

begin;

set local check_function_bodies = off;

-- ============================================================================
-- PART 0 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regprocedure('admin.fn_can_create_organization(bigint)') is null then
    raise exception 'admin.fn_can_create_organization(bigint) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_provider_create_organization(text, text, text, bigint, bigint, bigint, text, text, text)') is null then
    raise exception 'admin.fn_provider_create_organization(...) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_create_descendant_organization(bigint, text, text, text, bigint, bigint, bigint, text, text, text)') is null then
    raise exception 'admin.fn_create_descendant_organization(...) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_effective_organization_application(bigint, bigint)') is null then
    raise exception 'admin.fn_effective_organization_application(bigint, bigint) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_provider_organization_id()') is null then
    raise exception 'admin.fn_provider_organization_id() does not exist. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.role where role_code = 'ORG_ADMIN' and organization_id is null) then
    raise exception 'The global ORG_ADMIN template does not exist -- run 20260929100000 first. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 1 -- The RPC.
-- ============================================================================
create or replace function admin.fn_provision_organization(
  p_parent_organization_id bigint,
  p_organization_code      text,
  p_organization_name      text,
  p_organization_type      text default 'OPERATING_ENTITY',
  p_country_id             bigint default null,
  p_state_id               bigint default null,
  p_city_id                bigint default null,
  p_time_zone              text default null,
  p_currency_code          text default null,
  p_currency_symbol        text default null,
  p_application_ids        bigint[] default '{}'
)
returns jsonb
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_provider        bigint;
  v_parent          bigint;
  v_created         jsonb;
  v_new_org_id      bigint;
  v_org_admin_role  bigint;
  v_app_id          bigint;
  v_rejected        bigint[] := '{}';
  v_provisioned     integer := 0;
begin
  v_provider := admin.fn_provider_organization_id();
  if v_provider is null then
    raise exception 'No canonical provider organization is configured.';
  end if;

  -- ══ 1. AUTHORIZE, BEFORE ANYTHING IS WRITTEN ═════════════════════════════
  -- ⚠️ THE SAME ORACLE THE BUTTON USES. fn_can_create_organization is what the Organization Hub
  --    now consults to decide whether to render "Create Organization"; checking anything else
  --    here would let the UI offer an action the backend refuses, or hide one it would allow.
  if not admin.fn_can_create_organization(p_parent_organization_id) then
    raise exception 'You are not authorized to create an organization under that parent.';
  end if;

  -- A NULL parent means the provider. fn_can_create_organization has already established that
  -- only a confirmed administrator may reach this branch.
  v_parent := coalesce(p_parent_organization_id, v_provider);

  if not exists (select 1 from admin.organization where organization_id = v_parent and status = true) then
    raise exception 'Parent organization % is unknown or inactive.', v_parent;
  end if;

  -- ══ 2. CREATE, BY DELEGATION ═════════════════════════════════════════════
  -- Which routine is not a preference: a child of the provider is a tenant root and has its own
  -- creation path; anything else is a descendant inside an existing tenant. Neither can do the
  -- other's job.
  if v_parent = v_provider then
    v_created := admin.fn_provider_create_organization(
      p_organization_code, p_organization_name, p_organization_type,
      p_country_id, p_state_id, p_city_id, p_time_zone, p_currency_code, p_currency_symbol
    );
  else
    v_created := admin.fn_create_descendant_organization(
      v_parent, p_organization_code, p_organization_name, p_organization_type,
      p_country_id, p_state_id, p_city_id, p_time_zone, p_currency_code, p_currency_symbol
    );
  end if;

  v_new_org_id := (v_created ->> 'organization_id')::bigint;
  if v_new_org_id is null then
    raise exception 'Organization creation did not return an organization_id.';
  end if;

  -- ══ 3. ENTITLEMENT, BOUNDED BY THE PARENT'S OWN CEILING ══════════════════
  -- ⚠️ EVERY APPLICATION MUST ALREADY BE EFFECTIVE FOR THE PARENT. Not merely present in a raw
  --    organization_application row for the parent -- EFFECTIVE, which since
  --    20260929100100 means the parent's whole ancestor chain holds it too. Provisioning a child
  --    with an application its parent cannot itself use would create entitlement out of nothing
  --    and make the runtime ceiling immediately disagree with the provisioned rows.
  --
  -- ⚠️ REJECTION IS AN EXCEPTION, NOT A SILENT SKIP. A caller that asked for five applications
  --    and silently got three would believe the organization was fully provisioned.
  if p_application_ids is not null and array_length(p_application_ids, 1) is not null then
    select array_agg(distinct a)
    into v_rejected
    from unnest(p_application_ids) as x(a)
    where not admin.fn_effective_organization_application(v_parent, a);

    if v_rejected is not null and array_length(v_rejected, 1) is not null then
      raise exception 'The parent organization is not entitled to one or more of the requested applications.'
        using detail = jsonb_build_object('rejected_application_ids', v_rejected)::text;
    end if;

    -- ⚠️ NO `on conflict` ANYWHERE IN THIS FUNCTION, AND THAT IS NOT AN OVERSIGHT.
    --    admin.organization_application, admin.organization_role and admin.role_application each
    --    carry a PRIMARY KEY on a surrogate uuid and NO unique constraint on their natural key
    --    (verified against pg_constraint, not assumed). `on conflict (organization_id,
    --    application_id)` would raise "no unique or exclusion constraint matching the ON CONFLICT
    --    specification" at runtime, and a bare `on conflict do nothing` would silently never fire
    --    and let duplicates accumulate. Explicit update-then-insert is the only correct shape
    --    here until those natural keys are constrained.
    foreach v_app_id in array p_application_ids
    loop
      update admin.organization_application
      set status = true, updated_at = now()
      where organization_id = v_new_org_id and application_id = v_app_id;

      if not found then
        insert into admin.organization_application (organization_id, application_id, status, provisioned_at)
        values (v_new_org_id, v_app_id, true, now());
      end if;
      v_provisioned := v_provisioned + 1;
    end loop;
  end if;

  -- ══ 4. ENABLE THE ORG_ADMIN TEMPLATE FOR THE NEW ORGANIZATION ════════════
  -- ⚠️ organization_role IS THE OPT-IN, AND THE ROLE IS NEVER CLONED. The template row itself
  --    stays organization_id IS NULL and shared; what is per-organization is this enablement.
  --    fn_assign_access reads exactly this row to decide whether a role may be assigned in an
  --    organization, and never reads role.organization_id for an ordinary role -- verified
  --    against its live body, not assumed.
  select role_id into v_org_admin_role
  from admin.role where role_code = 'ORG_ADMIN' and organization_id is null and status = true;

  if v_org_admin_role is null then
    raise exception 'The global ORG_ADMIN template is missing or inactive.';
  end if;

  insert into admin.organization_role (organization_id, role_id, status)
  select v_new_org_id, v_org_admin_role, true
  where not exists (
    select 1 from admin.organization_role
    where organization_id = v_new_org_id and role_id = v_org_admin_role
  );

  -- role_application is what fn_assign_access joins to decide which interfaces materialize, and
  -- what fn_switch_application's ordinary path requires. ORG_ADMIN's own five interfaces are all
  -- ROOT, so ROOT must be present; the requested applications are added so an ORG_ADMIN holder
  -- can switch into them once they are granted interfaces there.
  insert into admin.role_application (role_id, application_id, status)
  select v_org_admin_role, a.application_id, true
  from (select 2::bigint as application_id union select unnest(coalesce(p_application_ids, '{}'))) a
  where a.application_id is not null
    and not exists (
      select 1 from admin.role_application ra
      where ra.role_id = v_org_admin_role and ra.application_id = a.application_id
    );

  return v_created
    || jsonb_build_object(
         'applications_provisioned', v_provisioned,
         'org_admin_role_id', v_org_admin_role
       );
end;
$function$;

revoke all on function admin.fn_provision_organization(bigint, text, text, text, bigint, bigint, bigint, text, text, text, bigint[]) from public;
grant execute on function admin.fn_provision_organization(bigint, text, text, text, bigint, bigint, bigint, text, text, text, bigint[]) to authenticated;

-- ============================================================================
-- PART 2 -- Closing assertions.
-- ============================================================================
do $$
declare
  v_sig constant text := 'admin.fn_provision_organization(bigint, text, text, text, bigint, bigint, bigint, text, text, text, bigint[])';
begin
  if to_regprocedure(v_sig) is null then
    raise exception 'POST-CONDITION FAILED: fn_provision_organization was not created.';
  end if;
  if not has_function_privilege('authenticated', v_sig, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated cannot execute fn_provision_organization.';
  end if;
  if has_function_privilege('anon', v_sig, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: anon can execute fn_provision_organization -- it must not.';
  end if;
  raise notice 'admin.fn_provision_organization created.';
end $$;

commit;

notify pgrst, 'reload schema';
