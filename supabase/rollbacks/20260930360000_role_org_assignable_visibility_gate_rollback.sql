-- Rollback for 20260930360000_role_org_assignable_visibility_gate.sql
--
-- Restores admin.fn_can_view_role_row and admin.fn_role_directory() to the exact bodies confirmed
-- live on ftvphmlllttgtpmmgzvp before 20260930360000 ran (byte-for-byte identical to what
-- 20260930358000's own rollback already targets -- 358000 never actually applied, so this IS the
-- database's real pre-image), and un-publishes the eight standard templates. This REOPENS both the
-- organization_role visibility gate and the org_assignable gap. Run only if the forward migration
-- itself is being reverted.
--
-- ⚠️ DROP + CREATE, not CREATE OR REPLACE, for fn_role_directory() -- going from 17 output columns
-- back to 13 hits the identical 42P13 "cannot change return type of existing function" error the
-- forward migration's own header documents. This is exactly the mistake 20260930358000's rollback
-- makes; it is not repeated here.

begin;

do $preflight$
begin
  if to_regprocedure('admin.fn_can_view_role_row(bigint,text,bigint,boolean)') is null then
    raise exception 'admin.fn_can_view_role_row not found. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_role_directory()') is null then
    raise exception 'admin.fn_role_directory() not found. Nothing was changed.';
  end if;
end $preflight$;

CREATE OR REPLACE FUNCTION "admin"."fn_can_view_role_row"("p_role_id" bigint, "p_role_code" "text", "p_organization_id" bigint, "p_status" boolean) RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
  select
    p_role_id is not null
    and p_status = true
    and (
      admin.fn_is_confirmed_administrator()
      or (
        p_organization_id is null
        and p_role_code <> 'ADMIN'
        and exists (
          select 1
          from admin.organization_role oro
          where oro.role_id = p_role_id
            and oro.status = true
            and admin.fn_can_access_organization(oro.organization_id)
        )
      )
      or (
        p_organization_id is not null
        and admin.fn_can_access_organization(p_organization_id)
      )
    );
$$;

comment on function admin.fn_can_view_role_row(bigint, text, bigint, boolean) is 'Pre-20260930360000 body restored by rollback.';

drop function admin.fn_role_directory();

create function admin.fn_role_directory()
returns table (
  role_id bigint,
  role_code text,
  role_name text,
  role_description text,
  organization_id bigint,
  organization_name text,
  application_id bigint,
  application_name text,
  status boolean,
  scope text,
  is_protected boolean,
  can_edit boolean,
  is_root_context boolean
)
language plpgsql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_caller uuid := auth.uid();
  v_active_org bigint;
  v_provider bigint;
  v_is_admin boolean;
  v_is_root boolean;
begin
  if v_caller is null then
    raise exception 'Authentication is required.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;

  v_active_org := admin.fn_caller_organization_id();
  if v_active_org is null then
    return;
  end if;

  v_provider := admin.fn_provider_organization_id();
  v_is_admin := admin.fn_is_confirmed_administrator();
  v_is_root := v_is_admin and v_active_org = v_provider;

  if not v_is_admin and not admin.fn_has_interface_privilege_in_org(v_active_org, array['ROLES']::text[], 'READ') then
    return;
  end if;

  return query
  select
    r.role_id,
    r.role_code::text,
    r.role_name::text,
    r.role_description::text,
    r.organization_id,
    o.organization_name::text,
    r.application_id,
    a.application_name::text,
    r.status,
    case when r.organization_id is null then 'global' else 'organization' end,
    admin.fn_is_platform_protected_role(r.role_id),
    case
      when r.organization_id is null then v_is_root
      else (not v_is_admin) and r.organization_id = v_active_org and admin.fn_has_interface_privilege_in_org(v_active_org, array['ROLES']::text[], 'UPDATE')
    end,
    v_is_root
  from admin.role r
  join admin.application a on a.application_id = r.application_id and a.status = true
  left join admin.organization o on o.organization_id = r.organization_id
  where r.status = true
    and (
      (v_is_root and (r.organization_id is null or r.organization_id = v_provider))
      or
      (not v_is_root and (
        r.organization_id = v_active_org
        or (
          r.organization_id is null
          and r.role_code <> 'ADMIN'
          and admin.fn_effective_organization_application(v_active_org, r.application_id)
          and exists (
            select 1 from admin.organization_role oro
            where oro.role_id = r.role_id and oro.organization_id = v_active_org and oro.status = true
          )
        )
      ))
    )
  order by (r.organization_id is not null), r.role_name;
end;
$function$;

comment on function admin.fn_role_directory() is 'Pre-20260930360000 body (20260930355000 version) restored by rollback.';

revoke all on function admin.fn_role_directory() from public, anon, service_role;
grant execute on function admin.fn_role_directory() to authenticated;

-- ⚠️ DETERMINISTIC REVERSAL, not a captured-snapshot restore: every one of these eight codes was
-- confirmed org_assignable = false immediately before 20260930360000 ran (see its own header
-- evidence), so setting them back to false is the exact pre-image, not a guess.
alter table admin.role disable trigger trg_protect_role_scope;

update admin.role
set org_assignable = false
where organization_id is null
  and role_code in ('ORG_ADMIN', 'DTS_CORE_ADMIN', 'EMPLOYEE', 'HRMANAGER', 'WFO_ADMIN', 'MFINAD', 'MFIN_ADMIN', 'DRUTHIAI_ADMIN');

alter table admin.role enable trigger trg_protect_role_scope;

do $postcheck$
declare
  v_src text;
  v_cols int;
begin
  v_src := (select prosrc from pg_proc where oid = to_regprocedure('admin.fn_can_view_role_row(bigint,text,bigint,boolean)'));
  if v_src not like '%organization_role%' then
    raise exception 'Postcondition failed: organization_role gate is still missing after rollback. Rolling back the rollback.';
  end if;

  select count(*) into v_cols from pg_proc p, unnest(p.proargmodes) m where p.oid = to_regprocedure('admin.fn_role_directory()') and m = 't';
  if v_cols <> 13 then
    raise exception 'Postcondition failed: fn_role_directory() has % output columns, expected 13 after rollback.', v_cols;
  end if;
  if exists (select 1 from admin.role where role_code in ('ORG_ADMIN', 'DTS_CORE_ADMIN', 'EMPLOYEE', 'HRMANAGER', 'WFO_ADMIN', 'MFINAD', 'MFIN_ADMIN', 'DRUTHIAI_ADMIN') and org_assignable) then
    raise exception 'Postcondition failed: a standard template role is still org_assignable after rollback.';
  end if;
  raise notice 'Rollback postcondition passed.';
end $postcheck$;

commit;

notify pgrst, 'reload schema';
