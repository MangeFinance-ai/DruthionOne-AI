-- Druthion One -- admin.fn_impersonation_audit_for_session: STUB -- full implementation deferred.
-- The Impersonation screen calls admin.fn_impersonation_audit_for_session(p_session_id uuid) (src/features/impersonation/services/impersonation.service.ts) and expects ONE audit row for a session.
-- No definition exists in the repo. Until the real one (SECURITY DEFINER over app_audit.impersonation_audit, authorized like fn_start_impersonation_session) is written, this returns an EMPTY
-- result with the columns the frontend types expect, so the screen shows "no audit row" instead of failing with a PostgREST 404. It reads nothing and exposes nothing.
begin;
do $pre$ begin
  if to_regprocedure('admin.fn_impersonation_audit_for_session(uuid)') is not null then raise exception 'PRECONDITION: admin.fn_impersonation_audit_for_session(uuid) already exists. Nothing was changed.'; end if;
end $pre$;

create function admin.fn_impersonation_audit_for_session(p_session_id uuid)
returns table (impersonation_audit_id bigint, session_id uuid, initiator_auth_user_id uuid, target_auth_user_id uuid, organization_id bigint, reason text, effective_scope jsonb, start_time timestamptz, end_time timestamptz, outcome text)
language sql stable security definer set search_path = admin, pg_temp
as $$ select null::bigint, null::uuid, null::uuid, null::uuid, null::bigint, null::text, null::jsonb, null::timestamptz, null::timestamptz, null::text where false /* stub -- full implementation deferred */ $$;
revoke all on function admin.fn_impersonation_audit_for_session(uuid) from public, anon;
grant execute on function admin.fn_impersonation_audit_for_session(uuid) to authenticated;
comment on function admin.fn_impersonation_audit_for_session(uuid) is 'STUB -- full implementation deferred. Always returns no rows.';

do $post$ begin
  if not has_function_privilege('authenticated', 'admin.fn_impersonation_audit_for_session(uuid)', 'execute') or has_function_privilege('anon', 'admin.fn_impersonation_audit_for_session(uuid)', 'execute') then raise exception 'POSTCHECK: ACL wrong. Rolling back.'; end if;
end $post$;
notify pgrst, 'reload schema';
commit;
