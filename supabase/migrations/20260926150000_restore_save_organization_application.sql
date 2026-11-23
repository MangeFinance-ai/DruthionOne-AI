-- Druthion One -- recreate admin.fn_save_organization_application, missing live.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Reported live: Platform Root provisioning MFIN to Organization A -- US fails with "Unable to
-- save organization application. Please try again." (src/features/organization-applications/
-- services/organization-application.service.ts:56-71, saveOrganizationApplication, swallows the
-- real PostgREST error the same way AppUserForm's did before this session's Defect A fix).
--
-- Root cause, confirmed live: admin.fn_save_organization_application does not exist in this
-- database at all (to_regprocedure returns null for every arity). It was defined in
-- supabase/migrations/20260911130000_organization_applications_and_locations.sql, targeting the
-- pre-split admin schema, and never re-created under admin when the schema-per-domain
-- split landed -- the same class of gap as admin.fn_move_organization_sibling, closed earlier
-- this session by 20260926140000_platform_root_org_picker_scope.sql for an unrelated function.
--
-- The table it writes, admin.organization_application, is NOT missing anything: RLS is enabled
-- there with four correct, already-live policies (organization_application_insert/update/delete
-- require admin.fn_is_confirmed_administrator() plus both the organization and application rows
-- being active; organization_application_select requires admin.fn_can_access_organization()).
-- Those policies are untouched by this migration and by every earlier migration this session --
-- confirmed via direct introspection immediately before writing this file. Recreating the
-- function AS SECURITY INVOKER (its original, live-confirmed design) means that existing,
-- correct RLS is what authorizes every write this function performs; no new SECURITY DEFINER
-- surface is introduced. This also means Platform Root's unconditional, cross-organization
-- ability to provision applications (section 1 of the confirmed product model: "Provision or
-- revoke licensed applications for organizations") is unaffected by
-- 20260926130000_platform_root_tenant_scope_boundary.sql -- that migration deliberately left
-- organization_application's own RLS untouched, and this file does the same.
--
-- Body is otherwise byte-for-byte the original from 20260911130000, with admin
-- re-pointed to admin.
--
-- Schema: admin. Reversible:
--   supabase/rollbacks/20260926150000_restore_save_organization_application_rollback.sql

begin;

set local check_function_bodies = off;

-- ============================================================================
-- PART 0 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regclass('admin.organization_application') is null then
    raise exception 'admin.organization_application does not exist. Nothing was changed.';
  end if;
  if not (select relrowsecurity from pg_class where oid = 'admin.organization_application'::regclass) then
    raise exception 'RLS is not enabled on admin.organization_application. Nothing was changed -- this function is SECURITY INVOKER and depends on it.';
  end if;
  if (select count(*) from pg_policies where schemaname = 'admin' and tablename = 'organization_application') <> 4 then
    raise exception 'Expected 4 RLS policies on admin.organization_application. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_save_organization_application(uuid, bigint, bigint, boolean, boolean, timestamptz, jsonb)') is not null then
    raise exception 'admin.fn_save_organization_application already exists. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 1 -- The function. SECURITY INVOKER on purpose -- see header. Behavior unchanged from
-- the pre-split original: upsert by organization_application_id (null = insert), advisory-locked
-- per organization so two concurrent "make this the default" calls cannot both clear-then-set,
-- one application per organization enforced on insert, at most one active default per
-- organization enforced by atomically clearing the previous one first.
-- ============================================================================
create function admin.fn_save_organization_application(
  p_organization_application_id uuid,
  p_organization_id bigint,
  p_application_id bigint,
  p_status boolean,
  p_is_default boolean,
  p_provisioned_at timestamptz,
  p_launch_settings jsonb
)
returns setof admin.organization_application
language plpgsql
security invoker
set search_path = admin, pg_temp
as $$
declare
  v_id uuid;
  v_existing admin.organization_application%rowtype;
  v_default boolean := coalesce(p_is_default, false) and coalesce(p_status, true);
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  if p_organization_id is null or p_application_id is null then raise exception 'Organization and application are required.'; end if;
  if not exists (select 1 from admin.organization where organization_id = p_organization_id) then raise exception 'Organization does not exist.'; end if;
  if not exists (select 1 from admin.application where application_id = p_application_id) then raise exception 'Application does not exist.'; end if;

  perform pg_advisory_xact_lock(p_organization_id);

  if p_organization_application_id is null then
    if exists (select 1 from admin.organization_application where organization_id = p_organization_id and application_id = p_application_id) then
      raise exception 'This organization already has that application.';
    end if;
    if v_default then
      update admin.organization_application
      set is_default = false, updated_at = now(), updated_by = auth.uid()
      where organization_id = p_organization_id and status = true and is_default = true;
    end if;
    insert into admin.organization_application
      (organization_id, application_id, status, provisioned_at, provisioned_by, is_default, launch_settings, created_by, updated_by)
    values
      (p_organization_id, p_application_id, coalesce(p_status, true), coalesce(p_provisioned_at, now()), auth.uid(), v_default, coalesce(p_launch_settings, '{}'::jsonb), auth.uid(), auth.uid())
    returning organization_application_id into v_id;
  else
    select * into v_existing from admin.organization_application where organization_application_id = p_organization_application_id for update;
    if not found then raise exception 'Organization application does not exist.'; end if;
    if v_existing.organization_id <> p_organization_id or v_existing.application_id <> p_application_id then
      raise exception 'Organization and application cannot be changed after provisioning.';
    end if;
    if v_default then
      update admin.organization_application
      set is_default = false, updated_at = now(), updated_by = auth.uid()
      where organization_id = p_organization_id and organization_application_id <> p_organization_application_id and status = true and is_default = true;
    end if;
    update admin.organization_application
    set status = coalesce(p_status, true), is_default = v_default,
        launch_settings = coalesce(p_launch_settings, launch_settings), updated_at = now(), updated_by = auth.uid()
    where organization_application_id = p_organization_application_id;
    v_id := p_organization_application_id;
  end if;

  return query select * from admin.organization_application where organization_application_id = v_id;
end;
$$;

revoke all on function admin.fn_save_organization_application(uuid, bigint, bigint, boolean, boolean, timestamptz, jsonb) from public, anon;
grant execute on function admin.fn_save_organization_application(uuid, bigint, bigint, boolean, boolean, timestamptz, jsonb) to authenticated;

-- ============================================================================
-- PART 2 -- Closing assertions.
-- ============================================================================
do $$
declare
  v_sig constant text := 'admin.fn_save_organization_application(uuid, bigint, bigint, boolean, boolean, timestamptz, jsonb)';
begin
  if to_regprocedure(v_sig) is null then
    raise exception 'POST-CONDITION FAILED: fn_save_organization_application was not created.';
  end if;
  if not has_function_privilege('authenticated', v_sig, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated cannot execute fn_save_organization_application.';
  end if;
  if has_function_privilege('anon', v_sig, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: anon can execute fn_save_organization_application -- it must not.';
  end if;

  raise notice 'admin.fn_save_organization_application created. authenticated has EXECUTE; anon does not.';
end $$;

commit;

notify pgrst, 'reload schema';
