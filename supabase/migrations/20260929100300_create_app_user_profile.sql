-- Druthion One -- the transactional half of App User creation.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- "New App User" fails on every submit, and has three defects stacked on one code path.
--
-- 1. THE CRASH. src/features/app-users/components/AppUserForm.tsx builds its insert payload as
--    email / first_name / last_name / display_name / status (+ organization_id for an
--    administrator) and posts it straight to admin.app_user through a raw PostgREST insert.
--    admin.app_user.user_code is NOT NULL with no DEFAULT, and NOTHING generates it -- no
--    trigger on the table (the only one is the deferred primary-organization validator), and no
--    function in this database mentions the column at all. Every submit therefore fails with
--    23502 null value in column "user_code". RLS was never the problem: app_user_insert's
--    fn_can_manage_user_organization check passes for Platform Root.
--
-- 2. NO LOGIN IDENTITY. The insert never sets auth_user_id, so even a row that saved could not
--    sign in.
--
-- 3. NO MEMBERSHIP AND NO ROLE. Nothing writes admin.user_organization on the create path --
--    the only writer anywhere in src/ is on the EDIT path -- and nothing calls fn_assign_access.
--    The result is a profile with no organization membership and no access.
--
-- ============================================================================
-- THE TWO-LAYER SHAPE, AND WHY POSTGRES OWNS ONLY THE SECOND LAYER
-- ============================================================================
-- A Supabase Auth identity cannot be created from inside Postgres. supabase/functions/create-app-user
-- is LAYER 1: it holds the service-role key, calls auth.admin.createUser, and stops there if Auth
-- fails -- no database row is written, and the real Auth error is surfaced rather than a generic
-- one. This function is LAYER 2: one transaction, called by that Edge Function immediately after
-- Auth succeeds, taking the real auth.users.id it just minted.
--
-- ⚠️ p_auth_user_id IS THE USER BEING CREATED. THE ACTOR IS auth.uid(). They are different
--    people and this function never conflates them. Every authorization decision below derives
--    the acting user from the session through admin.fn_caller_user_id() -- which is why the Edge
--    Function must invoke this with the CALLER'S JWT, not with the service-role key. Calling it
--    service-role would leave auth.uid() null and this function would refuse, by design: an
--    unauthenticated caller must not be able to name its own authorizing identity.
--
-- ⚠️ ATOMIC BY BEING ONE FUNCTION. app_user, user_organization and the fn_assign_access grants
--    either all commit or none do. A partial failure that left an app_user with no membership is
--    precisely the state the current code path produces on purpose.
--
-- Schema: admin. Reversible:
--   supabase/rollbacks/20260929100300_create_app_user_profile_rollback.sql

begin;

set local check_function_bodies = off;

-- ============================================================================
-- PART 0 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regprocedure('admin.fn_caller_user_id()') is null then
    raise exception 'admin.fn_caller_user_id() does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_can_manage_user_organization(bigint, text)') is null then
    raise exception 'admin.fn_can_manage_user_organization(bigint, text) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_assign_access(bigint[], bigint[], bigint)') is null then
    raise exception 'admin.fn_assign_access(bigint[], bigint[], bigint) does not exist. Nothing was changed.';
  end if;
  -- The generated-code format below assumes user_id is an identity column with a sequence.
  if pg_get_serial_sequence('admin.app_user', 'user_id') is null then
    raise exception 'admin.app_user.user_id has no sequence -- user_code cannot be derived. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 1 -- The RPC.
-- ============================================================================
create or replace function admin.fn_create_app_user_profile(
  p_auth_user_id    uuid,
  p_organization_id bigint,
  p_email           text,
  p_display_name    text,
  p_first_name      text default null,
  p_last_name       text default null,
  p_role_id         bigint default null
)
returns jsonb
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_actor_id   bigint;
  v_new_id     bigint;
  v_user_code  text;
  v_email      text := lower(btrim(p_email));
  v_assigned   jsonb := '{}'::jsonb;
begin
  -- ══ 1. THE ACTOR, FROM THE SESSION -- NEVER FROM AN ARGUMENT ═════════════
  v_actor_id := admin.fn_caller_user_id();
  if v_actor_id is null then
    raise exception 'No active app user found for the current session. This routine must be called with the acting administrator''s token, not a service key.';
  end if;

  -- ══ 2. ARGUMENTS ═════════════════════════════════════════════════════════
  if p_auth_user_id is null then
    raise exception 'A login identity is required. The Auth user must be created before this routine is called.';
  end if;
  if p_organization_id is null then
    raise exception 'An organization is required.';
  end if;
  if v_email is null or v_email = '' then
    raise exception 'An email address is required.';
  end if;
  if p_display_name is null or btrim(p_display_name) = '' then
    raise exception 'A display name is required.';
  end if;

  -- ══ 3. AUTHORIZE THE ACTOR IN THE TARGET ORGANIZATION ════════════════════
  -- The same oracle admin.app_user's own RLS insert policy uses, checked here so the refusal is
  -- a sentence rather than an opaque row-level-security violation.
  if not admin.fn_can_manage_user_organization(p_organization_id, 'CREATE') then
    raise exception 'You are not authorized to create app users in that organization.';
  end if;

  -- ══ 4. REFUSE A DUPLICATE BEFORE WRITING ANYTHING ════════════════════════
  -- ⚠️ LAYER 1 HAS ALREADY CREATED AN AUTH USER BY THIS POINT. Saying "that email is already in
  --    use" clearly here is what lets the Edge Function report the real outcome instead of
  --    leaving the caller to interpret a constraint violation.
  if exists (select 1 from admin.app_user where lower(email) = v_email) then
    raise exception 'An app user with the email % already exists.', v_email;
  end if;
  if exists (select 1 from admin.app_user where auth_user_id = p_auth_user_id) then
    raise exception 'That login identity is already linked to an app user.';
  end if;

  -- ══ 5. THE PROFILE ═══════════════════════════════════════════════════════
  -- ⚠️ user_code IS GENERATED HERE BECAUSE NOTHING ELSE GENERATES IT. Taking the sequence value
  --    first lets the code be derived from the id that is about to be used, in the USR000001
  --    format the existing seeded row already carries. user_id is an identity column declared
  --    BY DEFAULT, so supplying it explicitly is permitted.
  v_new_id := nextval(pg_get_serial_sequence('admin.app_user', 'user_id'));
  v_user_code := 'USR' || lpad(v_new_id::text, 6, '0');

  insert into admin.app_user (
    user_id, user_code, auth_user_id, organization_id,
    email, display_name, first_name, last_name,
    status, account_state, created_by_user_id, activated_at
  )
  values (
    v_new_id, v_user_code, p_auth_user_id, p_organization_id,
    v_email, btrim(p_display_name), nullif(btrim(coalesce(p_first_name, '')), ''), nullif(btrim(coalesce(p_last_name, '')), ''),
    true, 'ACTIVE', v_actor_id, now()
  );

  -- ══ 6. MEMBERSHIP ════════════════════════════════════════════════════════
  -- ⚠️ REQUIRED BEFORE fn_assign_access WILL DO ANYTHING. That routine refuses an ordinary role
  --    for a user who is not an active member of the organization -- so a create path that
  --    skipped this could never assign a role, which is exactly today's behaviour.
  insert into admin.user_organization (user_id, organization_id, status, is_primary)
  values (v_new_id, p_organization_id, true, true);

  -- ══ 7. THE ROLE, THROUGH THE EXISTING ROUTINE ════════════════════════════
  -- Optional: a profile may legitimately be created before access is decided. When a role IS
  -- given, fn_assign_access owns every rule about what may be assigned and materializes the
  -- user_role interface rows -- none of which is reimplemented here.
  if p_role_id is not null then
    v_assigned := admin.fn_assign_access(array[v_new_id], array[p_organization_id], p_role_id);
  end if;

  return jsonb_build_object(
    'user_id',         v_new_id,
    'user_code',       v_user_code,
    'email',           v_email,
    'organization_id', p_organization_id,
    'role_id',         p_role_id,
    'access',          v_assigned
  );
end;
$function$;

revoke all on function admin.fn_create_app_user_profile(uuid, bigint, text, text, text, text, bigint) from public;
grant execute on function admin.fn_create_app_user_profile(uuid, bigint, text, text, text, text, bigint) to authenticated;

-- ============================================================================
-- PART 2 -- Closing assertions.
-- ============================================================================
do $$
declare
  v_sig constant text := 'admin.fn_create_app_user_profile(uuid, bigint, text, text, text, text, bigint)';
begin
  if to_regprocedure(v_sig) is null then
    raise exception 'POST-CONDITION FAILED: fn_create_app_user_profile was not created.';
  end if;
  if not has_function_privilege('authenticated', v_sig, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated cannot execute it.';
  end if;
  if has_function_privilege('anon', v_sig, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: anon can execute it -- it must not.';
  end if;
  raise notice 'admin.fn_create_app_user_profile created.';
end $$;

commit;

notify pgrst, 'reload schema';
