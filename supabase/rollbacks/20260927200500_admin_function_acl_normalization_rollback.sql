-- ═══════════════════════════════════════════════════════════════════════════════
-- Rollback for 20260927200500_admin_function_acl_normalization.sql  (M-D)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- WHAT THIS RESTORES
--   The documented pre-M-D EXECUTE posture of the same 21 reviewed functions:
--     PUBLIC   regains EXECUTE on all 21
--     anon     goes back to reaching all 21 through PUBLIC, exactly as before. The
--              3 EXPLICIT anon grants M-D added for RLS compatibility are removed,
--              because anon held none before M-D — leaving them would end with anon MORE
--              explicitly privileged than it started, which is not a rollback
--     authenticated loses the 14 explicit grants M-D added, and goes back to
--              reaching those functions through PUBLIC
--     service_role is untouched, as it was untouched going forward
--
-- ⚠️ THERE IS NO RESTORE-POINT TABLE, AND THERE MUST NOT BE ONE. The forward migration
--    creates no persistent object of any kind. The undo is derivable because the forward
--    change was DETERMINISTIC: the same literal reviewed manifest is repeated below, and
--    the pre_* columns in it ARE the record of the pre-M-D state. An earlier draft
--    recorded undo rows in a table it created at apply time; that architecture is gone.
--    supabase/probes/admin_schema_acl_hardening_verify.sql asserts its absence.
--
-- ⚠️ "RESTORED EXACTLY" MEANS EFFECTIVE PRIVILEGES, NOT THE RAW aclitem[] BYTES, AND THE
--    DIFFERENCE IS WORTH STATING. Once an ACL is materialised it never returns to NULL,
--    and a re-granted entry is APPENDED rather than restored to its old position. So
--        before   =X/postgres postgres=X/postgres service_role=X/postgres
--        after    postgres=X/postgres service_role=X/postgres =X/postgres
--    carries identical privileges in a different textual form. Every assertion below is
--    written on has_function_privilege and aclexplode for that reason. Comparing raw
--    proacl text across a rollback reports a difference that is not one.
--
-- ⚠️ RUNNING THIS RE-OPENS PUBLIC EXECUTE ON 21 FUNCTIONS — and PUBLIC includes
--    anon, so they become callable without a session through PostgREST. All but one are
--    SECURITY DEFINER. Roll back only to reach a known state before re-applying a
--    revised normalisation, never as a fix.
--
-- ⚠️ NOTHING IS DROPPED AND NOTHING CASCADES. No body, policy, table, default privilege
--    or schema is touched, and the closing assertions prove it.
--
-- Pairs with: supabase/migrations/20260927200500_admin_function_acl_normalization.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 0 — Baseline and roles.
-- ═══════════════════════════════════════════════════════════════════════════════
do $roles$
declare v_missing text;
begin
  select string_agg(r, ', ') into v_missing
  from unnest(array['anon','authenticated','service_role']) r
  where not exists (select 1 from pg_roles where rolname = r);
  if v_missing is not null then
    raise exception 'GUARD R0 FAILED: these client roles do not exist: %. Nothing was changed.', v_missing;
  end if;
end $roles$;

create temporary table _md_rb_live on commit drop as
select p.oid                                             as fn_oid,
       p.oid::regprocedure::text                         as signature,
       p.proname                                         as proname,
       p.proowner::regrole::text                         as owner,
       p.prosecdef                                       as secdef,
       left(md5(pg_get_functiondef(p.oid)), 12)          as def_hash,
       coalesce(array_to_string(p.proacl, ' '), '(NULL = PUBLIC EXECUTE)') as raw_acl,
       has_function_privilege('public',        p.oid, 'EXECUTE') as pub_x,
       has_function_privilege('anon',          p.oid, 'EXECUTE') as anon_x,
       has_function_privilege('authenticated', p.oid, 'EXECUTE') as auth_x,
       has_function_privilege('service_role',  p.oid, 'EXECUTE') as svc_x,
       exists (select 1 from aclexplode(p.proacl) a
                where a.grantee = 'authenticated'::regrole
                  and a.privilege_type = 'EXECUTE')      as auth_expl,
       exists (select 1 from aclexplode(p.proacl) a
                where a.grantee = 'anon'::regrole
                  and a.privilege_type = 'EXECUTE')      as anon_expl,
       exists (select 1 from aclexplode(p.proacl) a
                where a.grantee = 'service_role'::regrole
                  and a.privilege_type = 'EXECUTE')      as svc_expl
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.prokind = 'f';

create temporary table _md_rb_surface on commit drop as
select
  (select md5(coalesce(string_agg(
            p.schemaname||'.'||p.tablename||'.'||p.policyname||'|'||p.cmd||'|'||
            array_to_string(p.roles,',')||'|'||coalesce(p.qual,'')||'|'||coalesce(p.with_check,''),
            E'\n' order by p.schemaname, p.tablename, p.policyname), ''))
     from pg_policies p)                                            as policy_hash,
  (select md5(coalesce(string_agg(
            d.defaclrole::regrole::text||'|'||d.defaclobjtype::text||'|'||d.defaclacl::text,
            E'\n' order by d.defaclrole::regrole::text, d.defaclobjtype::text), ''))
     from pg_default_acl d join pg_namespace n on n.oid = d.defaclnamespace
    where n.nspname = 'admin')                                      as default_acl_hash,
  (select md5(coalesce(string_agg(
            n.nspname||'.'||c.relname||'|'||coalesce(c.relacl::text,''),
            E'\n' order by n.nspname, c.relname), ''))
     from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'admin' and c.relkind in ('r','v','m','p','f')) as table_acl_hash,
  (select count(*) from _md_rb_live)                                as fn_count;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 1 — The same reviewed manifest the forward migration used.
--
-- ⚠️ THIS BLOCK IS A VERBATIM COPY OF PART 1 OF THE FORWARD MIGRATION, and it has to
--    stay one. If you edit the manifest there, edit it here in the same commit — the
--    pre_* columns are the ONLY record of what the ACLs looked like before M-D ran.
-- ═══════════════════════════════════════════════════════════════════════════════
create temporary table _md_rb_manifest (
  signature           text    not null,
  classification      text    not null,
  keep_auth           boolean not null,  -- REVIEWED JUDGEMENT
  post_anon_required  boolean not null,  -- REVIEWED JUDGEMENT, from live evidence
  pre_anon_deps       integer not null,  -- anon-reachable policy deps at review time
  pre_pub_x           boolean not null,
  pre_anon            boolean not null,
  pre_auth_x          boolean not null,
  pre_auth_expl       boolean not null,
  pre_anon_expl       boolean not null,
  pre_svc_x           boolean not null,
  pre_svc_expl        boolean not null,
  pre_secdef          boolean not null,
  pre_trigger         boolean not null,
  pre_def_hash        text    not null,
  pre_policy_refs     integer not null,
  pre_raw_acl         text    not null
) on commit drop;

insert into _md_rb_manifest
  (signature, classification, keep_auth, post_anon_required, pre_anon_deps,
   pre_pub_x, pre_anon, pre_auth_x, pre_auth_expl, pre_anon_expl,
   pre_svc_x, pre_svc_expl, pre_secdef, pre_trigger,
   pre_def_hash, pre_policy_refs, pre_raw_acl)
values
  -- RLS_HELPER --------------------------------------------------------------
  ('admin.fn_caller_organization_id()',                                           'RLS_HELPER',        true,  false, 0,  true,  true,  true,  false, false, true,  true,  false, false, '7741fbe5f034', 6,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_can_access_organization(bigint)',                                    'RLS_HELPER',        true,  true,  3,  true,  true,  true,  false, false, true,  true,  true,  false, 'ae6d62d2e135', 9,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_can_create_organization(bigint)',                                    'RLS_HELPER',        true,  false, 0,  true,  true,  true,  false, false, true,  true,  true,  false, '6f86c7c7ac4a', 1,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_can_create_role(bigint,bigint)',                                     'RLS_HELPER',        true,  false, 0,  true,  true,  true,  false, false, true,  true,  true,  false, '6d144449824b', 2,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_can_delete_organization(bigint)',                                    'RLS_HELPER',        true,  false, 0,  true,  true,  true,  false, false, true,  true,  true,  false, 'f62c376d2eaa', 1,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_can_manage_role(bigint,text)',                                       'RLS_HELPER',        true,  false, 0,  true,  true,  true,  false, false, true,  true,  true,  false, '406bc4825fa5', 2,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_can_manage_role_interface_privilege(bigint,text)',                   'RLS_HELPER',        true,  false, 0,  true,  true,  true,  false, false, true,  true,  true,  false, '55398c5f6b1e', 3,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_can_manage_user_organization(bigint,text)',                          'RLS_HELPER',        true,  false, 0,  true,  true,  true,  false, false, true,  true,  true,  false, '32925197bfea', 6,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_can_update_organization(bigint,bigint)',                             'RLS_HELPER',        true,  false, 0,  true,  true,  true,  false, false, true,  true,  true,  false, '51edacd09550', 1,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_can_view_role(bigint)',                                              'RLS_HELPER',        true,  true,  1,  true,  true,  true,  false, false, true,  true,  true,  false, 'fe4e1d0d2499', 1,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_can_view_role_interface_privilege(bigint)',                          'RLS_HELPER',        true,  true,  1,  true,  true,  true,  false, false, true,  true,  true,  false, '8d54d469fed3', 1,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_is_valid_role_interface(bigint,bigint)',                             'RLS_HELPER',        true,  false, 0,  true,  true,  true,  false, false, true,  true,  true,  false, '8adf2be84550', 2,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_is_valid_user_organization(bigint,bigint)',                          'RLS_HELPER',        true,  false, 0,  true,  true,  true,  false, false, true,  true,  true,  false, 'eed16dd07dea', 2,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  -- AUTHENTICATED_RPC -------------------------------------------------------
  ('admin.fn_create_role_and_assign(bigint,bigint,text,text,text,jsonb,bigint[])', 'AUTHENTICATED_RPC', true,  false, 0,  true,  true,  true,  false, false, true,  true,  true,  false, 'ce418941b22b', 0,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  -- TRIGGER_ONLY ------------------------------------------------------------
  ('admin.fn_cleanup_membership_access()',                                        'TRIGGER_ONLY',      false, false, 0,  true,  true,  true,  false, false, true,  true,  true,  true,  'c591dcf7035b', 0,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_protect_organization_hierarchy()',                                   'TRIGGER_ONLY',      false, false, 0,  true,  true,  true,  false, false, true,  true,  true,  true,  'ac78cf7b754a', 0,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_protect_role_scope()',                                               'TRIGGER_ONLY',      false, false, 0,  true,  true,  true,  false, false, true,  true,  true,  true,  '7bf9e607fc26', 0,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_protect_user_organization()',                                        'TRIGGER_ONLY',      false, false, 0,  true,  true,  true,  false, false, true,  true,  true,  true,  '83ac22b32bf7', 0,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_validate_primary_organization_consistency()',                        'TRIGGER_ONLY',      false, false, 0,  true,  true,  true,  false, false, true,  true,  true,  true,  '9c43342ecdc5', 0,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_validate_role_interface_privilege()',                                'TRIGGER_ONLY',      false, false, 0,  true,  true,  true,  false, false, true,  true,  true,  true,  '7c5e1319447a', 0,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_validate_user_role_assignment()',                                    'TRIGGER_ONLY',      false, false, 0,  true,  true,  true,  false, false, true,  true,  true,  true,  '9cb7dd338100', 0,   '=X/postgres postgres=X/postgres service_role=X/postgres')
;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 2 — Guards.
-- ═══════════════════════════════════════════════════════════════════════════════
do $guard$
declare v_bad text; v_n int;
begin
  ------------------------------------------------------------------- R1  present
  -- ⚠️ CHECKED UP FRONT SO THE REPLAY IS ALL-OR-NOTHING. A function dropped since M-D
  --    ran would fail the loop halfway, leaving some ACLs restored and some not.
  select string_agg(m.signature, ', ' order by m.signature) into v_bad
  from _md_rb_manifest m where to_regprocedure(m.signature) is null;
  if v_bad is not null then
    raise exception 'GUARD R1 FAILED: these functions no longer exist: %. This rollback will not partially restore. Nothing was changed.', v_bad;
  end if;

  ------------------------------------------------------------------- R2  in effect
  -- ⚠️ REFUSE RATHER THAN NO-OP. If PUBLIC already holds EXECUTE, M-D is not in effect —
  --    it was rolled back already, or something re-granted PUBLIC — and replaying would
  --    report success for work it did not do.
  select string_agg(q.x, '; ') into v_bad from (
    select l.signature || ' [pub=' || l.pub_x::text
           || ' anon=' || l.anon_x::text || '/' || l.anon_expl::text
           || ' auth=' || l.auth_x::text || '/' || l.auth_expl::text
           || ', expected pub=false anon=' || m.post_anon_required::text
           || ' auth=' || m.keep_auth::text || ']' as x
    from _md_rb_manifest m join _md_rb_live l on l.signature = m.signature
    where l.pub_x
       or l.anon_x    is distinct from m.post_anon_required
       or l.anon_expl is distinct from m.post_anon_required
       or l.auth_x    is distinct from m.keep_auth
       or l.auth_expl is distinct from m.keep_auth
    order by l.signature) q;
  if v_bad is not null then
    raise exception 'GUARD R2 FAILED: the database is not in the post-M-D state: %. Nothing was changed.', v_bad;
  end if;

  ------------------------------------------------------------------- R3  advisory
  -- ⚠️ A CHANGED BODY DOES NOT BLOCK AN ACL RESTORE, but it does mean the classification
  --    that justified the grant is older than the function. Said out loud, not enforced.
  select string_agg(l.signature, ', ' order by l.signature) into v_bad
  from _md_rb_manifest m join _md_rb_live l on l.signature = m.signature
  where l.def_hash <> m.pre_def_hash;
  if v_bad is not null then
    raise warning 'These function bodies changed since the manifest was reviewed: %. Their ACLs are still restored exactly; re-review before re-applying M-D.', v_bad;
  end if;

  select count(*) into v_n from _md_rb_manifest;
  raise notice 'Guards passed: % function(s) to restore.', v_n;
end $guard$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 3 — Restore.
--
-- ⚠️ GRANT PUBLIC BEFORE REVOKING authenticated, mirroring the forward migration's
--    ordering so that no policy helper is momentarily reachable by neither.
--
-- ⚠️ anon IS NOT GRANTED ANYTHING. Preflight P4 in the forward migration asserted that
--    anon never held an explicit grant; restoring PUBLIC restores anon's access exactly.
--    An explicit `grant … to anon` here would leave the database MORE open than it was
--    before M-D and would not be a rollback.
-- ═══════════════════════════════════════════════════════════════════════════════
do $restore$
declare r record; v_g int := 0; v_r int := 0;
begin
  for r in select signature, pre_pub_x, pre_auth_expl, pre_anon_expl
           from _md_rb_manifest order by signature
  loop
    -- ⚠️ RESTORE THE DOCUMENTED STATE, DO NOT INVERT THE FORWARD ACTIONS. Those are not
    --    the same thing. A function that ALREADY carried an explicit authenticated grant
    --    before M-D ran received a no-op grant going forward; blindly revoking
    --    authenticated on the way back would leave it LESS privileged than it started,
    --    and the rollback would have introduced a regression of its own. The pre_* columns
    --    are the authority for every role, one role at a time.
    if r.pre_pub_x then
      execute format('grant execute on function %s to public', r.signature);
      v_g := v_g + 1;
    else
      execute format('revoke execute on function %s from public', r.signature);
    end if;

    if r.pre_auth_expl then
      execute format('grant execute on function %s to authenticated', r.signature);
    else
      execute format('revoke execute on function %s from authenticated', r.signature);
      v_r := v_r + 1;
    end if;

    -- anon regains access through PUBLIC, exactly as it had it. An explicit grant is
    -- issued only where the manifest records one, which on the reviewed set is nowhere.
    if r.pre_anon_expl then
      execute format('grant execute on function %s to anon', r.signature);
    else
      execute format('revoke execute on function %s from anon', r.signature);
    end if;
  end loop;
  raise notice 'Restored: % PUBLIC grant(s), % explicit authenticated grant(s) removed.', v_g, v_r;
end $restore$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 4 — Closing assertions.
-- ═══════════════════════════════════════════════════════════════════════════════
do $post$
declare v_pre record; v_bad text; v_n int;
begin
  create temporary table _md_rb_post on commit drop as
  select p.oid::regprocedure::text                         as signature,
         p.proowner::regrole::text                         as owner,
         p.prosecdef                                       as secdef,
         left(md5(pg_get_functiondef(p.oid)), 12)          as def_hash,
         coalesce(array_to_string(p.proacl, ' '), '(NULL = PUBLIC EXECUTE)') as raw_acl,
         has_function_privilege('public',        p.oid, 'EXECUTE') as pub_x,
         has_function_privilege('anon',          p.oid, 'EXECUTE') as anon_x,
         has_function_privilege('authenticated', p.oid, 'EXECUTE') as auth_x,
         has_function_privilege('service_role',  p.oid, 'EXECUTE') as svc_x,
         exists (select 1 from aclexplode(p.proacl) a
                  where a.grantee = 'authenticated'::regrole
                    and a.privilege_type = 'EXECUTE')      as auth_expl,
         exists (select 1 from aclexplode(p.proacl) a
                  where a.grantee = 'anon'::regrole
                    and a.privilege_type = 'EXECUTE')      as anon_expl,
         exists (select 1 from aclexplode(p.proacl) a
                  where a.grantee = 'service_role'::regrole
                    and a.privilege_type = 'EXECUTE')      as svc_expl
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f';

  -- 4.1 EFFECTIVE privileges equal the documented pre-M-D state ---------------
  -- ⚠️ THIS IS THE ROLLBACK'S CENTRAL CLAIM, and it is asserted on all four roles plus
  --    explicit-grant presence, not on raw proacl text. See the header.
  select string_agg(q.x, '; ') into v_bad from (
    select o.signature
           || ' [pub ' || o.pub_x::text || '≠' || m.pre_pub_x::text
           || ', anon ' || o.anon_x::text || '≠' || m.pre_anon::text
           || ', auth ' || o.auth_x::text || '≠' || m.pre_auth_x::text
           || ', auth_explicit ' || o.auth_expl::text || '≠' || m.pre_auth_expl::text
           || ', anon_explicit ' || o.anon_expl::text || '≠' || m.pre_anon_expl::text
           || ', service_role ' || o.svc_x::text || '≠' || m.pre_svc_x::text
           || ', service_role_explicit ' || o.svc_expl::text || '≠' || m.pre_svc_expl::text
           || '] now: ' || o.raw_acl as x
    from _md_rb_manifest m join _md_rb_post o on o.signature = m.signature
    where o.pub_x     is distinct from m.pre_pub_x
       or o.anon_x    is distinct from m.pre_anon
       or o.auth_x    is distinct from m.pre_auth_x
       or o.auth_expl is distinct from m.pre_auth_expl
       or o.anon_expl is distinct from m.pre_anon_expl
       or o.svc_x     is distinct from m.pre_svc_x
       or o.svc_expl  is distinct from m.pre_svc_expl
    order by o.signature) q;
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: effective privileges do not match the documented pre-M-D state: %', v_bad;
  end if;

  -- 4.2 no function outside the manifest had its ACL touched ------------------
  select string_agg(q.x, '; ') into v_bad from (
    select l.signature || ' (' || l.raw_acl || ' → ' || o.raw_acl || ')' as x
    from _md_rb_live l join _md_rb_post o on o.signature = l.signature
    where not exists (select 1 from _md_rb_manifest m where m.signature = l.signature)
      and l.raw_acl <> o.raw_acl
    order by l.signature) q;
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: the ACL of a function outside the manifest changed: %', v_bad;
  end if;

  -- 4.3 no body, owner, security flag or population change --------------------
  select count(*) into v_n from _md_rb_post;
  if v_n <> (select fn_count from _md_rb_surface) then
    raise exception 'POST-CONDITION FAILED: the number of functions in admin changed during this rollback (% → %).',
                    (select fn_count from _md_rb_surface), v_n;
  end if;
  select string_agg(l.signature, ', ' order by l.signature) into v_bad
  from _md_rb_live l join _md_rb_post o on o.signature = l.signature
  where o.def_hash <> l.def_hash or o.owner <> l.owner or o.secdef is distinct from l.secdef;
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: body, owner or SECURITY DEFINER flag changed on: %', v_bad;
  end if;

  -- 4.4 policies, default privileges and table grants untouched ---------------
  select * into v_pre from _md_rb_surface;
  if (select md5(coalesce(string_agg(
               p.schemaname||'.'||p.tablename||'.'||p.policyname||'|'||p.cmd||'|'||
               array_to_string(p.roles,',')||'|'||coalesce(p.qual,'')||'|'||coalesce(p.with_check,''),
               E'\n' order by p.schemaname, p.tablename, p.policyname), ''))
        from pg_policies p) <> v_pre.policy_hash then
    raise exception 'POST-CONDITION FAILED: an RLS policy changed.';
  end if;
  if (select md5(coalesce(string_agg(
               d.defaclrole::regrole::text||'|'||d.defaclobjtype::text||'|'||d.defaclacl::text,
               E'\n' order by d.defaclrole::regrole::text, d.defaclobjtype::text), ''))
        from pg_default_acl d join pg_namespace n on n.oid = d.defaclnamespace
       where n.nspname = 'admin') <> v_pre.default_acl_hash then
    raise exception 'POST-CONDITION FAILED: ALTER DEFAULT PRIVILEGES changed.';
  end if;
  if (select md5(coalesce(string_agg(
               n.nspname||'.'||c.relname||'|'||coalesce(c.relacl::text,''),
               E'\n' order by n.nspname, c.relname), ''))
        from pg_class c join pg_namespace n on n.oid = c.relnamespace
       where n.nspname = 'admin' and c.relkind in ('r','v','m','p','f')) <> v_pre.table_acl_hash then
    raise exception 'POST-CONDITION FAILED: a table or view grant in admin changed.';
  end if;

  -- 4.5 the earlier D2 boundaries were not reopened ---------------------------
  if has_function_privilege('authenticated','admin.fn_effective_interface_privileges(bigint,bigint)','EXECUTE')
     or has_function_privilege('service_role','admin.fn_effective_interface_privileges(bigint,bigint)','EXECUTE')
     or has_function_privilege('authenticated','admin.fn_impersonation_scope(bigint,bigint,bigint)','EXECUTE')
     or has_function_privilege('service_role','admin.fn_impersonation_scope(bigint,bigint,bigint)','EXECUTE')
     or has_function_privilege('authenticated','admin.fn_provider_organization_id()','EXECUTE')
     or has_function_privilege('service_role','admin.fn_provider_organization_id()','EXECUTE') then
    raise exception 'POST-CONDITION FAILED: an M-A / M-C / M-C1 boundary was reopened by this rollback.';
  end if;

  raise warning 'M-D rolled back. PUBLIC once again holds EXECUTE on % function(s) in admin — and PUBLIC includes anon, so they are callable without a session through PostgREST. All but one are SECURITY DEFINER.',
                (select count(*) from _md_rb_manifest);
end $post$;

commit;

notify pgrst, 'reload schema';
