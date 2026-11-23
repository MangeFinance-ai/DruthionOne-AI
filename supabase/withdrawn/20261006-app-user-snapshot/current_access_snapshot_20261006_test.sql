-- Druthion One -- behaviour suite for migration 20261006100000 (admin.fn_current_access_snapshot).
--
-- ⚠️ NOT YET EXECUTED AS A WHOLE. The migration is unapplied; its tree query was validated live as a bare read-only SELECT for two
--    accounts, and the file is only syntax-checked (pglast). Run it on a scratch copy AFTER the migration, never on production:
--      psql "$REH_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/current_access_snapshot_20261006_test.sql
--    It reads existing rows only, writes nothing, and ends in ROLLBACK.
--
-- HOW A SESSION IS SIMULATED (and what that does NOT prove). pg_temp.as_user() sets request.jwt.claims (sub, role) and `role authenticated`,
-- so auth.uid() and the authenticated grants are real. It does NOT run PostgREST's pre-request hook (admin.fn_pre_request_guard) or the
-- 8 s authenticator timeout: those only fire inside an HTTP request. The exact production exception is therefore NOT reproduced here.

begin;
create temporary table _t (name text, passed boolean, detail text) on commit drop;
create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void language sql as $$ insert into _t values (p_name, coalesce(p_passed,false), p_detail) $$;

create function pg_temp.as_user(p_uid uuid) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated')::text, true);
  set local role authenticated;
end $$;

-- ── 1. ACL ──────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
select pg_temp.chk('1.1 authenticated may execute the snapshot', has_function_privilege('authenticated','admin.fn_current_access_snapshot(bigint)','execute'));
select pg_temp.chk('1.2 anon may NOT', not has_function_privilege('anon','admin.fn_current_access_snapshot(bigint)','execute'));
select pg_temp.chk('1.3 the UUID evaluator stays internal', not has_function_privilege('authenticated','admin.fn_effective_interface_privileges(uuid,bigint)','execute'));
select pg_temp.chk('1.4 the snapshot takes no user parameter', (select pronargs from pg_proc where oid='admin.fn_current_access_snapshot(bigint)'::regprocedure) = 1
  and (select proargtypes::text from pg_proc where oid='admin.fn_current_access_snapshot(bigint)'::regprocedure) = (select oid::text from pg_type where typname='int8'));

-- ── 2. FAILS CLOSED ─────────────────────────────────────────────────────────────────────────────────────────────────────────────
do $$ declare v_hint text; begin
  perform set_config('request.jwt.claims','{}',true); set local role authenticated;
  begin perform admin.fn_current_access_snapshot(null); exception when others then get stacked diagnostics v_hint = pg_exception_hint; end;
  reset role;
  perform pg_temp.chk('2.1 no session raises access_snapshot:no_session', v_hint = 'access_snapshot:no_session', coalesce(v_hint,'(no error)'));
end $$;

-- ── 3. A CONFIRMED SYSTEM ADMINISTRATOR (no employee row required) ────────────────────────────────────────────────────────────────
do $$ declare v_admin uuid; v_snap jsonb; v_has_employee boolean; begin
  select ur.auth_user_id into v_admin from admin.user_role ur join admin.role r on r.role_id=ur.role_id and r.role_code='ADMIN' and r.organization_id is null
   where ur.status and ur.auth_user_id is not null limit 1;
  select exists (select 1 from wfo.wfo_employee e where e.auth_user_id = v_admin) into v_has_employee;
  perform pg_temp.as_user(v_admin); v_snap := admin.fn_current_access_snapshot(null); reset role;
  perform pg_temp.chk('3.1 administrator resolves as System Administrator', (v_snap->'identity'->>'is_system_administrator')::boolean);
  perform pg_temp.chk('3.2 ...with access, whether or not an employee row exists', (v_snap->>'has_access_anywhere')::boolean, 'has_employee=' || v_has_employee);
  perform pg_temp.chk('3.3 ADMIN is reported as a role code on the applications it spans', v_snap::text like '%"ADMIN"%');
end $$;

-- ── 4. A NON-ADMINISTRATOR: the snapshot equals the evaluator, and a foreign organization is refused ──────────────────────────────
do $$ declare v_uid uuid; v_org bigint; v_snap jsonb; v_expected int; v_got int; v_hint text; v_foreign bigint; begin
  select ur.auth_user_id, ur.organization_id into v_uid, v_org from admin.user_role ur
   where ur.status and ur.auth_user_id is not null and not admin.fn_user_holds_admin_role(ur.auth_user_id) limit 1;
  select count(distinct interface_id) into v_expected from admin.fn_effective_interface_privileges(v_uid, v_org);
  perform pg_temp.as_user(v_uid); v_snap := admin.fn_current_access_snapshot(v_org);
  select count(*) into v_got from jsonb_array_elements(v_snap->'applications') a, jsonb_array_elements(a->'modules') m, jsonb_array_elements(m->'interfaces') i;
  perform pg_temp.chk('4.1 interface count equals the UUID evaluator''s', v_got = v_expected, v_got || ' vs ' || v_expected);
  perform pg_temp.chk('4.2 the caller is not an administrator', not (v_snap->'identity'->>'is_system_administrator')::boolean);
  select o.organization_id into v_foreign from admin.organization o where o.status
    and o.organization_id not in (select (e->>'organization_id')::bigint from jsonb_array_elements(v_snap->'organizations') e) limit 1;
  if v_foreign is not null then
    begin perform admin.fn_current_access_snapshot(v_foreign); exception when others then get stacked diagnostics v_hint = pg_exception_hint; end;
    perform pg_temp.chk('4.3 a foreign organization raises organization_not_permitted', v_hint = 'access_snapshot:organization_not_permitted', coalesce(v_hint,'(no error)'));
  end if;
  reset role;
end $$;

-- ── 5. PERFORMANCE: the snapshot must not repeat the per-row policy cost of the direct reads it replaces ─────────────────────────────
do $$ declare v_uid uuid; v_t timestamptz; v_ms numeric; begin
  select ur.auth_user_id into v_uid from admin.user_role ur where ur.status and ur.auth_user_id is not null and not admin.fn_user_holds_admin_role(ur.auth_user_id) limit 1;
  perform pg_temp.as_user(v_uid); v_t := clock_timestamp(); perform admin.fn_current_access_snapshot(null);
  v_ms := extract(epoch from clock_timestamp() - v_t) * 1000; reset role;
  perform pg_temp.chk('5.1 snapshot for a non-administrator completes well inside the 8 s authenticated timeout', v_ms < 2000, round(v_ms) || ' ms');
end $$;

select name, case when passed then 'PASS' else 'FAIL' end result, detail from _t order by name;
do $$ begin if exists (select 1 from _t where not passed) then raise exception 'snapshot suite: % check(s) failed', (select count(*) from _t where not passed); end if; end $$;
rollback;
