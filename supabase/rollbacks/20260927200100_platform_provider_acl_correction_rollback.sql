-- Rollback for 20260927200100_platform_provider_acl_correction.sql
--
-- ============================================================================
-- WHAT THIS RESTORES
-- ============================================================================
-- Exactly the service_role privileges that the correction removed, on exactly the two
-- objects it removed them from:
--
--     admin.platform_provider                 -- the table privileges
--     admin.fn_provider_organization_id()     -- EXECUTE
--
-- ⚠️ RESTORING THIS RE-OPENS THE HOLE. service_role regains full DML on the trusted
--    provider identity table, and service_role carries rolbypassrls = true, so RLS will
--    not filter it either. Roll this back only to return to a known state before
--    re-applying a revised correction -- not as a fix.
--
-- ============================================================================
-- HOW IT KNOWS WHAT TO RESTORE -- WITHOUT REMEMBERING THE FORWARD RUN
-- ============================================================================
-- ⚠️ IT DOES NOT HARDCODE A PRIVILEGE LIST, AND IT DOES NOT ASSUME `ALL`.
--    Those privileges were never granted by a GRANT statement. They came from the
--    schema-level default privileges on schema admin, which apply at CREATE time:
--
--        postgres / tables    in schema admin ->  {service_role=arwdDxtm/postgres}
--        postgres / functions in schema admin ->  {service_role=X/postgres}
--
--    The correction does not change those defaults, so they are still readable here and
--    are the authoritative record of what service_role held. This rollback re-derives the
--    privilege list from pg_default_acl via aclexplode() and grants back exactly those
--    privilege types, one GRANT per type.
--
--    That is what makes the pair exact rather than approximate. `GRANT ALL` would be a
--    guess that happens to be right today: correct only while the default ACL grants
--    every privilege type, and silently over-restoring the moment it does not. The
--    forward migration refuses on a partial set precisely so this derivation stays sound.
--
-- ⚠️ NO CASCADE. Nothing here drops anything, so there is nothing for a cascade to reach;
--    the word does not appear. GRANT has no CASCADE form, and no REVOKE is issued.
--
-- ⚠️ ALTER DEFAULT PRIVILEGES IS NOT TOUCHED -- it is read, never written.
--
-- Pairs with: supabase/migrations/20260927200100_platform_provider_acl_correction.sql

begin;

-- ============================================================================
-- PART 0 -- Behaviour-neutrality baseline.
-- ============================================================================
create temporary table _maacl_rb_pre_definitions on commit drop as
select p.oid                            as fn_oid,
       p.oid::regprocedure::text        as signature,
       md5(pg_get_functiondef(p.oid))   as definition_hash
from pg_proc p
where p.oid = any (array[
  to_regprocedure('admin.fn_user_holds_admin_role(bigint)'),
  to_regprocedure('admin.fn_is_confirmed_administrator()'),
  to_regprocedure('admin.fn_is_confirmed_administrator_in_org(bigint)'),
  to_regprocedure('admin.fn_effective_interface_privileges(bigint,bigint)'),
  to_regprocedure('admin.fn_platform_root_organization_picker()'),
  to_regprocedure('admin.fn_can_access_organization(bigint)')
]::oid[]);

-- ============================================================================
-- PART 1 -- Guard, derive, and restore.
-- ============================================================================
do $rollback$
declare
  v_priv          text;
  v_table_privs   text[] := array[]::text[];
  v_fn_privs      text[] := array[]::text[];
  v_restored      text[] := array[]::text[];
  v_row           record;
begin
  -- 1.1 the objects must exist ----------------------------------------------
  if to_regclass('admin.platform_provider') is null
     or to_regprocedure('admin.fn_provider_organization_id()') is null then
    raise exception 'admin.platform_provider and/or admin.fn_provider_organization_id() do not exist. Migration 20260927200000 is not applied, so migration 20260927200100 cannot be rolled back. Nothing was changed.';
  end if;

  -- 1.2 the correction must actually be in effect ----------------------------
  -- ⚠️ REFUSE RATHER THAN NO-OP. If service_role already holds privileges, either the
  --    correction was never applied or something re-granted them. Granting again would
  --    hide which, and would report success for work it did not do.
  if has_table_privilege('service_role', 'admin.platform_provider', 'SELECT')
     or has_table_privilege('service_role', 'admin.platform_provider', 'INSERT')
     or has_table_privilege('service_role', 'admin.platform_provider', 'UPDATE')
     or has_table_privilege('service_role', 'admin.platform_provider', 'DELETE')
     or has_function_privilege('service_role', 'admin.fn_provider_organization_id()', 'EXECUTE') then
    raise exception 'service_role already holds privileges on the provider identity objects. Migration 20260927200100 is not in effect, or its removal has already been undone. Nothing was changed.';
  end if;

  -- 1.3 derive the TABLE privileges from the schema default ACL --------------
  select array_agg(distinct a.privilege_type order by a.privilege_type)
    into v_table_privs
  from pg_default_acl d
  join pg_namespace n on n.oid = d.defaclnamespace
  cross join lateral aclexplode(d.defaclacl) a
  where n.nspname = 'admin'
    and d.defaclobjtype = 'r'
    and a.grantee = 'service_role'::regrole;

  -- 1.4 derive the FUNCTION privileges the same way --------------------------
  select array_agg(distinct a.privilege_type order by a.privilege_type)
    into v_fn_privs
  from pg_default_acl d
  join pg_namespace n on n.oid = d.defaclnamespace
  cross join lateral aclexplode(d.defaclacl) a
  where n.nspname = 'admin'
    and d.defaclobjtype = 'f'
    and a.grantee = 'service_role'::regrole;

  -- ⚠️ REFUSE IF THE SOURCE OF TRUTH IS GONE. Without the default ACL there is no record
  --    of what service_role held, and "restore nothing" would be a silent, wrong success.
  if v_table_privs is null then
    raise exception 'The schema-level default TABLE privileges for service_role in schema admin no longer exist. There is no record of what service_role held on admin.platform_provider, and this rollback will not guess. Nothing was changed.';
  end if;

  -- 1.5 restore the table privileges, one privilege type at a time -----------
  -- ⚠️ format(%I) IS NOT USABLE FOR A PRIVILEGE NAME -- it would quote it into an
  --    identifier ("SELECT") and the GRANT would not parse. The values come from
  --    aclexplode(), which returns a fixed vocabulary from the catalog, never user input,
  --    so they are interpolated directly. The role name IS quoted with %I.
  foreach v_priv in array v_table_privs loop
    execute format('grant %s on table admin.platform_provider to %I', v_priv, 'service_role');
    v_restored := array_append(v_restored, 'TABLE ' || v_priv);
  end loop;

  -- 1.6 restore the function privileges --------------------------------------
  if v_fn_privs is not null then
    foreach v_priv in array v_fn_privs loop
      execute format('grant %s on function admin.fn_provider_organization_id() to %I', v_priv, 'service_role');
      v_restored := array_append(v_restored, 'FUNCTION ' || v_priv);
    end loop;
  else
    raise notice 'No schema-level default FUNCTION privileges for service_role in schema admin; EXECUTE on the resolver is not restored.';
  end if;

  raise notice 'Restored to service_role, derived from pg_default_acl: %', array_to_string(v_restored, ', ');

  -- 1.7 prove the restoration matches the derivation exactly -----------------
  foreach v_priv in array v_table_privs loop
    if not has_table_privilege('service_role', 'admin.platform_provider', v_priv) then
      raise exception 'POST-CONDITION FAILED: service_role should hold % on admin.platform_provider after restoration, but does not.', v_priv;
    end if;
  end loop;
  if v_fn_privs is not null and not has_function_privilege('service_role', 'admin.fn_provider_organization_id()', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: service_role should hold EXECUTE on the resolver after restoration, but does not.';
  end if;

  -- 1.8 and prove nothing MORE was restored ----------------------------------
  -- ⚠️ THE HALF OF THE ASSERTION THAT IS EASY TO FORGET. "Everything expected is present"
  --    does not rule out "something unexpected is also present". A privilege type held by
  --    service_role that the default ACL does not name means this rollback over-restored.
  for v_row in
    select p as privilege_type
    from unnest(
      case when current_setting('server_version_num')::int >= 170000
           then array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER','MAINTAIN']
           else array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']
      end) p
    where has_table_privilege('service_role', 'admin.platform_provider', p)
      and not (p = any (v_table_privs))
  loop
    raise exception 'POST-CONDITION FAILED: service_role holds % on admin.platform_provider, which the schema default ACL does not grant. This rollback over-restored.', v_row.privilege_type;
  end loop;
end $rollback$;

-- ============================================================================
-- PART 2 -- Everything else must be untouched.
-- ============================================================================
do $postcondition$
declare
  v_priv     text;
  v_changed  text;
  v_present  int;
begin
  -- 2.1 no other role gained anything ---------------------------------------
  foreach v_priv in array array['anon','authenticated','public'] loop
    if has_table_privilege(v_priv, 'admin.platform_provider', 'SELECT')
       or has_table_privilege(v_priv, 'admin.platform_provider', 'INSERT')
       or has_table_privilege(v_priv, 'admin.platform_provider', 'UPDATE')
       or has_table_privilege(v_priv, 'admin.platform_provider', 'DELETE') then
      raise exception 'POST-CONDITION FAILED: role % holds a privilege on admin.platform_provider. This rollback restores service_role only.', v_priv;
    end if;
    if has_function_privilege(v_priv, 'admin.fn_provider_organization_id()', 'EXECUTE') then
      raise exception 'POST-CONDITION FAILED: role % holds EXECUTE on the resolver. This rollback restores service_role only.', v_priv;
    end if;
  end loop;

  -- 2.2 RLS, policies, provider row and resolver output are unchanged --------
  if not exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
                 where n.nspname = 'admin' and c.relname = 'platform_provider' and c.relrowsecurity) then
    raise exception 'POST-CONDITION FAILED: row level security is no longer enabled on admin.platform_provider.';
  end if;
  if exists (select 1 from pg_policies where schemaname = 'admin' and tablename = 'platform_provider') then
    raise exception 'POST-CONDITION FAILED: a policy now exists on admin.platform_provider.';
  end if;
  if (select count(*) from admin.platform_provider) <> 1 then
    raise exception 'POST-CONDITION FAILED: admin.platform_provider no longer holds exactly one row.';
  end if;
  if (select organization_id from admin.platform_provider)
     is distinct from admin.fn_provider_organization_id() then
    raise exception 'POST-CONDITION FAILED: the resolver no longer agrees with the designated provider row.';
  end if;

  -- 2.3 no authorization behaviour changed -----------------------------------
  select count(*) into v_present
  from _maacl_rb_pre_definitions h join pg_proc p on p.oid = h.fn_oid;
  if v_present <> 6 then
    raise exception 'POST-CONDITION FAILED: % of 6 baselined authority functions still exist by oid.', v_present;
  end if;

  select string_agg(h.signature, ', ') into v_changed
  from _maacl_rb_pre_definitions h
  join pg_proc p on p.oid = h.fn_oid
  where md5(pg_get_functiondef(p.oid)) <> h.definition_hash;
  if v_changed is not null then
    raise exception 'POST-CONDITION FAILED: this rollback must change no authorization behaviour, but these function definitions differ: %', v_changed;
  end if;

  raise warning 'M-A ACL correction rolled back. service_role once again holds full privileges on admin.platform_provider and EXECUTE on admin.fn_provider_organization_id(), and carries rolbypassrls -- so RLS will not filter it. The provider identity table is writable by any holder of the service key again.';
end $postcondition$;

commit;
