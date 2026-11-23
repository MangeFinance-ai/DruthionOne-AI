-- Rollback for 20260930355000_role_governance_context_and_visibility.sql
--
-- Restores fn_can_create_role / fn_can_manage_role / fn_can_manage_role_interface_privilege to
-- their exact pre-image bodies (global-role branch = plain confirmed-administrator check, no
-- root-context requirement), drops fn_role_directory / fn_is_confirmed_administrator_at_provider_root
-- / fn_is_platform_protected_role, and drops admin.role.is_platform_protected. This REOPENS both
-- root causes the forward migration closed. Run only if the forward migration itself is being
-- reverted.

begin;

do $preflight$
begin
  if to_regprocedure('admin.fn_can_create_role(bigint,bigint)') is null
     or to_regprocedure('admin.fn_can_manage_role(bigint,text)') is null
     or to_regprocedure('admin.fn_can_manage_role_interface_privilege(bigint,text)') is null then
    raise exception 'One or more target functions not found. Nothing was changed.';
  end if;
end $preflight$;

CREATE OR REPLACE FUNCTION "admin"."fn_can_create_role"("p_organization_id" bigint, "p_application_id" bigint) RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
  select
    case
      when p_organization_id is null then admin.fn_is_confirmed_administrator()
      else
        admin.fn_can_access_organization(p_organization_id)
        and admin.fn_has_interface_privilege_in_org(p_organization_id, array['ROLES'], 'CREATE')
        and exists (select 1 from admin.application a where a.application_id = p_application_id and a.status = true)
        and exists (select 1 from admin.organization_application oa where oa.organization_id = p_organization_id and oa.application_id = p_application_id and oa.status = true)
    end;
$$;

CREATE OR REPLACE FUNCTION "admin"."fn_can_manage_role"("p_role_id" bigint, "p_privilege_code" "text") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
  select exists (
    select 1
    from admin.role r
    where r.role_id = p_role_id
      and (
        (r.organization_id is null and admin.fn_is_confirmed_administrator())
        or (
          r.organization_id is not null
          and admin.fn_can_access_organization(r.organization_id)
          and admin.fn_has_interface_privilege_in_org(r.organization_id, array['ROLES'], upper(p_privilege_code))
        )
      )
  );
$$;

CREATE OR REPLACE FUNCTION "admin"."fn_can_manage_role_interface_privilege"("p_role_id" bigint, "p_privilege_code" "text") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
  select exists (
    select 1
    from admin.role r
    where r.role_id = p_role_id
      and r.status = true
      and (
        (r.organization_id is null and admin.fn_is_confirmed_administrator())
        or (
          r.organization_id is not null
          and admin.fn_can_access_organization(r.organization_id)
          and admin.fn_has_interface_privilege_in_org(r.organization_id, array['ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS'], upper(p_privilege_code))
        )
      )
  );
$$;

comment on function admin.fn_can_create_role(bigint, bigint) is 'Pre-20260930355000 body restored by rollback.';
comment on function admin.fn_can_manage_role(bigint, text) is 'Pre-20260930355000 body restored by rollback.';
comment on function admin.fn_can_manage_role_interface_privilege(bigint, text) is 'Pre-20260930355000 body restored by rollback.';

drop function if exists admin.fn_role_directory();
drop function if exists admin.fn_is_confirmed_administrator_at_provider_root();
drop function if exists admin.fn_is_platform_protected_role(bigint);
alter table admin.role drop column if exists is_platform_protected;

do $postcheck$
declare v_src text;
begin
  select prosrc into v_src from pg_proc where oid = to_regprocedure('admin.fn_can_create_role(bigint,bigint)');
  if v_src like '%fn_is_confirmed_administrator_at_provider_root%' then
    raise exception 'Postcondition failed: root-context guard still present after rollback. Rolling back the rollback.';
  end if;
  if to_regprocedure('admin.fn_role_directory()') is not null then
    raise exception 'Postcondition failed: fn_role_directory survived the rollback.';
  end if;
  if exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'role' and column_name = 'is_platform_protected') then
    raise exception 'Postcondition failed: admin.role.is_platform_protected survived the rollback.';
  end if;
  raise notice 'Rollback postcondition passed.';
end $postcheck$;

commit;

notify pgrst, 'reload schema';
