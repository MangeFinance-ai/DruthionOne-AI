-- Druthion One -- user login/session activity tracking (DTS Core / MFIN access-hierarchy spec,
-- section 10).
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Nothing in `admin` currently records who signed in, to which organization/application,
-- or for how long -- `access_change_audit` and `password_admin_audit` audit GRANT and PASSWORD
-- changes, not sessions. This adds exactly the fields section 10 lists, no more: no attempt is
-- made to capture a physical MAC address (browsers do not safely expose one -- the spec says so
-- explicitly), and this migration does not add a UI screen for it -- read-only reporting on this
-- table is a follow-up, not bundled here.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight.
--   PART 2  Creates user_login_session with app_user_id, organization_id, application_id,
--           login_at, logout_at, last_activity_at, session_id, ip_address, user_agent, event_type.
--   PART 3  Indexes.
--   PART 4  RLS: a user may read their own rows; a confirmed administrator may read every row.
--           No direct INSERT/UPDATE/DELETE policy -- every write goes through PART 5's functions,
--           the same discipline user_creation_request already uses.
--   PART 5  fn_record_login_event / fn_record_logout_event / fn_record_activity_ping --
--           SECURITY DEFINER, caller-scoped to their own auth.uid(). ip_address and user_agent
--           are read from the PostgREST request headers (current_setting('request.headers',
--           true)), the standard way a Supabase RPC observes them -- there is no other server
--           layer in this application to capture them from.
--   PART 6  Closing assertions.
--
-- Schema: admin. Idempotent. Transactional. Reversible:
--   supabase/rollbacks/20260916140000_user_login_session_activity_rollback.sql

begin;

-- ============================================================================
-- PART 1 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regclass('admin.app_user') is null then raise exception 'admin.app_user does not exist. Nothing was changed.'; end if;
  if to_regclass('admin.organization') is null then raise exception 'admin.organization does not exist. Nothing was changed.'; end if;
  if to_regclass('admin.application') is null then raise exception 'admin.application does not exist. Nothing was changed.'; end if;
  if to_regprocedure('admin.fn_caller_user_id()') is null then raise exception 'fn_caller_user_id() does not exist. Nothing was changed.'; end if;
  if to_regprocedure('admin.fn_is_confirmed_administrator()') is null then raise exception 'fn_is_confirmed_administrator() does not exist. Nothing was changed.'; end if;
end $$;

-- ============================================================================
-- PART 2 -- Table.
-- ============================================================================
create table if not exists app_audit.user_login_session (
  user_login_session_id bigint generated always as identity primary key,
  app_user_id       bigint not null references admin.app_user (user_id),
  organization_id   bigint references admin.organization (organization_id),
  application_id    bigint references admin.application (application_id),
  session_id        text not null,
  login_at          timestamptz not null default now(),
  logout_at         timestamptz,
  last_activity_at  timestamptz not null default now(),
  ip_address        text,
  user_agent        text,
  event_type        text not null default 'LOGIN',
  created_at        timestamptz not null default now(),

  constraint chk_user_login_session_event_type check (event_type in ('LOGIN', 'LOGOUT', 'ACTIVITY', 'SWITCH_ORGANIZATION', 'SWITCH_APPLICATION')),
  constraint chk_user_login_session_logout_after_login check (logout_at is null or logout_at >= login_at)
);

comment on table app_audit.user_login_session is
  'One row per sign-in; updated in place for logout/activity/switch events on the same session_id. Never hard-deleted. Written only through fn_record_login_event / fn_record_logout_event / fn_record_activity_ping -- see PART 4''s RLS, which grants no direct write.';

-- ============================================================================
-- PART 3 -- Indexes.
-- ============================================================================
create index if not exists idx_user_login_session_app_user on app_audit.user_login_session (app_user_id);
create index if not exists idx_user_login_session_organization on app_audit.user_login_session (organization_id);
create unique index if not exists uq_user_login_session_session_id on app_audit.user_login_session (session_id);

-- ============================================================================
-- PART 4 -- RLS: SELECT only. Every write goes through PART 5's functions.
-- ============================================================================
alter table app_audit.user_login_session enable row level security;

grant select on app_audit.user_login_session to authenticated;

drop policy if exists user_login_session_select on app_audit.user_login_session;
create policy user_login_session_select on app_audit.user_login_session for select to authenticated
  using (
    admin.fn_is_confirmed_administrator()
    or app_user_id = admin.fn_caller_user_id()
  );

-- ============================================================================
-- PART 5 -- Write functions. Each resolves the caller's own app_user_id server-side; none accept
-- one as a parameter, so a caller can never record activity for anyone but themselves.
-- ============================================================================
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

  return v_row;
end;
$$;

revoke all on function admin.fn_record_login_event(text, bigint, bigint) from public;
grant execute on function admin.fn_record_login_event(text, bigint, bigint) to authenticated;

create or replace function admin.fn_record_logout_event(p_session_id text)
returns void
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_caller_user_id bigint;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  v_caller_user_id := admin.fn_caller_user_id();
  if v_caller_user_id is null then raise exception 'No active app user found for the caller.'; end if;

  update app_audit.user_login_session
  set logout_at = now(), last_activity_at = now(), event_type = 'LOGOUT'
  where session_id = p_session_id and app_user_id = v_caller_user_id and logout_at is null;
end;
$$;

revoke all on function admin.fn_record_logout_event(text) from public;
grant execute on function admin.fn_record_logout_event(text) to authenticated;

-- Lightweight heartbeat -- also used to record a Switch Entity / Switch Application event on the
-- same session row, rather than opening a second one, so one session_id stays one continuous row.
create or replace function admin.fn_record_activity_ping(
  p_session_id text,
  p_organization_id bigint,
  p_application_id bigint
)
returns void
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_caller_user_id bigint;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  v_caller_user_id := admin.fn_caller_user_id();
  if v_caller_user_id is null then raise exception 'No active app user found for the caller.'; end if;

  update app_audit.user_login_session
  set last_activity_at = now(),
      organization_id = coalesce(p_organization_id, organization_id),
      application_id = coalesce(p_application_id, application_id),
      event_type = case when p_organization_id is distinct from organization_id then 'SWITCH_ORGANIZATION'
                        when p_application_id is distinct from application_id then 'SWITCH_APPLICATION'
                        else 'ACTIVITY' end
  where session_id = p_session_id and app_user_id = v_caller_user_id and logout_at is null;
end;
$$;

revoke all on function admin.fn_record_activity_ping(text, bigint, bigint) from public;
grant execute on function admin.fn_record_activity_ping(text, bigint, bigint) to authenticated;

-- ============================================================================
-- PART 6 -- Closing assertions.
-- ============================================================================
do $$
begin
  if to_regclass('app_audit.user_login_session') is null then
    raise exception 'FAIL: app_audit.user_login_session was not created.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_record_login_event(text, bigint, bigint)', 'EXECUTE') then
    raise exception 'FAIL: authenticated cannot execute fn_record_login_event.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_record_logout_event(text)', 'EXECUTE') then
    raise exception 'FAIL: authenticated cannot execute fn_record_logout_event.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_record_activity_ping(text, bigint, bigint)', 'EXECUTE') then
    raise exception 'FAIL: authenticated cannot execute fn_record_activity_ping.';
  end if;
  raise notice 'user_login_session ready: login/logout/activity functions granted, RLS is SELECT-only (own rows, or a confirmed administrator).';
end $$;

commit;

notify pgrst, 'reload schema';
