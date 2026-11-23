-- Rollback for 20261008_signin_policy_helper_PROPOSED.sql. Restores ONLY the eight original predicates and removes ONLY the helper that repair created.
-- It refuses (changing nothing) if anything differs from the state the repair left, rather than overwrite a later change.
begin;

do $pre$
declare
  v_expected constant text[] := array[
    'admin.application.application_select', 'admin.application_interface.application_interface_select', 'admin.application_module.application_module_select',
    'admin.city.city_select', 'admin.country.country_select', 'admin.privilege.privilege_select', 'admin.role_application.role_application_select', 'admin.state.state_select'];
  v_key text; v_qual text; v_p pg_proc%rowtype; v_other text; v_expected_full text[];
begin
  v_expected_full := v_expected;
  select * into v_p from pg_proc where oid = to_regprocedure('admin.fn_session_account_usable()');
  if v_p.oid is null then raise exception 'ROLLBACK PRECONDITION: admin.fn_session_account_usable() does not exist. Nothing was changed.'; end if;
  -- the helper is exactly the definition the repair created
  if btrim(regexp_replace(lower(v_p.prosrc), '\s+', ' ', 'g')) <> 'select admin.fn_auth_account_usable(auth.uid())'
     or not v_p.prosecdef or v_p.provolatile <> 's' or v_p.proconfig is distinct from array['search_path=admin, auth, pg_temp'] or pg_get_userbyid(v_p.proowner) <> 'postgres' then
    raise exception 'ROLLBACK PRECONDITION: the stored definition of admin.fn_session_account_usable() is not the one the repair created. Nothing was changed.';
  end if;
  -- every target policy still carries the repair predicate
  foreach v_key in array v_expected loop
    select p.qual into v_qual from pg_policies p where p.schemaname = split_part(v_key, '.', 1) and p.tablename = split_part(v_key, '.', 2) and p.policyname = split_part(v_key, '.', 3);
    if regexp_replace(coalesce(v_qual, ''), '\s', '', 'g') is distinct from 'admin.fn_session_account_usable()' then
      raise exception 'ROLLBACK PRECONDITION: policy % no longer has the repair predicate ([%]). Nothing was changed.', v_key, v_qual;
    end if;
  end loop;
  -- nothing ELSE uses the helper (dropping it would break that policy)
  select string_agg(p.schemaname || '.' || p.tablename || '.' || p.policyname, ', ') into v_other from pg_policies p
   where (coalesce(p.qual, '') || ' ' || coalesce(p.with_check, '')) like '%fn_session_account_usable%' and (p.schemaname || '.' || p.tablename || '.' || p.policyname) <> all (v_expected);
  if v_other is not null then raise exception 'ROLLBACK PRECONDITION: other policies use the helper: %. Nothing was changed.', v_other; end if;
  -- nothing else depends on it either: no catalog dependency other than the eight policies, and no function body that calls it (SQL/plpgsql bodies are not tracked as dependencies)
  select string_agg(distinct d.classid::regclass::text || ':' || d.objid, ', ') into v_other from pg_depend d
   where d.refobjid = v_p.oid and d.deptype = 'n'
     and not (d.classid = 'pg_policy'::regclass and exists (select 1 from pg_policy pp join pg_class pc on pc.oid = pp.polrelid join pg_namespace pn on pn.oid = pc.relnamespace
                                                              where pp.oid = d.objid and (pn.nspname || '.' || pc.relname || '.' || pp.polname) = any (v_expected_full)));
  if v_other is not null then raise exception 'ROLLBACK PRECONDITION: other objects depend on the helper: %. Nothing was changed.', v_other; end if;
  select string_agg(f.oid::regprocedure::text, ', ') into v_other from pg_proc f join pg_namespace n on n.oid = f.pronamespace
   where n.nspname in ('admin', 'wfo', 'mfin', 'app_audit', 'public') and f.oid <> v_p.oid and f.prosrc like '%fn_session_account_usable%';
  if v_other is not null then raise exception 'ROLLBACK PRECONDITION: functions call the helper: %. Nothing was changed.', v_other; end if;
end $pre$;

alter policy application_interface_select on admin.application_interface using (admin.fn_auth_user_is_active(auth.uid()));
alter policy application_module_select    on admin.application_module    using (admin.fn_auth_user_is_active(auth.uid()));
alter policy application_select           on admin.application           using (admin.fn_auth_user_is_active(auth.uid()));
alter policy city_select                  on admin.city                  using (admin.fn_auth_user_is_active(auth.uid()));
alter policy country_select               on admin.country               using (admin.fn_auth_user_is_active(auth.uid()));
alter policy privilege_select             on admin.privilege             using (admin.fn_auth_user_is_active(auth.uid()));
alter policy role_application_select      on admin.role_application      using (admin.fn_auth_user_is_active(auth.uid()));
alter policy state_select                 on admin.state                 using (admin.fn_auth_user_is_active(auth.uid()));
drop function admin.fn_session_account_usable();
notify pgrst, 'reload schema';
commit;
