-- Rollback for 20260927200000_platform_provider_identity.sql
--
-- ============================================================================
-- WHAT THIS UNDOES, AND WHAT IT REFUSES TO UNDO
-- ============================================================================
-- Drops exactly two objects, both created by that migration:
--
--     admin.fn_provider_organization_id()
--     admin.platform_provider
--
-- Nothing else. Specifically NOT admin.organization, NOT any authorization
-- function, NOT any policy, NOT any grant on any pre-existing object. Their
-- definitions are hash-baselined below and asserted byte-identical at the end,
-- exactly as the forward migration does.
--
-- ⚠️ NO `CASCADE`, ANYWHERE, EVER. A `DROP ... CASCADE` here would silently delete
--    whatever a later slice had built on top of provider identity -- a rewired
--    fn_user_holds_admin_role, a policy, a view -- and would do so without naming it.
--    Every DROP below is unqualified. If something depends on these objects, the DROP
--    is designed never to be reached: PART 1 refuses first, and names the dependent.
--
-- ⚠️ THE FORWARD MIGRATION IS SAFE TO ROLL BACK ONLY WHILE NOTHING CONSUMES IT.
--    M-A deliberately changes no authorization behaviour, so removing it while it is
--    still unconsumed restores the exact prior state: platform authority stays anchored
--    to the `organization_code = 'DRUTHION_PLATFORM'` string match, which is where it is
--    anchored today and which this migration never moved. Once a later migration rewires
--    any of the six string-match occurrences to the resolver, dropping the resolver would
--    revoke platform authority for every administrator. PART 1 exists to make that
--    outcome impossible to reach by accident.
--
-- ⚠️ CATALOG DEPENDENCIES ARE NOT SUFFICIENT AND ARE NOT TRUSTED ALONE.
--    admin.fn_provider_organization_id() has a dollar-quoted (non-standard-body) SQL
--    definition, and so does every authorization function on this database. PostgreSQL
--    records NO pg_depend edge from a function whose body is a string literal to the
--    objects that body references. A consumer written as
--        ... where o.organization_id = admin.fn_provider_organization_id() ...
--    is therefore INVISIBLE to pg_depend. PART 1 accordingly runs THREE independent
--    scans -- catalog dependencies, definition text, and policy expressions -- and any
--    one of them firing refuses the rollback.
--
-- Pairs with: supabase/migrations/20260927200000_platform_provider_identity.sql
-- Verified by: supabase/probes/platform_provider_identity_verify.sql

begin;

-- ============================================================================
-- PART 0 -- Baselines captured before anything is dropped.
--
-- Same oid-keyed technique as the forward migration: a CREATE OR REPLACE keeps the
-- oid and changes the definition (caught by the hash), a DROP and recreate changes
-- the oid (caught by the count).
-- ============================================================================
create temporary table _ma_rb_pre_definitions on commit drop as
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

-- ⚠️ THE admin.organization BASELINE IS CAPTURED IN PART 1B, NOT HERE, AND THAT
--    ORDERING WAS FORCED BY A MEASURED FAILURE. It has to read
--    admin.platform_provider, and PostgreSQL resolves relation names when a statement
--    is analysed. Capturing it here meant that running this rollback against a
--    database where M-A is NOT applied died with a bare
--        ERROR: relation "admin.platform_provider" does not exist
--    before PART 1 could say so in words -- making the "nothing to roll back" guard
--    unreachable in precisely the situation it exists for. Nothing was ever changed
--    either way; the message was simply the wrong one. It is captured after the
--    existence guard now.

-- ============================================================================
-- PART 1 -- Refuse if anything has since come to depend on either object.
--
-- Three independent scans. Any hit refuses the whole rollback and names what was
-- found. Nothing is dropped before this block completes.
-- ============================================================================
do $guard$
declare
  v_table_oid   oid := to_regclass('admin.platform_provider');
  v_fn_oid      oid := to_regprocedure('admin.fn_provider_organization_id()');
  v_blockers    text[] := array[]::text[];
  v_row         record;
  v_baselined   int;
begin
  -- 1.0 both objects must be present, or there is nothing to roll back --------
  -- ⚠️ REFUSE RATHER THAN SHRUG. A half-present state (table but no resolver, or the
  --    reverse) means something other than this migration pair has been at work, and a
  --    blind `drop if exists` would finish destroying evidence of it.
  if v_table_oid is null and v_fn_oid is null then
    raise exception 'Neither admin.platform_provider nor admin.fn_provider_organization_id() exists. Migration 20260927200000 is not applied, or has already been rolled back. Nothing was changed.';
  end if;
  if v_table_oid is null then
    raise exception 'admin.fn_provider_organization_id() exists but admin.platform_provider does not. This is not the state migration 20260927200000 leaves behind; investigate before rolling back. Nothing was changed.';
  end if;
  if v_fn_oid is null then
    raise exception 'admin.platform_provider exists but admin.fn_provider_organization_id() does not. This is not the state migration 20260927200000 leaves behind; investigate before rolling back. Nothing was changed.';
  end if;

  -- 1.1 the six authority functions must still be baseline-able --------------
  select count(*) into v_baselined from _ma_rb_pre_definitions;
  if v_baselined <> 6 then
    raise exception 'Expected to baseline 6 authority functions before rolling back, found %. One is absent or has an unexpected signature; this rollback asserts they are unchanged and cannot do so. Nothing was changed.', v_baselined;
  end if;

  -- =========================================================================
  -- SCAN A -- catalog dependencies (pg_depend)
  --
  -- Objects that depend on the table, excluding the table's OWN internal furniture:
  -- its primary-key index, its rowtype and array type, its constraints, its column
  -- defaults and its TOAST relation. Those belong to the table and disappear with it.
  -- Anything else -- a view rule, a trigger, a foreign key from another table, a
  -- generated column, an index expression elsewhere -- is a blocker.
  -- =========================================================================
  for v_row in
    select distinct
           case d.classid
             when 'pg_class'::regclass     then 'relation '   || d.objid::regclass::text
             when 'pg_constraint'::regclass then 'constraint ' || (select conname || ' on ' || conrelid::regclass::text
                                                                     from pg_constraint where oid = d.objid)
             when 'pg_proc'::regclass      then 'routine '    || d.objid::regprocedure::text
             when 'pg_rewrite'::regclass   then 'view/rule '  || (select ev_class::regclass::text
                                                                    from pg_rewrite where oid = d.objid)
             when 'pg_trigger'::regclass   then 'trigger '    || (select tgname || ' on ' || tgrelid::regclass::text
                                                                    from pg_trigger where oid = d.objid)
             when 'pg_policy'::regclass    then 'policy '     || (select polname || ' on ' || polrelid::regclass::text
                                                                    from pg_policy where oid = d.objid)
             when 'pg_attrdef'::regclass   then 'column default on ' || (select adrelid::regclass::text
                                                                           from pg_attrdef where oid = d.objid)
             when 'pg_type'::regclass      then 'type '       || d.objid::regtype::text
             else d.classid::regclass::text || ' oid ' || d.objid::text
           end as description
    from pg_depend d
    where d.refclassid = 'pg_class'::regclass
      and d.refobjid   = v_table_oid
      -- the table's own indexes, toast relation and rowtype
      and not (d.classid = 'pg_class'::regclass
               and (d.objid = v_table_oid
                    or exists (select 1 from pg_index i where i.indexrelid = d.objid and i.indrelid = v_table_oid)
                    or exists (select 1 from pg_class c where c.oid = d.objid and c.reltoastrelid = v_table_oid)))
      and not (d.classid = 'pg_type'::regclass
               and exists (select 1 from pg_type t
                           where t.oid = d.objid
                             and (t.typrelid = v_table_oid
                                  or exists (select 1 from pg_type e where e.oid = t.typelem and e.typrelid = v_table_oid))))
      -- the table's own constraints (pkey, check, and its FK to admin.organization)
      and not (d.classid = 'pg_constraint'::regclass
               and exists (select 1 from pg_constraint con where con.oid = d.objid and con.conrelid = v_table_oid))
      -- the table's own column default expressions
      and not (d.classid = 'pg_attrdef'::regclass
               and exists (select 1 from pg_attrdef ad where ad.oid = d.objid and ad.adrelid = v_table_oid))
  loop
    v_blockers := v_blockers || ('depends on admin.platform_provider: ' || v_row.description);
  end loop;

  for v_row in
    select distinct
           case d.classid
             when 'pg_proc'::regclass    then 'routine ' || d.objid::regprocedure::text
             when 'pg_rewrite'::regclass then 'view/rule ' || (select ev_class::regclass::text
                                                                 from pg_rewrite where oid = d.objid)
             when 'pg_policy'::regclass  then 'policy ' || (select polname || ' on ' || polrelid::regclass::text
                                                              from pg_policy where oid = d.objid)
             when 'pg_trigger'::regclass then 'trigger ' || (select tgname || ' on ' || tgrelid::regclass::text
                                                               from pg_trigger where oid = d.objid)
             when 'pg_constraint'::regclass then 'constraint ' || (select conname || ' on ' || conrelid::regclass::text
                                                                     from pg_constraint where oid = d.objid)
             when 'pg_attrdef'::regclass then 'column default on ' || (select adrelid::regclass::text
                                                                         from pg_attrdef where oid = d.objid)
             when 'pg_class'::regclass   then 'relation ' || d.objid::regclass::text
             else d.classid::regclass::text || ' oid ' || d.objid::text
           end as description
    from pg_depend d
    where d.refclassid = 'pg_proc'::regclass
      and d.refobjid   = v_fn_oid
      and not (d.classid = 'pg_proc'::regclass and d.objid = v_fn_oid)
  loop
    v_blockers := v_blockers || ('depends on admin.fn_provider_organization_id(): ' || v_row.description);
  end loop;

  -- =========================================================================
  -- SCAN B -- definition text of every routine, view and materialized view.
  --
  -- ⚠️ THIS IS THE SCAN THAT ACTUALLY MATTERS ON THIS DATABASE. Every authorization
  --    function here has a dollar-quoted body, which PostgreSQL stores as an opaque
  --    string and for which it records no dependency at all. Scan A would report a
  --    rewired fn_user_holds_admin_role as clean. This one will not.
  --
  --    The function being dropped is excluded by oid -- its own body necessarily
  --    mentions the table it reads.
  -- =========================================================================
  for v_row in
    select p.oid::regprocedure::text as description
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where p.oid <> v_fn_oid
      and n.nspname not in ('pg_catalog', 'information_schema')
      and p.prosrc is not null
      and (p.prosrc ~* '\yplatform_provider\y' or p.prosrc ~* '\yfn_provider_organization_id\y')
  loop
    v_blockers := v_blockers || ('routine body references a dropped object: ' || v_row.description);
  end loop;

  for v_row in
    select ('view ' || schemaname || '.' || viewname) as description
    from pg_views
    where schemaname not in ('pg_catalog', 'information_schema')
      and (definition ~* '\yplatform_provider\y' or definition ~* '\yfn_provider_organization_id\y')
    union all
    select ('materialized view ' || schemaname || '.' || matviewname)
    from pg_matviews
    where schemaname not in ('pg_catalog', 'information_schema')
      and (definition ~* '\yplatform_provider\y' or definition ~* '\yfn_provider_organization_id\y')
  loop
    v_blockers := v_blockers || ('view definition references a dropped object: ' || v_row.description);
  end loop;

  -- =========================================================================
  -- SCAN C -- RLS policy expressions, check constraints, column defaults,
  --           index expressions and trigger WHEN clauses.
  --
  -- A policy that calls a SECURITY DEFINER function DOES record a pg_depend edge, so
  -- Scan A would catch it -- but a policy is the single most likely consumer of provider
  -- identity on this database, and the cost of checking it twice, by two different
  -- mechanisms, is one query.
  -- =========================================================================
  for v_row in
    select ('policy ' || policyname || ' on ' || schemaname || '.' || tablename) as description
    from pg_policies
    where coalesce(qual, '')       ~* '\y(platform_provider|fn_provider_organization_id)\y'
       or coalesce(with_check, '') ~* '\y(platform_provider|fn_provider_organization_id)\y'
  loop
    v_blockers := v_blockers || ('policy expression references a dropped object: ' || v_row.description);
  end loop;

  for v_row in
    select ('constraint ' || con.conname || ' on ' || con.conrelid::regclass::text) as description
    from pg_constraint con
    where con.conrelid <> v_table_oid
      and pg_get_constraintdef(con.oid) ~* '\y(platform_provider|fn_provider_organization_id)\y'
  loop
    v_blockers := v_blockers || ('constraint references a dropped object: ' || v_row.description);
  end loop;

  for v_row in
    select ('column default on ' || ad.adrelid::regclass::text || '.' || a.attname) as description
    from pg_attrdef ad
    join pg_attribute a on a.attrelid = ad.adrelid and a.attnum = ad.adnum
    where ad.adrelid <> v_table_oid
      and pg_get_expr(ad.adbin, ad.adrelid) ~* '\y(platform_provider|fn_provider_organization_id)\y'
  loop
    v_blockers := v_blockers || ('column default references a dropped object: ' || v_row.description);
  end loop;

  for v_row in
    select ('index ' || i.indexrelid::regclass::text) as description
    from pg_index i
    where i.indrelid <> v_table_oid
      and pg_get_indexdef(i.indexrelid) ~* '\y(platform_provider|fn_provider_organization_id)\y'
  loop
    v_blockers := v_blockers || ('index expression references a dropped object: ' || v_row.description);
  end loop;

  for v_row in
    select ('trigger ' || t.tgname || ' on ' || t.tgrelid::regclass::text) as description
    from pg_trigger t
    where not t.tgisinternal
      and pg_get_triggerdef(t.oid) ~* '\y(platform_provider|fn_provider_organization_id)\y'
  loop
    v_blockers := v_blockers || ('trigger definition references a dropped object: ' || v_row.description);
  end loop;

  -- =========================================================================
  -- Refuse, naming every blocker at once so one run produces the whole picture.
  -- =========================================================================
  if array_length(v_blockers, 1) is not null then
    raise exception E'ROLLBACK REFUSED. % later dependency/dependencies exist on the objects this rollback would drop:\n  %\n\nDropping them now would break each of the above. CASCADE is NOT the answer: roll back the migration that introduced the dependency first, then run this rollback. Nothing was changed.',
      array_length(v_blockers, 1),
      array_to_string(v_blockers, E'\n  ');
  end if;

  raise notice 'Dependency guard passed: nothing consumes admin.platform_provider or admin.fn_provider_organization_id().';
end $guard$;

-- ============================================================================
-- PART 1B -- admin.organization baseline.
--
-- Reached only once PART 1 has proved both objects exist. admin.organization must come
-- out of this transaction untouched: captured as a row count plus a hash over every
-- organization's id, code, parent and status, so a deleted, renamed, re-parented or
-- deactivated organization is all caught by one comparison.
-- ============================================================================
create temporary table _ma_rb_pre_organization on commit drop as
select (select count(*) from admin.organization)                                as org_row_count,
       (select organization_id from admin.platform_provider)                    as designated_org_id,
       (select md5(string_agg(o.organization_id || ':' || o.organization_code || ':' ||
                              coalesce(o.parent_organization_id::text,'-') || ':' || o.status,
                              '|' order by o.organization_id))
          from admin.organization o)                                            as org_identity_hash;

-- ============================================================================
-- PART 2 -- Drop, function first.
--
-- ⚠️ ORDER IS DELIBERATE. The resolver reads the table. Dropping the resolver first
--    means there is no instant, even inside this transaction, at which a resolver
--    exists over a missing table.
--
-- ⚠️ NO `if exists` AND NO `cascade`. PART 1 has already proved both objects are
--    present, so `if exists` would only mask a surprise. `cascade` is forbidden
--    outright -- PART 1 has proved there is nothing to cascade to, which means a
--    cascade could only ever delete something PART 1 failed to see.
--
-- Dropping the table also drops its primary-key index, its CHECK constraint and its
-- foreign key to admin.organization. All three belong to admin.platform_provider.
-- admin.organization itself is not touched: a child table's FK lives with the child.
-- ============================================================================
drop function admin.fn_provider_organization_id();

drop table admin.platform_provider;

-- ============================================================================
-- PART 3 -- Closing assertions.
-- ============================================================================
do $postcondition$
declare
  v_changed  text;
  v_present  int;
  v_pre      record;
begin
  -- 3.1 both objects are gone, under any kind -------------------------------
  if to_regclass('admin.platform_provider') is not null
     or exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
                where n.nspname = 'admin' and c.relname = 'platform_provider') then
    raise exception 'POST-CONDITION FAILED: admin.platform_provider still exists.';
  end if;
  if to_regprocedure('admin.fn_provider_organization_id()') is not null
     or exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                where n.nspname = 'admin' and p.proname = 'fn_provider_organization_id') then
    raise exception 'POST-CONDITION FAILED: admin.fn_provider_organization_id still exists.';
  end if;

  -- 3.2 the six authority functions are byte-identical ----------------------
  select count(*) into v_present
  from _ma_rb_pre_definitions h join pg_proc p on p.oid = h.fn_oid;
  if v_present <> 6 then
    raise exception 'POST-CONDITION FAILED: % of 6 baselined authority functions still exist by oid. This rollback must not drop or recreate any of them.', v_present;
  end if;

  select string_agg(h.signature, ', ') into v_changed
  from _ma_rb_pre_definitions h
  join pg_proc p on p.oid = h.fn_oid
  where md5(pg_get_functiondef(p.oid)) <> h.definition_hash;
  if v_changed is not null then
    raise exception 'POST-CONDITION FAILED: this rollback must change no authorization behaviour, but these function definitions differ: %', v_changed;
  end if;

  -- 3.3 admin.organization is untouched -------------------------------------
  -- ⚠️ ON DELETE RESTRICT MEANS THE FK COULD NEVER HAVE DELETED A ROW, but the FK is
  --    gone now and the assertion costs one hash. Row count, identity, codes, parents
  --    and status all compared.
  select * into v_pre from _ma_rb_pre_organization;

  if (select count(*) from admin.organization) <> v_pre.org_row_count then
    raise exception 'POST-CONDITION FAILED: admin.organization row count changed from % to %. This rollback must not touch admin.organization.',
      v_pre.org_row_count, (select count(*) from admin.organization);
  end if;

  if (select md5(string_agg(o.organization_id || ':' || o.organization_code || ':' ||
                            coalesce(o.parent_organization_id::text,'-') || ':' || o.status,
                            '|' order by o.organization_id))
        from admin.organization o) <> v_pre.org_identity_hash then
    raise exception 'POST-CONDITION FAILED: admin.organization identity (id/code/parent/status) changed during this rollback.';
  end if;

  -- 3.4 the string identity this database falls back to still resolves ------
  -- ⚠️ THE POINT OF THE WHOLE ROLLBACK. After this transaction, platform authority is
  --    once again anchored solely to the organization_code string match. If that match
  --    no longer resolves, the rollback has left the platform with no administrator --
  --    fail rather than commit it.
  if not exists (select 1 from admin.organization
                 where organization_code = 'DRUTHION_PLATFORM'
                   and parent_organization_id is null
                   and status = true
                   and organization_id = v_pre.designated_org_id) then
    raise exception 'POST-CONDITION FAILED: the organization that was designated provider (organization_id %) is no longer the active root carrying organization_code = DRUTHION_PLATFORM. Rolling back would leave platform authority unresolvable.',
      v_pre.designated_org_id;
  end if;

  raise warning 'M-A rolled back. Platform authority is once again anchored ONLY to the editable business code organization_code = ''DRUTHION_PLATFORM'' on organization_id %. Renaming or deactivating that organization through the Organization Hub edit form now revokes every administrator''s authority platform-wide, silently. That is the pre-M-A state, restored exactly.',
    v_pre.designated_org_id;
end $postcondition$;

commit;

-- ============================================================================
-- PostgREST schema reload -- ISSUED HERE, THOUGH THE FORWARD MIGRATION OMITS IT.
--
-- ⚠️ THE ASYMMETRY IS INTENTIONAL, NOT AN INCONSISTENCY.
--
--    Forward: a reload would ADD admin.platform_provider to the schema cache, after
--    which an unauthorized request returns a permission error that confirms the table
--    exists, instead of PGRST205 "could not find the table", which confirms nothing.
--    Not reloading is strictly the quieter posture, and it costs nothing because no
--    client role may reach either object.
--
--    Rollback: the opposite risk applies. Some later migration may have reloaded the
--    cache in the meantime, in which case the cache now names a table that no longer
--    exists, and a request for it would fail with a confusing server-side error rather
--    than a clean 404. Reloading restores "not found", which is both correct and the
--    quietest of the three outcomes.
-- ============================================================================
notify pgrst, 'reload schema';
