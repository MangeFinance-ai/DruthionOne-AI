-- Rollback for 20261020090000_default_administration_hub_on_organization_creation.sql
-- Restores admin.fn_provider_create_organization and admin.fn_create_descendant_organization
-- to their 20261007160000 bodies (no automatic ROOT grant). Does not remove any
-- admin.organization_application row the forward migration already wrote —
-- those are data, not schema, and removing them would silently take
-- Administration away from an organization an operator may since be using.
begin;

CREATE OR REPLACE FUNCTION admin.fn_provider_create_organization(p_organization_code text, p_organization_name text, p_organization_type text, p_country_id bigint, p_state_id bigint, p_city_id bigint, p_time_zone text, p_currency_code text, p_currency_symbol text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_provider bigint;
  v_org_id   bigint;
  v_result   jsonb;
begin
  if auth.uid() is null or not admin.fn_auth_account_usable(auth.uid()) then
    raise exception 'No active account was found for the current session.';
  end if;

  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed Platform Administrator may create a tenant organization.';
  end if;

  if to_regprocedure(
       'admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)'
     ) is null then
    raise exception 'The canonical tenant creation primitive is not installed. Refusing to create an organization by any other route.';
  end if;

  v_provider := admin.fn_provider_organization_id();
  if v_provider is null then
    raise exception 'The platform provider organization is not configured. Refusing to create a tenant organization with no canonical parent.';
  end if;

  v_org_id := admin.fn_create_tenant_organization(
    p_organization_code,
    p_organization_name,
    p_organization_type,
    p_country_id,
    p_state_id,
    p_city_id,
    p_time_zone,
    p_currency_code,
    p_currency_symbol
  );

  select jsonb_build_object(
           'organization_id',             o.organization_id,
           'organization_code',           o.organization_code,
           'organization_name',           o.organization_name,
           'parent_organization_id',      o.parent_organization_id,
           'status',                      o.status,
           'organization_type',           o.organization_type,
           'display_order',               o.display_order,
           'tenant_root_organization_id', admin.fn_tenant_root_organization_id(o.organization_id)
         )
    into v_result
  from admin.organization o
  where o.organization_id = v_org_id;

  if v_result is null then
    raise exception 'The tenant organization was created (id %) but could not be read back.', v_org_id;
  end if;

  if (v_result ->> 'parent_organization_id')::bigint is distinct from v_provider then
    raise exception 'Refusing to return organization %: its parent is % but the canonical provider is %.',
      v_org_id, v_result ->> 'parent_organization_id', v_provider;
  end if;

  return v_result;
end
$function$;

CREATE OR REPLACE FUNCTION admin.fn_create_descendant_organization(p_parent_organization_id bigint, p_organization_code text, p_organization_name text, p_organization_type text, p_country_id bigint, p_state_id bigint, p_city_id bigint, p_time_zone text, p_currency_code text, p_currency_symbol text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_provider      bigint;
  v_tenant_root   bigint;
  v_scope_source  text;
  v_anchor        bigint;
  v_authorized    boolean := false;
  v_code          text;
  v_name          text;
  v_type          text;
  v_display_order integer;
  v_org_id        bigint;
  v_result        jsonb;
begin
  if auth.uid() is null or not admin.fn_auth_account_usable(auth.uid()) then
    raise exception 'No active account was found for the current session.';
  end if;

  if p_parent_organization_id is null then
    raise exception 'A parent organization is required. Tenant roots are created through the provider-assisted path, not here.';
  end if;

  v_provider := admin.fn_provider_organization_id();
  if v_provider is null then
    raise exception 'The platform provider organization is not configured. Refusing to place an organization in a hierarchy with no canonical root.';
  end if;

  if p_parent_organization_id = v_provider then
    raise exception 'The platform provider organization cannot be the parent here. A direct child of the provider is a tenant root, which is created through the provider-assisted path.';
  end if;

  if not exists (select 1 from admin.organization o
                 where o.organization_id = p_parent_organization_id and o.status = true) then
    raise exception 'Parent organization % does not exist or is not active.', p_parent_organization_id;
  end if;

  v_tenant_root := admin.fn_tenant_root_organization_id(p_parent_organization_id);
  if v_tenant_root is null then
    raise exception 'Parent organization % is not connected to the canonical provider hierarchy. Refusing to create an organization inside a subtree that has no tenant root.', p_parent_organization_id;
  end if;

  select s.scope_source, s.anchor_organization_id
    into v_scope_source, v_anchor
  from admin.fn_authorized_organizations() s
  where s.organization_id = p_parent_organization_id;

  if v_scope_source is null then
    raise exception 'You are not authorized to administer organization %.', p_parent_organization_id;
  end if;

  if v_scope_source = 'PROVIDER' then
    v_authorized := coalesce(admin.fn_is_confirmed_administrator(), false);

  elsif v_scope_source in ('ADMIN_ANCHOR', 'SUBTREE') then
    if v_anchor is null then
      raise exception 'Organization % is in your scope as % but names no anchor. Refusing to create beneath a scope row that cannot be attributed.', p_parent_organization_id, v_scope_source;
    end if;
    v_authorized := coalesce(
      admin.fn_has_interface_privilege_in_org(v_anchor, array['ORGANIZATIONS'], 'CREATE'), false);

  elsif v_scope_source = 'MEMBERSHIP' then
    v_authorized := false;

  else
    raise exception 'Organization % is in your scope as an unrecognised scope source (%). Refusing to create beneath a scope arm that has not been reviewed for creation authority.', p_parent_organization_id, v_scope_source;
  end if;

  if not v_authorized then
    raise exception 'You are not authorized to create organizations under organization %.', p_parent_organization_id;
  end if;

  v_code := upper(btrim(coalesce(p_organization_code, '')));
  if v_code = '' then
    raise exception 'Organization code is required.';
  end if;

  v_name := btrim(coalesce(p_organization_name, ''));
  if v_name = '' then
    raise exception 'Organization name is required.';
  end if;

  if p_country_id is null or p_state_id is null or p_city_id is null then
    raise exception 'Country, state, and city are required.';
  end if;

  v_type := upper(btrim(coalesce(p_organization_type, '')));
  if v_type = '' then
    v_type := 'OPERATING_ENTITY';
  end if;
  if v_type <> 'OPERATING_ENTITY' then
    raise exception 'Organization type % is not permitted. This platform currently allows only OPERATING_ENTITY.', v_type;
  end if;

  perform pg_advisory_xact_lock(4924017023110001);

  if exists (select 1 from admin.organization o where o.organization_code = v_code) then
    raise exception 'Organization code % is already in use.', v_code;
  end if;

  select coalesce(max(o.display_order), 0) + 1
    into v_display_order
  from admin.organization o
  where o.parent_organization_id = p_parent_organization_id;

  insert into admin.organization (
    organization_code, organization_name, organization_type, parent_organization_id,
    country_id, state_id, city_id,
    time_zone, currency_code, currency_symbol,
    display_order, status
  )
  values (
    v_code, v_name, v_type, p_parent_organization_id,
    p_country_id, p_state_id, p_city_id,
    nullif(btrim(coalesce(p_time_zone, '')), ''),
    nullif(btrim(coalesce(p_currency_code, '')), ''),
    nullif(btrim(coalesce(p_currency_symbol, '')), ''),
    v_display_order, true
  )
  returning organization_id into v_org_id;

  if admin.fn_tenant_root_organization_id(v_org_id) is distinct from v_tenant_root then
    raise exception 'Refusing to create organization %: it resolves to tenant root % but its parent % resolves to %.',
      v_org_id,
      coalesce(admin.fn_tenant_root_organization_id(v_org_id)::text, 'NULL'),
      p_parent_organization_id,
      v_tenant_root;
  end if;

  select jsonb_build_object(
           'organization_id',             o.organization_id,
           'organization_code',           o.organization_code,
           'organization_name',           o.organization_name,
           'organization_type',           o.organization_type,
           'parent_organization_id',      o.parent_organization_id,
           'tenant_root_organization_id', admin.fn_tenant_root_organization_id(o.organization_id),
           'status',                      o.status,
           'display_order',               o.display_order
         )
    into v_result
  from admin.organization o
  where o.organization_id = v_org_id;

  if v_result is null then
    raise exception 'The organization was created (id %) but could not be read back.', v_org_id;
  end if;

  return v_result;
end
$function$;

commit;
