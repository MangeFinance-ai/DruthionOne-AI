-- Druthion One -- STAGE 8a of the admin.app_user decommissioning: retire every legacy numeric-identity FUNCTION and the two triggers that kept app_user and employees in step.
-- (docs/APP-USER-DECOMMISSION-PLAN.md)
--
-- WHAT THIS DOES
--   1. Archives, then drops, 37 functions: the numeric (bigint user id) overloads that migrations 130000..212000 replaced with Auth-UUID versions, and the helpers that existed only to
--      translate between an Auth UUID and admin.app_user.user_id (fn_caller_user_id, fn_legacy_user_id_for, fn_is_active_app_user, mfin.fn_mfin_is_active_app_user), to create a profile row
--      (fn_create_app_user_profile, fn_create_login_profile, fn_signup_register_user, fn_onboard_organization, fn_complete_organization_onboarding, fn_provision_app_user_from_request,
--      wfo.fn_create_employee_record's 4-argument form) or to link an employee to one (wfo.fn_link_employee_login, fn_eligible_*, fn_backfill_organization_administrators).
--   2. Drops the two triggers on admin.app_user whose functions are being retired (trg_app_user_auth_user_id_sync, trg_validate_app_user_primary_organization).
--   3. Rewrites admin.fn_has_any_interface_privilege to read user_role by Auth UUID (it joined admin.app_user), and re-states admin.fn_organization_deletion_impact with the word
--      "app_user" removed from a comment, so that nothing in the runtime code paths names the legacy table any more.
--
-- NOTHING IS GRANTED OR WIDENED. Every dropped function is stored (definition + ACL) in app_audit.legacy_object_archive, which only the migration owner can read; the rollback replays it.
-- A function that does not exist is skipped (the migration is re-runnable). DROP is NOT cascaded: a policy, view, default or trigger that still depends on one aborts the migration.
begin;

do $pre$ begin
  if to_regprocedure('admin.fn_effective_interface_privileges(uuid,bigint)') is null
     or to_regprocedure('admin.fn_auth_account_usable(uuid)') is null
     or to_regprocedure('admin.fn_current_identity_and_access(bigint)') is null
     or to_regprocedure('wfo.fn_create_employee_record(bigint,uuid,jsonb)') is null then
    raise exception '20261007220000 requires the UUID-native migrations 20261007120000..20261007212000. Nothing was changed.';
  end if;
end $pre$;

create table if not exists app_audit.legacy_object_archive (
  archive_id   bigint generated always as identity primary key,
  migration    text        not null,
  kind         text        not null check (kind in ('function', 'function_replaced', 'trigger', 'policy', 'policy_replaced', 'column', 'constraint', 'index', 'table_acl')),
  identity     text        not null,
  definition   text        not null,
  acl          jsonb,
  archived_at  timestamptz not null default now()
);
alter table app_audit.legacy_object_archive enable row level security;
revoke all on app_audit.legacy_object_archive from public, anon, authenticated;

-- ── 1. the two triggers on admin.app_user whose functions are retired ──
insert into app_audit.legacy_object_archive (migration, kind, identity, definition)
select '20261007220000', 'trigger', t.tgname || ' on ' || c.oid::regclass::text, pg_get_triggerdef(t.oid)
from pg_trigger t join pg_class c on c.oid = t.tgrelid
where c.oid = 'admin.app_user'::regclass and not t.tgisinternal
  and t.tgname in ('trg_app_user_auth_user_id_sync', 'trg_validate_app_user_primary_organization');
drop trigger if exists trg_app_user_auth_user_id_sync on admin.app_user;
drop trigger if exists trg_validate_app_user_primary_organization on admin.app_user;

-- ── 2. rewrites (archived first) ──
insert into app_audit.legacy_object_archive (migration, kind, identity, definition, acl)
select '20261007220000', 'function_replaced', p.oid::regprocedure::text, pg_get_functiondef(p.oid),
       (select coalesce(jsonb_agg(jsonb_build_object('grantee', case when a.grantee = 0 then 'public' else a.grantee::regrole::text end, 'privilege', a.privilege_type)), '[]'::jsonb) from aclexplode(p.proacl) a)
from pg_proc p
where p.oid in ('admin.fn_has_any_interface_privilege(text[],text)'::regprocedure, 'admin.fn_organization_deletion_impact(bigint)'::regprocedure);

create or replace function admin.fn_has_any_interface_privilege(p_interface_codes text[], p_privilege_code text default 'READ')
returns boolean language sql stable security definer set search_path = admin, pg_temp as $fn$
  select admin.fn_auth_account_usable(auth.uid()) and exists (
    select 1
    from admin.user_role ur
    join admin.fn_effective_interface_privileges(ur.auth_user_id, ur.organization_id) fp on true
    join admin.application_interface ai on ai.interface_id = fp.interface_id
    join admin.privilege pr on pr.privilege_id = fp.privilege_id
    where ur.auth_user_id = auth.uid() and ur.status = true
      and ai.interface_code = any(p_interface_codes)
      and pr.privilege_code = p_privilege_code
  );
$fn$;

do $impact$
declare v_old text; v_new text;
begin
  v_old := pg_get_functiondef('admin.fn_organization_deletion_impact(bigint)'::regprocedure);
  v_new := replace(v_old, 'descendant/app_user/employee', 'descendant/login/employee');
  if v_new = v_old then
    raise exception 'fn_organization_deletion_impact no longer contains the expected comment text; review it. Nothing was changed.';
  end if;
  execute v_new;
end $impact$;

-- ── 2b. policies that still call the numeric validators ──
-- user_role / user_organization INSERT and UPDATE checks validated the numeric user_id column; they now validate the Auth UUID column with the UUID overloads (same rules). The SELECT
-- policy on admin.app_user itself (the table is about to be quarantined) is dropped: with row security enabled and NO policy, no non-owner role can read the table at all.
insert into app_audit.legacy_object_archive (migration, kind, identity, definition)
select '20261007220000', 'policy_replaced', policyname || ' on ' || schemaname || '.' || tablename,
       format('alter policy %I on %I.%I with check (%s)', policyname, schemaname, tablename, with_check)
from pg_policies
where schemaname = 'admin' and (tablename, policyname) in (('user_role', 'user_role_insert'), ('user_role', 'user_role_update'), ('user_organization', 'user_organization_insert'), ('user_organization', 'user_organization_update'));

do $pol$
declare r record; v_new text;
begin
  for r in select schemaname, tablename, policyname, with_check from pg_policies
           where schemaname = 'admin' and (tablename, policyname) in (('user_role', 'user_role_insert'), ('user_role', 'user_role_update'), ('user_organization', 'user_organization_insert'), ('user_organization', 'user_organization_update')) loop
    v_new := replace(replace(r.with_check, 'fn_is_valid_user_role_assignment(user_id,', 'fn_is_valid_user_role_assignment(auth_user_id,'),
                     'fn_is_valid_user_organization(user_id,', 'fn_is_valid_user_organization(auth_user_id,');
    if v_new = r.with_check then
      raise exception 'Policy % on %.% no longer calls the numeric validator as expected; review it. Nothing was changed.', r.policyname, r.schemaname, r.tablename;
    end if;
    execute format('alter policy %I on %I.%I with check (%s)', r.policyname, r.schemaname, r.tablename, v_new);
  end loop;
end $pol$;

insert into app_audit.legacy_object_archive (migration, kind, identity, definition)
select '20261007220000', 'policy', policyname || ' on ' || schemaname || '.' || tablename,
       format('create policy %I on %I.%I as %s for %s to %s using (%s)%s', policyname, schemaname, tablename, permissive, cmd, array_to_string(roles, ', '), qual,
              case when with_check is not null then format(' with check (%s)', with_check) else '' end)
from pg_policies where schemaname = 'admin' and tablename = 'app_user' and policyname = 'app_user_select';
drop policy if exists app_user_select on admin.app_user;

-- ── 3. archive, then drop, the retired functions (one statement: they may call one another) ──
do $drop$
declare
  v_sigs text[] := array[
    'admin.fn_assert_identity_pair()',
    'admin.fn_assign_access(bigint[],bigint[],bigint)',
    'admin.fn_caller_user_id()',
    'admin.fn_can_reset_user_credentials(bigint)',
    'admin.fn_can_view_app_user(bigint,bigint,text[])',
    'admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])',
    'admin.fn_create_app_user_profile(uuid,bigint,text,text,text,text,bigint)',
    'admin.fn_create_login_profile(uuid,bigint,text,text,text,text,text,text,text,text)',
    'admin.fn_create_role_and_assign(bigint,bigint,text,text,text,jsonb,bigint[])',
    'admin.fn_effective_interface_privileges(bigint,bigint)',
    'admin.fn_impersonation_scope(bigint,bigint,bigint)',
    'admin.fn_is_active_app_user()',
    'admin.fn_is_valid_user_organization(bigint,bigint)',
    'admin.fn_is_valid_user_role_assignment(bigint,bigint,bigint,bigint,bigint,bigint)',
    'admin.fn_legacy_user_id_for(uuid)',
    'admin.fn_may_impersonate_in_org(bigint,bigint)',
    'admin.fn_onboard_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text,bigint[],uuid,text,text,text,text,text)',
    'admin.fn_provision_app_user_from_request(bigint)',
    'admin.fn_provision_app_user_from_request(bigint,uuid)',
    'admin.fn_provisioning_diagnostics(bigint)',
    'admin.fn_remove_access(bigint,bigint,bigint)',
    'admin.fn_set_organization_owner_designation(bigint,bigint,boolean)',
    'admin.fn_set_user_organization_membership_status(bigint,bigint,boolean)',
    'admin.fn_set_user_role_assignment_status(bigint,bigint,bigint,boolean)',
    'admin.fn_signup_register_user(uuid,text,text,text)',
    'admin.fn_start_impersonation_session(bigint,bigint,text)',
    'admin.fn_submit_user_creation_request(bigint,bigint,bigint,text,text,text,text,text,text,text,bigint,date,uuid)',
    'admin.fn_submit_user_creation_request_with_assignments(text,text,text,text,text,text,text,bigint,date,jsonb)',
    'admin.fn_sync_employee_auth_user_id()',
    'admin.fn_user_holds_admin_role(bigint)',
    'admin.fn_validate_primary_organization_consistency()',
    'mfin.fn_mfin_is_active_app_user()',
    'wfo.fn_backfill_organization_administrators(boolean)',
    'wfo.fn_create_employee_record(bigint,uuid,bigint,jsonb)',
    'wfo.fn_eligible_app_users_for_employee(text)',
    'wfo.fn_eligible_logins_for_employee(text)',
    'wfo.fn_link_employee_login(uuid,bigint)'
  ];
  v_sig text; v_oid oid; v_drop text[] := '{}';
begin
  foreach v_sig in array v_sigs loop
    v_oid := to_regprocedure(v_sig);
    if v_oid is null then continue; end if;
    insert into app_audit.legacy_object_archive (migration, kind, identity, definition, acl)
    select '20261007220000', 'function', v_oid::regprocedure::text, pg_get_functiondef(v_oid),
           (select coalesce(jsonb_agg(jsonb_build_object('grantee', case when a.grantee = 0 then 'public' else a.grantee::regrole::text end, 'privilege', a.privilege_type)), '[]'::jsonb)
              from pg_proc p, aclexplode(p.proacl) a where p.oid = v_oid);
    v_drop := v_drop || v_oid::regprocedure::text;
  end loop;
  if array_length(v_drop, 1) is not null then
    execute 'drop function ' || array_to_string(v_drop, ', ');
  end if;
end $drop$;

-- ── post-check: no runtime function of the three product schemas names the legacy table or its helpers (comments excluded) ──
do $post$
declare v_left text;
begin
  select string_agg(distinct p.oid::regprocedure::text, ', ') into v_left
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname in ('admin', 'wfo', 'mfin', 'public', 'app_audit')
    and regexp_replace(regexp_replace(p.prosrc, '--[^\n]*', '', 'g'), '/\*.*?\*/', '', 'g')
        ~ '(admin\.|\y)app_user\y|fn_caller_user_id|fn_legacy_user_id_for|fn_is_active_app_user|app_user_id';
  if v_left is not null then
    raise exception 'Functions still reference the legacy app_user table or its helpers: %. Nothing was changed.', v_left;
  end if;
end $post$;

commit;
notify pgrst, 'reload schema';
