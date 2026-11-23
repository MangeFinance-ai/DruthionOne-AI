-- Pilot sign-in repair. Authorized by the owner for project ftvphmlllttgtpmmgzvp (pilot/test) ONLY, and ONLY this file. Apply with fail-fast psql (-v ON_ERROR_STOP=1 -X), never `supabase db push`.
-- Evidence (read-only, 2026-10-08): on the pilot project, 8 SELECT policies (admin.application, application_interface, application_module, city, country, privilege,
-- role_application, state) call admin.fn_auth_user_is_active(auth.uid()), whose ACL is {postgres=X} only, so every authenticated read of them fails with
-- 42501 "permission denied for function fn_auth_user_is_active" -- the browser reads admin.privilege during sign-in. The repo's own design (migration 20261007130000, sections 1 and 4)
-- uses admin.fn_session_account_usable() for these policies; that function is absent on the pilot.
-- This is the SMALLEST subset of 20261007130000 that restores sign-in: the same function text and the same eight ALTER POLICY statements.
-- fn_auth_user_is_active is NOT granted to clients (it would let any user probe any UUID).
-- Every precondition below must hold exactly or NOTHING is changed (the whole file is one transaction).
begin;

do $pre$
declare
  v_expected constant text[] := array[
    'admin.application.application_select', 'admin.application_interface.application_interface_select', 'admin.application_module.application_module_select',
    'admin.city.city_select', 'admin.country.country_select', 'admin.privilege.privilege_select', 'admin.role_application.role_application_select', 'admin.state.state_select'];
  v_key text; v_schema text; v_table text; v_policy text; v_qual text; v_cmd text; v_with_check text; v_rls boolean; v_other text; v_owner name;
begin
  -- 1. the function the helper wraps exists
  if to_regprocedure('admin.fn_auth_account_usable(uuid)') is null then raise exception 'PRECONDITION: admin.fn_auth_account_usable(uuid) does not exist. Nothing was changed.'; end if;
  -- 2. the helper does not already exist
  if to_regprocedure('admin.fn_session_account_usable()') is not null then raise exception 'PRECONDITION: admin.fn_session_account_usable() already exists. Nothing was changed.'; end if;
  -- 3, 4, 6. each of the eight policies exists, is a plain SELECT policy whose ONLY predicate is the legacy call, on a table with RLS enabled
  foreach v_key in array v_expected loop
    v_schema := split_part(v_key, '.', 1); v_table := split_part(v_key, '.', 2); v_policy := split_part(v_key, '.', 3);
    select p.qual, p.cmd, p.with_check into v_qual, v_cmd, v_with_check from pg_policies p where p.schemaname = v_schema and p.tablename = v_table and p.policyname = v_policy;
    if not found then raise exception 'PRECONDITION: policy % does not exist. Nothing was changed.', v_key; end if;
    if v_cmd <> 'SELECT' or v_with_check is not null then raise exception 'PRECONDITION: policy % is not a plain SELECT policy (cmd=%, with_check=%). Nothing was changed.', v_key, v_cmd, v_with_check; end if;
    if regexp_replace(coalesce(v_qual, ''), '\s', '', 'g') <> 'admin.fn_auth_user_is_active(auth.uid())' then
      raise exception 'PRECONDITION: policy % has predicate [%], expected [admin.fn_auth_user_is_active(auth.uid())]. Nothing was changed.', v_key, v_qual;
    end if;
    select c.relrowsecurity into v_rls from pg_class c where c.oid = to_regclass(v_schema || '.' || v_table);
    if v_rls is distinct from true then raise exception 'PRECONDITION: row level security is not enabled on %.%. Nothing was changed.', v_schema, v_table; end if;
  end loop;
  -- 5. no OTHER policy anywhere still calls the legacy helper
  select string_agg(p.schemaname || '.' || p.tablename || '.' || p.policyname, ', ') into v_other
    from pg_policies p
   where (coalesce(p.qual, '') || ' ' || coalesce(p.with_check, '')) like '%fn_auth_user_is_active%'
     and (p.schemaname || '.' || p.tablename || '.' || p.policyname) <> all (v_expected);
  if v_other is not null then raise exception 'PRECONDITION: other policies still call fn_auth_user_is_active: %. Nothing was changed.', v_other; end if;
  -- 7. executing as the intended owner, so the new SECURITY DEFINER helper is owned like the function it wraps
  select pg_get_userbyid(p.proowner) into v_owner from pg_proc p where p.oid = to_regprocedure('admin.fn_auth_account_usable(uuid)');
  if v_owner <> 'postgres' or current_user <> 'postgres' then raise exception 'PRECONDITION: owner of fn_auth_account_usable is %, current_user is % (both must be postgres). Nothing was changed.', v_owner, current_user; end if;
end $pre$;

create function admin.fn_session_account_usable()
returns boolean language sql stable security definer set search_path = admin, auth, pg_temp as $$ select admin.fn_auth_account_usable(auth.uid()) $$;
revoke all on function admin.fn_session_account_usable() from public, anon;
grant execute on function admin.fn_session_account_usable() to authenticated;

alter policy application_interface_select on admin.application_interface using (admin.fn_session_account_usable());
alter policy application_module_select    on admin.application_module    using (admin.fn_session_account_usable());
alter policy application_select           on admin.application           using (admin.fn_session_account_usable());
alter policy city_select                  on admin.city                  using (admin.fn_session_account_usable());
alter policy country_select               on admin.country               using (admin.fn_session_account_usable());
alter policy privilege_select             on admin.privilege             using (admin.fn_session_account_usable());
alter policy role_application_select      on admin.role_application      using (admin.fn_session_account_usable());
alter policy state_select                 on admin.state                 using (admin.fn_session_account_usable());

do $post$
declare
  v_bad text; v_p pg_proc%rowtype;
begin
  select * into v_p from pg_proc where oid = to_regprocedure('admin.fn_session_account_usable()');
  if not v_p.prosecdef then raise exception 'POSTCHECK: helper is not SECURITY DEFINER. Rolling back.'; end if;
  if pg_get_userbyid(v_p.proowner) <> 'postgres' then
    raise exception 'POSTCHECK: helper owner is %, expected postgres. Rolling back.', pg_get_userbyid(v_p.proowner);
  end if;
  if v_p.proconfig is distinct from array['search_path=admin, auth, pg_temp'] then raise exception 'POSTCHECK: helper search_path is %. Rolling back.', v_p.proconfig; end if;
  if not has_function_privilege('authenticated', v_p.oid, 'execute') then raise exception 'POSTCHECK: authenticated cannot execute the helper. Rolling back.'; end if;
  if has_function_privilege('anon', v_p.oid, 'execute') then raise exception 'POSTCHECK: anon can execute the helper. Rolling back.'; end if;
  if exists (select 1 from aclexplode(coalesce(v_p.proacl, acldefault('f', v_p.proowner))) a where a.grantee = 0) then raise exception 'POSTCHECK: PUBLIC can execute the helper. Rolling back.'; end if;
  if has_function_privilege('authenticated', 'admin.fn_auth_user_is_active(uuid)', 'execute') then raise exception 'POSTCHECK: fn_auth_user_is_active(uuid) must not be executable by authenticated. Rolling back.'; end if;
  select string_agg(p.schemaname || '.' || p.tablename || '.' || p.policyname, ', ') into v_bad from pg_policies p
   where (coalesce(p.qual, '') || ' ' || coalesce(p.with_check, '')) like '%fn_auth_user_is_active%';
  if v_bad is not null then raise exception 'POSTCHECK: policies still call fn_auth_user_is_active: %. Rolling back.', v_bad; end if;
  select string_agg(p.tablename || '.' || p.policyname, ', ') into v_bad from pg_policies p
   where p.schemaname = 'admin' and (p.tablename, p.policyname) in (('application','application_select'),('application_interface','application_interface_select'),('application_module','application_module_select'),
     ('city','city_select'),('country','country_select'),('privilege','privilege_select'),('role_application','role_application_select'),('state','state_select'))
     and regexp_replace(coalesce(p.qual, ''), '\s', '', 'g') <> 'admin.fn_session_account_usable()';
  if v_bad is not null then raise exception 'POSTCHECK: policies without the new predicate: %. Rolling back.', v_bad; end if;
end $post$;
notify pgrst, 'reload schema';
commit;
