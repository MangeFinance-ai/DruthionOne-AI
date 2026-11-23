-- Druthion One -- pin admin.fn_record_login_event to its canonical definition.
-- Forward-only. Rollback: supabase/rollbacks/20260924100000_record_login_event_canonical_rollback.sql
-- Requires: 20260916140000_user_login_session_activity.sql, 20260916160000_dts_core_mfin_identity_and_views.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Two migrations define fn_record_login_event(text, bigint, bigint), and the two
-- bodies are NOT the same:
--
--   20260916140000_user_login_session_activity.sql   writes user_login_session only
--   20260916160000_dts_core_mfin_identity_and_views  writes user_login_session AND
--                                                    stamps app_user.last_login_at
--
-- ⚠️ THE EARLIER ONE IS NOT A BUG. `app_user.last_login_at` is added by 160000
--    (PART 2, `add column if not exists last_login_at timestamptz`). At the
--    moment 140000 runs the column does not exist, so its body could not have
--    referenced it. The divergence is a sequencing artifact, and a clean run
--    from an empty database ends with the 160000 body installed, which is
--    correct.
--
-- ⚠️ WHAT IS A HAZARD is re-running 140000 ON ITS OWN after 160000 has been
--    applied -- re-pasting one file while reconciling environments, or a
--    rollback-and-reapply of just that migration. Both signatures are identical,
--    so `create or replace` genuinely replaces rather than overloading, and the
--    database silently goes back to not stamping last_login_at. The column still
--    exists, every call still succeeds, nothing raises. The only symptom is that
--    app_user.last_login_at stops moving, which nobody notices until someone
--    reports on it.
--
--    (The 160000 ROLLBACK is not a hazard: it deliberately restores the
--    pre-160000 function bodies BEFORE it drops last_login_at, so that path
--    leaves the database consistent. Verified in
--    supabase/rollbacks/20260916160000_dts_core_mfin_identity_and_views_rollback.sql.)
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight -- refuses unless user_login_session, app_user.last_login_at
--           and fn_caller_user_id() are all present, so this can never install a
--           body that references a column the database does not have.
--   PART 2  Re-states the canonical definition, byte-for-byte the 160000 body.
--   PART 3  Closing assertion -- proves the installed body stamps last_login_at.
--
-- Because it carries the LATEST timestamp in supabase/migrations, applying the
-- repository in filename order always ends here, whatever happened earlier.
--
-- Schema: admin. Idempotent. Transactional. Read
-- supabase/probes/record_login_event_canonical_verify.sql to see which body a
-- database currently holds WITHOUT changing anything.

begin;

-- ============================================================================
-- PART 1 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regclass('app_audit.user_login_session') is null then
    raise exception 'app_audit.user_login_session does not exist. Apply 20260916140000_user_login_session_activity.sql first. Nothing was changed.';
  end if;

  if not exists (
    select 1 from information_schema.columns
    where table_schema = 'admin' and table_name = 'app_user' and column_name = 'last_login_at'
  ) then
    raise exception 'admin.app_user.last_login_at does not exist. Apply 20260916160000_dts_core_mfin_identity_and_views.sql first. Nothing was changed.';
  end if;

  if not exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'admin' and p.proname = 'fn_caller_user_id'
  ) then
    raise exception 'admin.fn_caller_user_id() does not exist. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 2 -- The canonical definition.
-- ============================================================================
-- ⚠️ COPIED VERBATIM from 20260916160000_dts_core_mfin_identity_and_views.sql.
--    It is not an improvement on that body and must not become one: the point of
--    this file is that the two agree. If the behaviour ever needs to change,
--    change it here in a NEW migration, not by editing either applied file.
create or replace function admin.fn_record_login_event(
  p_session_id text,
  p_organization_id bigint,
  p_application_id bigint
)
returns app_audit.user_login_session
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_caller_user_id bigint;
  v_headers json;
  v_row app_audit.user_login_session;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  v_caller_user_id := admin.fn_caller_user_id();
  if v_caller_user_id is null then raise exception 'No active app user found for the caller.'; end if;
  if coalesce(btrim(p_session_id), '') = '' then raise exception 'A session id is required.'; end if;

  begin
    v_headers := current_setting('request.headers', true)::json;
  exception when others then
    v_headers := null;
  end;

  insert into app_audit.user_login_session (
    app_user_id, organization_id, application_id, session_id, login_at, last_activity_at,
    ip_address, user_agent, event_type
  ) values (
    v_caller_user_id, p_organization_id, p_application_id, p_session_id, now(), now(),
    nullif(split_part(coalesce(v_headers->>'x-forwarded-for', ''), ',', 1), ''),
    nullif(v_headers->>'user-agent', ''), 'LOGIN'
  )
  on conflict (session_id) do update
  set organization_id = excluded.organization_id, application_id = excluded.application_id,
      last_activity_at = now()
  returning * into v_row;

  update admin.app_user set last_login_at = now() where user_id = v_caller_user_id;

  return v_row;
end;
$$;

revoke all on function admin.fn_record_login_event(text, bigint, bigint) from public, anon;
grant execute on function admin.fn_record_login_event(text, bigint, bigint) to authenticated;

-- ============================================================================
-- PART 3 -- Closing assertion.
-- ============================================================================
-- ⚠️ Asserts the INSTALLED body, read back from the catalogue -- not the text
--    above. A migration that only checked its own source would pass while
--    something later in the same transaction replaced the function.
-- ⚠️ RESOLVED WITH to_regprocedure, not by string-matching
--    pg_get_function_identity_arguments. That function returns argument NAMES as
--    well as types ('p_session_id text, p_organization_id bigint, ...'), so
--    comparing it to 'text, bigint, bigint' matches nothing and this assertion
--    would fail on every database. Caught on a scratch PostgreSQL 16 before this
--    file went anywhere near a real one.
do $$
declare
  v_oid oid := to_regprocedure('admin.fn_record_login_event(text, bigint, bigint)');
  v_def text;
begin
  if v_oid is not null then v_def := pg_get_functiondef(v_oid); end if;

  if v_def is null then
    raise exception 'fn_record_login_event(text, bigint, bigint) is not installed after this migration.';
  end if;
  if position('last_login_at' in v_def) = 0 then
    raise exception 'fn_record_login_event is installed but does not stamp app_user.last_login_at. Nothing was changed.';
  end if;

  raise notice 'fn_record_login_event is canonical: it stamps app_user.last_login_at.';
end $$;

commit;
