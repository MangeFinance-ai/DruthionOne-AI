-- Druthion One -- close the organization_application authorization gap left
-- open by 20260913190000_harden_druthion_client_acl.sql (PART 5, item 2).
--
-- ============================================================================
-- THE DEFECT THIS FIXES
-- ============================================================================
-- fn_save_organization_application is SECURITY INVOKER and performs no
-- admin/interface check of its own -- it only checks that the organization and
-- application rows EXIST, not that the caller may provision either. RLS on
-- admin.organization_application is therefore its ONLY authorization
-- boundary, and no migration in this repository has ever enabled RLS on that
-- table or declared a policy for it.
--
-- 20260913190000 found this and, rather than leave the function reachable with
-- zero row-level protection behind it, revoked `authenticated` EXECUTE and said
-- explicitly: restore it by proving the RLS, not by re-granting. This migration
-- is that proof.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   1. Enables RLS on organization_application and adds SELECT/INSERT/UPDATE/
--      DELETE policies, matching the existing global-config pattern already
--      used by application / application_module / application_interface (see
--      20260906150000): any active app user may read; only a confirmed
--      administrator holding the ORGANIZATION_APPLICATIONS privilege may write.
--   2. Re-grants `authenticated` EXECUTE on fn_save_organization_application.
--      Because that function is SECURITY INVOKER, the RLS from step 1 is not
--      merely alongside its authorization -- it IS its authorization: every
--      insert/update the function performs now runs under the caller's own
--      row-level policies.
--
-- Deliberately NOT done here: changing fn_save_organization_application to
-- SECURITY DEFINER with an inline check, which is the pattern used for
-- fn_save_role_grants. That function needs DEFINER because it also writes
-- user_role, a table the caller has no direct grant on. This one only ever
-- writes the table the new RLS now covers, so INVOKER plus a correct policy is
-- the smaller change and needs no new privilege escalation surface.
--
-- Schema: admin. Idempotent. Transactional. Reversible:
--   supabase/rollbacks/20260913210000_fix_organization_application_authorization_rollback.sql

begin;

-- ============================================================================
-- PART 1 -- Preflight. Refuse on anything this migration does not recognise,
-- rather than assume the shape it expects.
-- ============================================================================
do $$
begin
  if to_regclass('admin.organization_application') is null then
    raise exception 'admin.organization_application does not exist. Nothing was changed.';
  end if;
  if to_regprocedure(
    'admin.fn_save_organization_application(uuid, bigint, bigint, boolean, boolean, timestamptz, jsonb)'
  ) is null then
    raise exception 'fn_save_organization_application(uuid, bigint, bigint, boolean, boolean, timestamptz, jsonb) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_is_active_app_user()') is null then
    raise exception 'fn_is_active_app_user() does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_has_any_interface_privilege(text[], text)') is null then
    raise exception 'fn_has_any_interface_privilege(text[], text) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_is_confirmed_administrator()') is null then
    raise exception 'fn_is_confirmed_administrator() does not exist. Nothing was changed.';
  end if;
  if not exists (
    select 1 from admin.application_interface where interface_code = 'ORGANIZATION_APPLICATIONS'
  ) then
    raise exception 'No application_interface row for ORGANIZATION_APPLICATIONS. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 2 -- RLS on organization_application. Same shape as application /
-- application_module / application_interface: `drop policy if exists` then
-- `create policy`, so re-running this file is a no-op rather than an error.
-- ============================================================================
alter table admin.organization_application enable row level security;

drop policy if exists organization_application_select on admin.organization_application;
create policy organization_application_select on admin.organization_application for select to authenticated
  using (admin.fn_is_active_app_user());

drop policy if exists organization_application_insert on admin.organization_application;
create policy organization_application_insert on admin.organization_application for insert to authenticated
  with check (
    admin.fn_has_any_interface_privilege(array['ORGANIZATION_APPLICATIONS'], 'CREATE')
    and admin.fn_is_confirmed_administrator()
  );

drop policy if exists organization_application_update on admin.organization_application;
create policy organization_application_update on admin.organization_application for update to authenticated
  using (
    admin.fn_has_any_interface_privilege(array['ORGANIZATION_APPLICATIONS'], 'UPDATE')
    and admin.fn_is_confirmed_administrator()
  )
  with check (
    admin.fn_has_any_interface_privilege(array['ORGANIZATION_APPLICATIONS'], 'UPDATE')
    and admin.fn_is_confirmed_administrator()
  );

drop policy if exists organization_application_delete on admin.organization_application;
create policy organization_application_delete on admin.organization_application for delete to authenticated
  using (
    admin.fn_has_any_interface_privilege(array['ORGANIZATION_APPLICATIONS'], 'DELETE')
    and admin.fn_is_confirmed_administrator()
  );

-- ============================================================================
-- PART 3 -- Restore EXECUTE, now that the table this invoker function writes
-- through is actually protected.
-- ============================================================================
grant execute on function admin.fn_save_organization_application(
  uuid, bigint, bigint, boolean, boolean, timestamptz, jsonb
) to authenticated;

-- ============================================================================
-- PART 4 -- Closing assertions. Inside the transaction, so a violation rolls
-- the whole thing back.
-- ============================================================================
do $$
declare
  v_count int;
  v_sig constant text := 'admin.fn_save_organization_application(uuid, bigint, bigint, boolean, boolean, timestamptz, jsonb)';
begin
  if not (select relrowsecurity from pg_class where oid = 'admin.organization_application'::regclass) then
    raise exception 'FAIL: RLS is not enabled on organization_application.';
  end if;

  select count(*) into v_count from pg_policies
  where schemaname = 'admin' and tablename = 'organization_application';
  if v_count <> 4 then
    raise exception 'FAIL: expected 4 policies on organization_application, found %.', v_count;
  end if;

  if not has_function_privilege('authenticated', v_sig, 'EXECUTE') then
    raise exception 'FAIL: authenticated still cannot execute fn_save_organization_application.';
  end if;
  if has_function_privilege('anon', v_sig, 'EXECUTE') then
    raise exception 'FAIL: anon can execute fn_save_organization_application -- it must not.';
  end if;
  if has_function_privilege('public', v_sig, 'EXECUTE') then
    raise exception 'FAIL: PUBLIC can execute fn_save_organization_application -- it must not.';
  end if;

  raise notice 'organization_application: RLS enabled, 4 policies in place.';
  raise notice 'authenticated EXECUTE restored on fn_save_organization_application; anon and PUBLIC still have none.';
end $$;

commit;

notify pgrst, 'reload schema';
