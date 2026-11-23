-- ═══════════════════════════════════════════════════════════════════════════════
-- Rollback for 20260927200700_organization_hierarchy_write_safety.sql  (M-F)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- WHAT THIS RESTORES
--   admin.fn_protect_organization_hierarchy()   3cbdc4c75c41 → ac78cf7b754a
--   the trigger's original event list           parent_organization_id, status → parent_organization_id
--   and DROPs admin.fn_tenant_root_organization_id(bigint), which M-F created and
--   nothing else uses.
--
-- ⚠️ RUNNING THIS RESTORES EVERY HOLE M-F CLOSED, and they are not small. Afterwards a
--    Platform Administrator can again reparent or deactivate the provider organization —
--    which revokes every administrator's authority platform-wide, including their own,
--    with no path back through the UI — move a subtree between customer tenants, promote
--    a descendant to a tenant root, and create a multi-node cycle. Two concurrent
--    opposite moves can once more commit a cycle that either check alone would reject.
--    Roll back to reach a known state before re-applying a revised M-F, never as a fix.
--
-- ⚠️ THE ONE DROP IN THIS FILE IS A FUNCTION M-F CREATED, and PART 1 refuses unless it
--    is still exactly the one M-F wrote and nothing has come to depend on it. The
--    trigger is dropped and recreated because an event list cannot be altered; that
--    costs nothing, since a trigger carries no ACL and no body of its own.
--
-- ⚠️ NOTHING ELSE IS TOUCHED. No policy, no ACL on any pre-existing function, no table,
--    no default privilege, no organization row, no provider marker, and no D1-owned
--    object. PART 3 hashes all of it before and after and compares.
--
-- Pairs with: supabase/migrations/20260927200700_organization_hierarchy_write_safety.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 0 — Baseline.
-- ═══════════════════════════════════════════════════════════════════════════════
create temporary table _mf_live on commit drop as
select p.oid                                          as fn_oid,
       p.oid::regprocedure::text                      as signature,
       p.proowner::regrole::text                      as owner,
       p.prosecdef                                    as secdef,
       p.provolatile                                  as volatility,
       array_to_string(coalesce(p.proconfig,'{}'),',') as config,
       -- canonical, line-ending-normalised hash: these files are pasted into the
       -- Supabase SQL Editor, where CRLF can appear in transit. Same expression as M-E.
       left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')),12) as def_hash,
       coalesce(array_to_string(p.proacl,' '),'(NULL = PUBLIC EXECUTE)') as raw_acl
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.prokind = 'f';

create temporary table _mf_surface on commit drop as
select
  (select md5(coalesce(string_agg(
            p.schemaname||'.'||p.tablename||'.'||p.policyname||'|'||p.cmd||'|'||
            array_to_string(p.roles,',')||'|'||coalesce(p.qual,'')||'|'||coalesce(p.with_check,''),
            E'\n' order by p.schemaname, p.tablename, p.policyname), '')) from pg_policies p) as policy_hash,
  (select count(*) from pg_policies)                                                          as policy_count,
  (select md5(coalesce(string_agg(l.signature||'|'||l.raw_acl, E'\n' order by l.signature), ''))
     from _mf_live l)                                                                         as fn_acl_hash,
  (select count(*) from _mf_live)                                                             as fn_count,
  (select md5(coalesce(string_agg(
            d.defaclrole::regrole::text||'|'||d.defaclobjtype::text||'|'||d.defaclacl::text, E'\n'
            order by d.defaclrole::regrole::text, d.defaclobjtype::text), ''))
     from pg_default_acl d join pg_namespace n on n.oid = d.defaclnamespace
    where n.nspname='admin')                                                                  as default_acl_hash,
  (select md5(coalesce(string_agg(
            n.nspname||'.'||c.relname||'|'||coalesce(c.relacl::text,''), E'\n' order by n.nspname, c.relname), ''))
     from pg_class c join pg_namespace n on n.oid=c.relnamespace
    where n.nspname='admin' and c.relkind in ('r','v','m','p','f'))                           as table_acl_hash,
  (select count(*) from admin.platform_provider)                                              as marker_rows,
  (select organization_id from admin.platform_provider)                                       as provider_org_id,
  (select count(*) from admin.organization)                                                   as org_count;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 1 — Guards.
-- ═══════════════════════════════════════════════════════════════════════════════
do $guard$
declare v_bad text; v_def text; v_n int;
begin
  -- R1 ── M-F must actually be in effect --------------------------------------
  -- ⚠️ REFUSE RATHER THAN NO-OP. Restoring on top of a body this rollback does not
  --    recognise would discard whatever replaced it and report success for it.
  select l.def_hash into v_bad from _mf_live l
  where l.signature = 'admin.fn_protect_organization_hierarchy()';
  if v_bad is null then
    raise exception 'GUARD R1 FAILED: admin.fn_protect_organization_hierarchy() does not exist. Nothing was changed.';
  end if;
  if v_bad <> '3cbdc4c75c41' then
    raise exception 'GUARD R1 FAILED: the hierarchy trigger function is % , not the post-M-F 3cbdc4c75c41. M-F is not in effect here, or something replaced it afterwards. Nothing was changed.', v_bad;
  end if;

  select pg_get_triggerdef(t.oid) into v_def from pg_trigger t
  where t.tgrelid='admin.organization'::regclass
    and t.tgname='trg_protect_organization_hierarchy' and not t.tgisinternal;
  if v_def is null or v_def !~ 'BEFORE UPDATE OF parent_organization_id, status ON admin\.organization' then
    raise exception 'GUARD R1 FAILED: the trigger is not in the post-M-F shape: %. Nothing was changed.', coalesce(v_def,'(missing)');
  end if;

  -- R2 ── the helper must be the one M-F created ------------------------------
  select l.def_hash into v_bad from _mf_live l
  where l.signature = 'admin.fn_tenant_root_organization_id(bigint)';
  if v_bad is null then
    raise exception 'GUARD R2 FAILED: admin.fn_tenant_root_organization_id(bigint) does not exist; M-F is not cleanly in effect. Nothing was changed.';
  end if;
  if v_bad <> 'c18594894495' then
    raise exception 'GUARD R2 FAILED: the helper is % , not the M-F c18594894495. It was modified after M-F and this rollback will not drop an object it does not recognise. Nothing was changed.', v_bad;
  end if;

  -- R3 ── nothing outside M-F may depend on the helper ------------------------
  -- ⚠️ IT IS ABOUT TO BE DROPPED. The trigger function is the only intended caller;
  --    anything else would break silently, so it is named and the rollback stops.
  select string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text) into v_bad
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f'
    and p.proname not in ('fn_tenant_root_organization_id','fn_protect_organization_hierarchy')
    and regexp_replace(regexp_replace(p.prosrc,'/\*.*?\*/',' ','gs'),'--[^'||chr(10)||']*',' ','g')
        ~ '\mfn_tenant_root_organization_id\M';
  if v_bad is not null then
    raise exception 'GUARD R3 FAILED: these routines consume fn_tenant_root_organization_id and would break if it were dropped: %. Nothing was changed.', v_bad;
  end if;
  select count(*) into v_n from pg_depend d
  where d.refobjid = to_regprocedure('admin.fn_tenant_root_organization_id(bigint)')
    and d.refclassid = 'pg_proc'::regclass
    and d.deptype <> 'i'
    and not (d.classid='pg_proc'::regclass and d.objid = to_regprocedure('admin.fn_tenant_root_organization_id(bigint)'));
  if v_n > 0 then
    raise exception 'GUARD R3 FAILED: % catalog dependency(ies) on the helper. Nothing was changed.', v_n;
  end if;

  raise notice 'Guards passed: M-F is in effect and the helper is unreferenced.';
end $guard$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 2 — Restore.
--
-- ⚠️ THE FUNCTION BODY BELOW IS THE PRE-M-F LIVE TEXT, VERBATIM. Its normalised hash
--    is ac78cf7b754a and PART 3 requires exactly that. It is not a reconstruction
--    from a description; a reconstruction would be a different function that happened
--    to behave similarly.
-- ═══════════════════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION admin.fn_protect_organization_hierarchy()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'admin', 'pg_temp'
AS $function$
BEGIN

    IF NEW.parent_organization_id
       IS DISTINCT FROM
       OLD.parent_organization_id
    THEN

        IF NOT admin.fn_is_confirmed_administrator() THEN

            RAISE EXCEPTION
                'Only a Platform Administrator may change an organization parent.';

        END IF;

    END IF;


    -- Prevent self-parenting even for Platform Root.
    IF NEW.parent_organization_id = NEW.organization_id THEN

        RAISE EXCEPTION
            'An organization cannot be its own parent.';

    END IF;


    RETURN NEW;

END;
$function$;

-- the original event list, restored exactly
drop trigger if exists trg_protect_organization_hierarchy on admin.organization;

create trigger trg_protect_organization_hierarchy
  before update of parent_organization_id on admin.organization
  for each row
  execute function admin.fn_protect_organization_hierarchy();

-- the helper existed only to serve M-F
drop function if exists admin.fn_tenant_root_organization_id(bigint);

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 3 — Closing assertions.
-- ═══════════════════════════════════════════════════════════════════════════════
do $post$
declare v_pre record; v_bad text; v_def text; v_n int;
begin
  create temporary table _mf_rb_post on commit drop as
  select p.oid::regprocedure::text as signature,
         left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')),12) as def_hash,
         coalesce(array_to_string(p.proacl,' '),'(NULL = PUBLIC EXECUTE)') as raw_acl
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f';

  -- 3.1 the exact pre-M-F body is back ---------------------------------------
  select o.def_hash into v_bad from _mf_rb_post o
  where o.signature='admin.fn_protect_organization_hierarchy()';
  if v_bad is distinct from 'ac78cf7b754a' then
    raise exception 'POST-CONDITION FAILED: fn_protect_organization_hierarchy is % , not the pre-M-F ac78cf7b754a.', coalesce(v_bad,'(missing)');
  end if;

  -- 3.2 the exact original trigger is back ------------------------------------
  select pg_get_triggerdef(t.oid) into v_def from pg_trigger t
  where t.tgrelid='admin.organization'::regclass
    and t.tgname='trg_protect_organization_hierarchy' and not t.tgisinternal;
  if v_def is null
     or v_def !~ 'BEFORE UPDATE OF parent_organization_id ON admin\.organization'
     or v_def ~  'parent_organization_id, status'
     or v_def !~ 'FOR EACH ROW'
     or v_def !~ 'EXECUTE FUNCTION admin\.fn_protect_organization_hierarchy\(\)' then
    raise exception 'POST-CONDITION FAILED: the restored trigger is not the original: %', coalesce(v_def,'(missing)');
  end if;

  -- 3.3 the helper is gone ----------------------------------------------------
  if to_regprocedure('admin.fn_tenant_root_organization_id(bigint)') is not null then
    raise exception 'POST-CONDITION FAILED: fn_tenant_root_organization_id still exists.';
  end if;

  -- 3.4 every other function is byte-identical, ACLs included -----------------
  select string_agg(l.signature||' ('||l.def_hash||' → '||o.def_hash||')', '; ' order by l.signature) into v_bad
  from _mf_live l join _mf_rb_post o on o.signature = l.signature
  where l.def_hash <> o.def_hash
    and l.signature <> 'admin.fn_protect_organization_hierarchy()';
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: a function outside M-F''s scope changed: %', v_bad;
  end if;
  select string_agg(l.signature||' ('||l.raw_acl||' → '||o.raw_acl||')', '; ' order by l.signature) into v_bad
  from _mf_live l join _mf_rb_post o on o.signature = l.signature
  where l.raw_acl <> o.raw_acl;
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: a function ACL changed during rollback: %', v_bad;
  end if;
  if (select count(*) from _mf_rb_post) <> (select fn_count from _mf_surface) - 1 then
    raise exception 'POST-CONDITION FAILED: admin holds % function(s); exactly one (the helper) should have been removed.',
                    (select count(*) from _mf_rb_post);
  end if;

  -- 3.5 policies, default privileges, table grants, rows, marker -------------
  select * into v_pre from _mf_surface;
  if (select count(*) from pg_policies) <> v_pre.policy_count
     or (select md5(coalesce(string_agg(
            p.schemaname||'.'||p.tablename||'.'||p.policyname||'|'||p.cmd||'|'||
            array_to_string(p.roles,',')||'|'||coalesce(p.qual,'')||'|'||coalesce(p.with_check,''),
            E'\n' order by p.schemaname,p.tablename,p.policyname),'')) from pg_policies p) <> v_pre.policy_hash then
    raise exception 'POST-CONDITION FAILED: an RLS policy changed.';
  end if;
  if (select md5(coalesce(string_agg(
            d.defaclrole::regrole::text||'|'||d.defaclobjtype::text||'|'||d.defaclacl::text, E'\n'
            order by d.defaclrole::regrole::text, d.defaclobjtype::text),''))
        from pg_default_acl d join pg_namespace n on n.oid=d.defaclnamespace
       where n.nspname='admin') <> v_pre.default_acl_hash then
    raise exception 'POST-CONDITION FAILED: ALTER DEFAULT PRIVILEGES changed.';
  end if;
  if (select md5(coalesce(string_agg(
            n.nspname||'.'||c.relname||'|'||coalesce(c.relacl::text,''), E'\n' order by n.nspname,c.relname),''))
        from pg_class c join pg_namespace n on n.oid=c.relnamespace
       where n.nspname='admin' and c.relkind in ('r','v','m','p','f')) <> v_pre.table_acl_hash then
    raise exception 'POST-CONDITION FAILED: a table or view grant in admin changed.';
  end if;
  if (select count(*) from admin.organization) <> v_pre.org_count then
    raise exception 'POST-CONDITION FAILED: the number of organizations changed. This rollback writes no rows.';
  end if;
  if (select count(*) from admin.platform_provider) <> v_pre.marker_rows
     or (select organization_id from admin.platform_provider) is distinct from v_pre.provider_org_id then
    raise exception 'POST-CONDITION FAILED: the provider marker changed.';
  end if;

  raise warning 'M-F rolled back. The provider organization can again be reparented or deactivated by a Platform Administrator -- which revokes every administrator''s authority platform-wide, with no path back through the UI -- subtrees can again be moved between customer tenants, descendants promoted to tenant roots, multi-node cycles created, and two concurrent opposite moves can once more commit a cycle. That is the pre-M-F state, restored exactly.';
end $post$;

commit;

notify pgrst, 'reload schema';
