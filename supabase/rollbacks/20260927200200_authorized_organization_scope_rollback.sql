-- Rollback for 20260927200200_authorized_organization_scope.sql
--
-- ============================================================================
-- WHAT THIS DROPS
-- ============================================================================
-- Exactly one object, created by that migration:
--
--     admin.fn_authorized_organizations()
--
-- and nothing else. Its COMMENT and its grant to `authenticated` disappear with it;
-- PostgreSQL removes both automatically when the function is dropped, so neither needs
-- -- or gets -- a statement of its own.
--
-- ⚠️ NO `CASCADE`, ANYWHERE. A DROP ... CASCADE would silently delete whatever a later
--    slice had built on top of the scope primitive -- an Organization Hub view, a policy
--    that consumes it -- without naming any of it. The DROP below is unqualified, and
--    PART 1 is designed so it is never reached when anything depends on the function.
--
-- ⚠️ CATALOG DEPENDENCIES ARE NOT SUFFICIENT HERE, AND THAT IS THE M-A LESSON REAPPLIED.
--    Every routine on this database, including this one, has a DOLLAR-QUOTED body.
--    PostgreSQL stores such a body as an opaque string and records NO pg_depend edge to
--    anything it references. A later function written as
--        ... from admin.fn_authorized_organizations() ...
--    is therefore INVISIBLE to a dependency check. PART 1 runs three independent scans --
--    catalog dependencies, definition text, and policy expressions -- and any one of them
--    firing refuses the rollback.
--
-- ⚠️ WHAT ROLLING BACK COSTS. M-B changed no authorization behaviour, so while nothing
--    consumes the function, removing it returns the database to exactly its pre-M-B
--    state: the privilege oracle stays hierarchy-blind, every policy is untouched, and no
--    caller loses access it had before. Once Organization Hub consumes it, dropping it
--    breaks that surface -- which is what PART 1 refuses to let happen by accident.
--
-- Pairs with: supabase/migrations/20260927200200_authorized_organization_scope.sql
-- Verified by: supabase/probes/authorized_organization_scope_verify.sql

begin;

-- ============================================================================
-- PART 0 -- Baseline, before anything is dropped.
--
-- ⚠️ CAPTURED BY oid, NOT BY NAME. A CREATE OR REPLACE keeps the oid and changes the
--    definition (caught by the hash); a DROP and recreate changes the oid (caught by the
--    count). Name-only lookup would miss both on an overloaded routine.
-- ============================================================================
create temporary table _mb_rb_pre_definitions on commit drop as
select p.oid                            as fn_oid,
       p.oid::regprocedure::text        as signature,
       md5(pg_get_functiondef(p.oid))   as definition_hash
from pg_proc p
where p.oid = any (array[
  to_regprocedure('admin.fn_user_holds_admin_role(bigint)'),
  to_regprocedure('admin.fn_is_confirmed_administrator()'),
  to_regprocedure('admin.fn_is_confirmed_administrator_in_org(bigint)'),
  to_regprocedure('admin.fn_effective_interface_privileges(bigint,bigint)'),
  to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)'),
  to_regprocedure('admin.fn_platform_root_organization_picker()'),
  to_regprocedure('admin.fn_can_access_organization(bigint)'),
  to_regprocedure('admin.fn_can_create_organization(bigint)'),
  to_regprocedure('admin.fn_can_update_organization(bigint,bigint)'),
  to_regprocedure('admin.fn_can_delete_organization(bigint)'),
  to_regprocedure('admin.fn_caller_user_id()'),
  to_regprocedure('admin.fn_provider_organization_id()')
]::oid[]);

-- ⚠️ THE POLICY SURFACE IS HASHED IN PART 1B, NOT HERE, ONLY BECAUSE THIS ONE DOES NOT
--    NEED TO READ THE DROPPED OBJECT. Unlike M-A's rollback -- where capturing a baseline
--    that read admin.platform_provider before the existence guard made the
--    "nothing to roll back" message unreachable -- nothing in PART 0 touches
--    fn_authorized_organizations, so parse-time name resolution is not a hazard here.
create temporary table _mb_rb_pre_surface on commit drop as
select
  (select md5(coalesce(string_agg(
            p.schemaname||'.'||p.tablename||'.'||p.policyname||'|'||p.cmd||'|'||
            array_to_string(p.roles,',')||'|'||coalesce(p.qual,'')||'|'||coalesce(p.with_check,''),
            E'\n' order by p.schemaname, p.tablename, p.policyname), ''))
     from pg_policies p)                                            as policy_hash,
  (select count(*) from pg_policies)                                as policy_count,
  (select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname not in ('pg_catalog','information_schema')
      and n.nspname !~ '^pg_te?mp' and n.nspname !~ '^pg_toast'
      and c.relkind in ('r','p','v','m'))                           as relation_count;

-- ============================================================================
-- PART 1 -- Refuse if anything has come to depend on the function.
-- ============================================================================
do $guard$
declare
  v_fn_oid    oid := to_regprocedure('admin.fn_authorized_organizations()');
  v_blockers  text[] := array[]::text[];
  v_row       record;
  v_baselined int;
begin
  -- 1.0 there must be something to roll back ---------------------------------
  if v_fn_oid is null then
    -- ⚠️ ALSO LOOK FOR A DIFFERENT OVERLOAD UNDER THE SAME NAME. "The exact signature is
    --    absent" and "nothing by that name exists" are different findings, and the second
    --    one is the only one that means "already rolled back".
    if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
               where n.nspname = 'admin' and p.proname = 'fn_authorized_organizations') then
      raise exception 'admin.fn_authorized_organizations() (no arguments) does not exist, but a routine of that name with a DIFFERENT signature does. That is not the state migration 20260927200200 leaves behind; investigate before rolling back. Nothing was changed.';
    end if;
    raise exception 'admin.fn_authorized_organizations() does not exist. Migration 20260927200200 is not applied, or has already been rolled back. Nothing was changed.';
  end if;

  -- 1.1 the baselined functions must all be present --------------------------
  select count(*) into v_baselined from _mb_rb_pre_definitions;
  if v_baselined <> 12 then
    raise exception 'Expected to baseline 12 existing functions before rolling back, found %. This rollback asserts they are unchanged and cannot do so. Nothing was changed.', v_baselined;
  end if;

  -- =========================================================================
  -- SCAN A -- catalog dependencies on the function.
  --
  -- Catches a policy, a view rule, a generated column, an index expression or a
  -- constraint that references it through a tracked path.
  -- =========================================================================
  for v_row in
    select distinct
           case d.classid
             when 'pg_proc'::regclass      then 'routine '   || d.objid::regprocedure::text
             when 'pg_rewrite'::regclass   then 'view/rule ' || (select ev_class::regclass::text from pg_rewrite where oid = d.objid)
             when 'pg_policy'::regclass    then 'policy '    || (select polname || ' on ' || polrelid::regclass::text from pg_policy where oid = d.objid)
             when 'pg_trigger'::regclass   then 'trigger '   || (select tgname || ' on ' || tgrelid::regclass::text from pg_trigger where oid = d.objid)
             when 'pg_constraint'::regclass then 'constraint '|| (select conname || ' on ' || conrelid::regclass::text from pg_constraint where oid = d.objid)
             when 'pg_attrdef'::regclass   then 'column default on ' || (select adrelid::regclass::text from pg_attrdef where oid = d.objid)
             when 'pg_class'::regclass     then 'relation '  || d.objid::regclass::text
             else d.classid::regclass::text || ' oid ' || d.objid::text
           end as description
    from pg_depend d
    where d.refclassid = 'pg_proc'::regclass
      and d.refobjid   = v_fn_oid
      and not (d.classid = 'pg_proc'::regclass and d.objid = v_fn_oid)
  loop
    v_blockers := array_append(v_blockers, 'catalog dependency: ' || v_row.description);
  end loop;

  -- =========================================================================
  -- SCAN B -- routine bodies. THE SCAN THAT ACTUALLY MATTERS ON THIS DATABASE.
  -- Dollar-quoted bodies record no dependency edge, so Scan A would report a
  -- consuming function as clean.
  -- =========================================================================
  for v_row in
    select p.oid::regprocedure::text as description
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where p.oid <> v_fn_oid
      and n.nspname not in ('pg_catalog', 'information_schema')
      and p.prosrc is not null
      and p.prosrc ~* '\yfn_authorized_organizations\y'
  loop
    v_blockers := array_append(v_blockers, 'routine body references it: ' || v_row.description);
  end loop;

  for v_row in
    select ('view ' || schemaname || '.' || viewname) as description
    from pg_views
    where schemaname not in ('pg_catalog','information_schema')
      and definition ~* '\yfn_authorized_organizations\y'
    union all
    select ('materialized view ' || schemaname || '.' || matviewname)
    from pg_matviews
    where schemaname not in ('pg_catalog','information_schema')
      and definition ~* '\yfn_authorized_organizations\y'
  loop
    v_blockers := array_append(v_blockers, 'view definition references it: ' || v_row.description);
  end loop;

  -- =========================================================================
  -- SCAN C -- policy expressions, constraints, defaults, index expressions,
  --           trigger definitions.
  --
  -- A policy consuming a SECURITY DEFINER function DOES record a pg_depend edge, so
  -- Scan A would catch it -- but an RLS policy is the single most likely consumer of a
  -- scope primitive, and checking it twice by two mechanisms costs one query.
  -- =========================================================================
  for v_row in
    select ('policy ' || policyname || ' on ' || schemaname || '.' || tablename) as description
    from pg_policies
    where coalesce(qual, '')       ~* '\yfn_authorized_organizations\y'
       or coalesce(with_check, '') ~* '\yfn_authorized_organizations\y'
  loop
    v_blockers := array_append(v_blockers, 'policy expression references it: ' || v_row.description);
  end loop;

  for v_row in
    select ('constraint ' || con.conname || ' on ' || con.conrelid::regclass::text) as description
    from pg_constraint con
    where pg_get_constraintdef(con.oid) ~* '\yfn_authorized_organizations\y'
  loop
    v_blockers := array_append(v_blockers, 'constraint references it: ' || v_row.description);
  end loop;

  for v_row in
    select ('column default on ' || ad.adrelid::regclass::text || '.' || a.attname) as description
    from pg_attrdef ad
    join pg_attribute a on a.attrelid = ad.adrelid and a.attnum = ad.adnum
    where pg_get_expr(ad.adbin, ad.adrelid) ~* '\yfn_authorized_organizations\y'
  loop
    v_blockers := array_append(v_blockers, 'column default references it: ' || v_row.description);
  end loop;

  for v_row in
    select ('index ' || i.indexrelid::regclass::text) as description
    from pg_index i
    where pg_get_indexdef(i.indexrelid) ~* '\yfn_authorized_organizations\y'
  loop
    v_blockers := array_append(v_blockers, 'index expression references it: ' || v_row.description);
  end loop;

  for v_row in
    select ('trigger ' || t.tgname || ' on ' || t.tgrelid::regclass::text) as description
    from pg_trigger t
    where not t.tgisinternal
      and pg_get_triggerdef(t.oid) ~* '\yfn_authorized_organizations\y'
  loop
    v_blockers := array_append(v_blockers, 'trigger definition references it: ' || v_row.description);
  end loop;

  if array_length(v_blockers, 1) is not null then
    raise exception E'ROLLBACK REFUSED. % later dependency/dependencies exist on admin.fn_authorized_organizations():\n  %\n\nDropping it would break each of the above. CASCADE is NOT the answer: roll back the migration that introduced the dependency first, then run this rollback. Nothing was changed.',
      array_length(v_blockers, 1),
      array_to_string(v_blockers, E'\n  ');
  end if;

  raise notice 'Dependency guard passed: nothing consumes admin.fn_authorized_organizations().';
end $guard$;

-- ============================================================================
-- PART 2 -- Drop.
--
-- ⚠️ NO `if exists` AND NO `cascade`. PART 1 has proved the function is present, so
--    `if exists` would only mask a surprise; and it has proved nothing depends on it, so
--    a cascade could only ever delete something PART 1 failed to see.
-- ============================================================================
drop function admin.fn_authorized_organizations();

-- ============================================================================
-- PART 3 -- Closing assertions.
-- ============================================================================
do $postcondition$
declare
  v_pre      record;
  v_changed  text;
  v_present  int;
begin
  -- 3.1 the function is gone, under any signature ----------------------------
  if to_regprocedure('admin.fn_authorized_organizations()') is not null
     or exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                where n.nspname = 'admin' and p.proname = 'fn_authorized_organizations') then
    raise exception 'POST-CONDITION FAILED: admin.fn_authorized_organizations still exists.';
  end if;

  -- 3.2 no baselined function was dropped or altered -------------------------
  select count(*) into v_present
  from _mb_rb_pre_definitions h join pg_proc p on p.oid = h.fn_oid;
  if v_present <> 12 then
    raise exception 'POST-CONDITION FAILED: % of 12 baselined functions still exist by oid. This rollback drops exactly one function.', v_present;
  end if;

  select string_agg(h.signature, ', ') into v_changed
  from _mb_rb_pre_definitions h
  join pg_proc p on p.oid = h.fn_oid
  where md5(pg_get_functiondef(p.oid)) <> h.definition_hash;
  if v_changed is not null then
    raise exception 'POST-CONDITION FAILED: these existing function definitions differ: %', v_changed;
  end if;

  -- 3.3 nothing structural changed --------------------------------------------
  select * into v_pre from _mb_rb_pre_surface;

  if (select count(*) from pg_policies) <> v_pre.policy_count then
    raise exception 'POST-CONDITION FAILED: the number of RLS policies changed.';
  end if;
  if (select md5(coalesce(string_agg(
                p.schemaname||'.'||p.tablename||'.'||p.policyname||'|'||p.cmd||'|'||
                array_to_string(p.roles,',')||'|'||coalesce(p.qual,'')||'|'||coalesce(p.with_check,''),
                E'\n' order by p.schemaname, p.tablename, p.policyname), ''))
        from pg_policies p) <> v_pre.policy_hash then
    raise exception 'POST-CONDITION FAILED: an RLS policy definition changed.';
  end if;
  if (select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace
       where n.nspname not in ('pg_catalog','information_schema')
         and n.nspname !~ '^pg_te?mp' and n.nspname !~ '^pg_toast'
         and c.relkind in ('r','p','v','m')) <> v_pre.relation_count then
    raise exception 'POST-CONDITION FAILED: the number of tables/views changed. This rollback drops a function and nothing else.';
  end if;

  -- 3.4 M-A provider identity and its ACL correction are untouched -----------
  if to_regclass('admin.platform_provider') is null
     or to_regprocedure('admin.fn_provider_organization_id()') is null then
    raise exception 'POST-CONDITION FAILED: the M-A provider identity objects are gone.';
  end if;
  if has_table_privilege('service_role', 'admin.platform_provider', 'SELECT')
     or has_function_privilege('service_role', 'admin.fn_provider_organization_id()', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: the M-A ACL correction has been undone.';
  end if;

  raise warning 'M-B rolled back. admin.fn_authorized_organizations() is gone; there is no organization control-plane scope primitive. Any consumer would now fail with "function does not exist". No authorization behaviour changed -- the privilege oracle was hierarchy-blind before M-B and still is.';
end $postcondition$;

commit;

-- ============================================================================
-- PostgREST schema reload -- ISSUED, because the forward migration issued one.
--
-- M-B added the function to the schema cache so `authenticated` could call it as an RPC.
-- Dropping it without a reload leaves the cache naming a function that no longer exists,
-- and a request for it fails with a confusing server-side error instead of a clean
-- PGRST202 "could not find the function". Reloading restores "not found".
-- ============================================================================
notify pgrst, 'reload schema';
