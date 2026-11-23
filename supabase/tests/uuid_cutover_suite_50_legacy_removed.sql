-- Druthion One -- UUID cutover suite, part 50: the legacy numeric identity is GONE (migrations 20261007220000 .. 20261007230000, and the optional final drop).
-- Runs on the LOCAL scratch database. Read-only (sessions are simulated inside a transaction that ROLLS BACK). Passes whether admin.app_user is quarantined or physically dropped.
begin;
create temporary table _t (name text, passed boolean, detail text) on commit drop;
create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void language sql as $$ insert into _t values (p_name, coalesce(p_passed,false), p_detail) $$;

do $$
declare
  v text; v_n bigint; v_x jsonb; v_t timestamptz; v_ms numeric; v_max numeric := 0; v_calls int := 0; v_hint text; v_guarded int := 0; r record;
  v_legacy_table text := (select string_agg(c.oid::regclass::text, ', ') from pg_class c where c.relname = 'app_user' and c.relnamespace = 'admin'::regnamespace);
begin
  perform pg_temp.chk('50.1 no table named admin.app_user exists', v_legacy_table is null, coalesce(v_legacy_table, ''));

  select string_agg(distinct p.oid::regprocedure::text, ', ') into v from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname in ('admin', 'wfo', 'mfin', 'public', 'app_audit')
     and regexp_replace(regexp_replace(p.prosrc, '--[^\n]*', '', 'g'), '/\*.*?\*/', '', 'g') ~ '\yapp_user(_quarantine_20261007)?\y|fn_caller_user_id|fn_legacy_user_id_for|fn_is_active_app_user|app_user_id';
  perform pg_temp.chk('50.2 no function names the legacy table, its quarantine name or its helpers (comments excluded)', v is null, coalesce(v, ''));

  select string_agg(schemaname || '.' || tablename || ' ' || policyname, ', ') into v from pg_policies where coalesce(qual, '') || coalesce(with_check, '') ~ '\yapp_user(_quarantine_20261007)?\y|fn_caller_user_id|fn_legacy_user_id_for';
  perform pg_temp.chk('50.3 no policy references the legacy table or helpers', v is null, coalesce(v, ''));

  select string_agg(schemaname || '.' || viewname, ', ') into v from pg_views where schemaname in ('admin', 'wfo', 'mfin', 'public', 'app_audit') and definition ~ '\yapp_user(_quarantine_20261007)?\y';
  perform pg_temp.chk('50.4 no view references the legacy table', v is null, coalesce(v, ''));

  select string_agg(c.conrelid::regclass::text || '.' || c.conname, ', ') into v from pg_constraint c where c.contype = 'f' and c.confrelid::regclass::text ~ 'app_user' and c.conrelid::regclass::text !~ 'app_user';
  perform pg_temp.chk('50.5 no foreign key anywhere points at the legacy table', v is null, coalesce(v, ''));

  select string_agg(table_schema || '.' || table_name || '.' || column_name, ', ') into v from information_schema.columns
   where table_schema in ('admin', 'wfo', 'mfin', 'app_audit', 'public') and table_name !~ 'app_user' and table_name not like 'legacy\_%'
     and (column_name in ('user_id', 'app_user_id') or column_name ~ '(_by|_by_user_id|actor_user_id|target_user_id|requested_by|approved_by|manager_user_id)$') and data_type in ('bigint', 'integer');
  perform pg_temp.chk('50.6 no numeric user / actor column remains on any platform table', v is null, coalesce(v, ''));

  perform pg_temp.chk('50.7 wfo_employee has no duplicate Auth FK (id) and no app_user_id', not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee' and column_name in ('id', 'app_user_id')));

  perform pg_temp.chk('50.8 one-current-employee-per-login is enforced on the Auth UUID',
    exists (select 1 from pg_indexes where schemaname = 'wfo' and indexname = 'wfo_employee_one_current_per_org_auth_user'));

  select count(*) into v_n from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname in ('admin', 'wfo', 'mfin') and p.pronargs > 0 and pg_get_function_arguments(p.oid) ~* '(p_user_id|p_user_ids|p_target_user_id|p_app_user_id|p_manager_user_id|p_requested_by_user_id)\s+(bigint|integer)';
  perform pg_temp.chk('50.9 no function accepts a numeric user id', v_n = 0, v_n::text);

  select count(*) into v_n from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname in ('admin', 'wfo', 'mfin') and p.proname = 'fn_effective_interface_privileges';
  perform pg_temp.chk('50.10 exactly one effective-privilege evaluator remains (UUID) and clients cannot execute it', v_n = 1
    and not has_function_privilege('authenticated', 'admin.fn_effective_interface_privileges(uuid,bigint)', 'execute'));

  -- every login identity that holds a role or membership resolves through the new path, quickly
  for r in select distinct x.auth_user_id from (select auth_user_id from admin.user_role where status union select auth_user_id from admin.user_organization where status) x join auth.users u on u.id = x.auth_user_id and u.deleted_at is null loop
    perform set_config('request.jwt.claims', json_build_object('sub', r.auth_user_id, 'role', 'authenticated')::text, true);
    set local role authenticated;
    v_t := clock_timestamp();
    begin
      v_x := admin.fn_current_identity_and_access(null);
    exception when others then
      get stacked diagnostics v_hint = pg_exception_hint;
      reset role;
      -- A login that still holds a creator-set TEMPORARY password is refused by design (forced-change guard) until the person changes it; anything else is a failure.
      if v_hint = 'must_change_password' then v_guarded := v_guarded + 1; continue; end if;
      perform pg_temp.chk('50.11 identity ' || left(r.auth_user_id::text, 8) || ' resolves', false, sqlerrm);
      continue;
    end;
    reset role;
    v_ms := extract(epoch from clock_timestamp() - v_t) * 1000;
    v_max := greatest(v_max, v_ms); v_calls := v_calls + 1;
    if (v_x -> 'principal' -> 'profile' ->> 'display_name') is null then perform pg_temp.chk('50.11 identity ' || left(r.auth_user_id::text, 8) || ' has a display name', false); end if;
  end loop;
  perform pg_temp.chk('50.12 every login identity holding a role or membership resolved without error (' || v_calls || ' identities; ' || v_guarded || ' refused by the forced-change guard)', v_calls > 0 and not exists (select 1 from _t where name like '50.11%'));
  perform pg_temp.chk('50.13 the slowest identity read is far inside the 8 s statement timeout', v_max < 1000, round(v_max, 1)::text || ' ms');
end $$;

select name, case when passed then 'PASS' else 'FAIL' end as result, detail from _t order by name::text;
do $$ begin if exists (select 1 from _t where not passed) then raise exception 'legacy-removed suite: % check(s) failed', (select count(*) from _t where not passed); end if; end $$;
rollback;
