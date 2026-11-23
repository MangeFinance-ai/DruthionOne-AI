-- ═══════════════════════════════════════════════════════════════════════════════
-- ROLLBACK — 20260927201100  organization application entitlement  (M-H)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- WHAT THIS REMOVES — only the four objects M-H created, in dependency order:
--   trg_protect_organization_application_scope
--   admin.fn_protect_organization_application_scope()
--   admin.fn_effective_organization_application(bigint,bigint)
--   uq_organization_application_organization_application
--
-- ⚠️ NO DATA IS TOUCHED. Not one row is inserted, updated or deleted, and no
--    duplicate is created or removed. The index is dropped; the rows it constrained
--    stay exactly as they are.
--
-- ⚠️ NOTHING ELSE IS RESTORED, BECAUSE M-H CHANGED NOTHING ELSE. No policy, ACL,
--    view, existing function or D1-owned object was modified, so there is nothing
--    to put back. The closing assertion proves the rest of the schema came through
--    byte-identical rather than assuming it.
--
-- WHAT THE PLATFORM LOSES WHEN THIS COMMITS
--   · A descendant can again be actively provisioned an application its tenant root
--     does not hold — no cross-tenant ceiling exists any more.
--   · A globally inactive application can again be actively provisioned.
--   · An organization outside the canonical hierarchy can again hold active rows.
--   · Two rows for the same (organization, application) become possible again: the
--     one-per-organization rule reverts to being application code inside
--     fn_save_organization_application's INSERT branch only, which no other writer
--     goes through — including onboarding and the browser's direct DELETE path.
--   · admin.fn_effective_organization_application disappears, so any caller added
--     after M-H stops resolving. Guard R2 refuses while any routine still calls it.
--
--   Rows already written stay valid and keep working; what is lost is the guarantee
--   about the next write.
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

create temp table _mh_rb_pre on commit drop as
select p.oid::regprocedure::text                                       as signature,
       left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12) as def_hash,
       coalesce(array_to_string(p.proacl, ' '), '(NULL)')              as acl
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.prokind = 'f';

create temp table _mh_rb_pre_rows on commit drop as
select organization_id, application_id, status, is_default from admin.organization_application;

create temp table _mh_rb_pre_pol on commit drop as
select p.polname,
       coalesce(pg_get_expr(p.polqual, p.polrelid), '')      as using_expr,
       coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '') as check_expr
from pg_policy p where p.polrelid = 'admin.organization_application'::regclass;

do $$
declare
  v_eff text := 'admin.fn_effective_organization_application(bigint,bigint)';
  v_grd text := 'admin.fn_protect_organization_application_scope()';
  v_bad text;
  v_txt text;
begin
  -- ── R1. M-H is actually in effect, at its reviewed definitions ────────────
  -- ⚠️ DECLARED-STATE DRIVEN, NOT ACTION-INVERTING. This drops named objects at named
  --    hashes; it does not try to reverse whatever it happens to find.
  select string_agg(q.line, '; ') into v_bad from (
    select e.sig || ' is ' || coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12), 'ABSENT') as line
    from (values (v_eff, '24f5040133fb'), (v_grd, '15126c4ae940')) e(sig, h)
    where to_regprocedure(e.sig) is null
       or left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12) is distinct from e.h
    order by e.sig) q;
  if v_bad is not null then
    raise exception 'ROLLBACK GUARD R1 FAILED: M-H objects are not the reviewed ones: %. M-H is not in effect here.', v_bad;
  end if;

  if not exists (select 1 from pg_trigger
                 where tgrelid = 'admin.organization_application'::regclass
                   and tgname = 'trg_protect_organization_application_scope' and not tgisinternal) then
    raise exception 'ROLLBACK GUARD R1 FAILED: trg_protect_organization_application_scope is not attached.';
  end if;
  if to_regclass('admin.uq_organization_application_organization_application') is null then
    raise exception 'ROLLBACK GUARD R1 FAILED: uq_organization_application_organization_application does not exist.';
  end if;

  -- ── R2. Nothing still calls the effective-entitlement helper ──────────────
  -- ⚠️ COMMENT-STRIPPED AND WORD-BOUNDED. A raw text search would count this
  --    function's own COMMENT ON text and refuse a rollback that is actually safe.
  --    Once a reader is wired to it — M-H1's fn_switch_application fix is the
  --    obvious candidate — dropping it here would break that caller instead.
  select string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text) into v_bad
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f'
    and p.proname <> 'fn_effective_organization_application'
    and regexp_replace(regexp_replace(pg_get_functiondef(p.oid), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g')
        ~ '\mfn_effective_organization_application\M';
  if v_bad is not null then
    raise exception 'ROLLBACK GUARD R2 FAILED: these routines still call fn_effective_organization_application: %. Roll their migration back first.', v_bad;
  end if;

  -- ── R3. Report what dropping the unique index re-permits ──────────────────
  -- Not a refusal. There cannot be duplicates while the index stands; this states
  -- plainly that nothing will stop them afterwards.
  select count(*)::text into v_txt from admin.organization_application;
  raise notice 'Guards passed. % provisioning row(s) present, all unique by (organization_id, application_id) while the index stands; after this commits nothing enforces that but fn_save_organization_application''s own INSERT branch.', v_txt;
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- DROP — trigger first, then its function, then the helper, then the index.
-- ═══════════════════════════════════════════════════════════════════════════════
drop trigger trg_protect_organization_application_scope on admin.organization_application;

drop function admin.fn_protect_organization_application_scope();

drop function admin.fn_effective_organization_application(bigint,bigint);

drop index admin.uq_organization_application_organization_application;

do $$
declare
  v_bad text;
  v_n   integer;
begin
  -- Every M-H object is gone.
  if to_regprocedure('admin.fn_effective_organization_application(bigint,bigint)') is not null
     or to_regprocedure('admin.fn_protect_organization_application_scope()') is not null then
    raise exception 'ROLLBACK POST-CONDITION FAILED: an M-H function still exists.';
  end if;
  if exists (select 1 from pg_trigger
             where tgrelid = 'admin.organization_application'::regclass
               and tgname = 'trg_protect_organization_application_scope') then
    raise exception 'ROLLBACK POST-CONDITION FAILED: the M-H trigger still exists.';
  end if;
  if to_regclass('admin.uq_organization_application_organization_application') is not null then
    raise exception 'ROLLBACK POST-CONDITION FAILED: the M-H unique index still exists.';
  end if;

  -- ⚠️ AND NOTHING ELSE MOVED. The whole schema, not a list of things to watch.
  select string_agg(q.line, '; ') into v_bad from (
    select a.signature || ' (' || b.def_hash || ' -> ' || a.def_hash || ')' as line
    from _mh_rb_pre b
    join (select p.oid::regprocedure::text as signature,
                 left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12) as def_hash,
                 coalesce(array_to_string(p.proacl, ' '), '(NULL)') as acl
          from pg_proc p join pg_namespace n on n.oid = p.pronamespace
          where n.nspname = 'admin' and p.prokind = 'f') a on a.signature = b.signature
    where a.def_hash is distinct from b.def_hash or a.acl is distinct from b.acl
    order by a.signature) q;
  if v_bad is not null then
    raise exception 'ROLLBACK POST-CONDITION FAILED: definitions or ACLs changed that this rollback does not touch: %', v_bad;
  end if;

  select string_agg(q.line, '; ') into v_bad from (
    select coalesce(a.polname, b.polname) as line
    from (select p.polname,
                 coalesce(pg_get_expr(p.polqual, p.polrelid), '')      as using_expr,
                 coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '') as check_expr
          from pg_policy p where p.polrelid = 'admin.organization_application'::regclass) a
    full join _mh_rb_pre_pol b on b.polname = a.polname
    where a.using_expr is distinct from b.using_expr or a.check_expr is distinct from b.check_expr
    order by 1) q;
  if v_bad is not null then
    raise exception 'ROLLBACK POST-CONDITION FAILED: RLS policy/policies changed: %', v_bad;
  end if;

  -- No data change.
  select count(*) into v_n from (
    (select organization_id, application_id, status, is_default from admin.organization_application
     except all select organization_id, application_id, status, is_default from _mh_rb_pre_rows)
    union all
    (select organization_id, application_id, status, is_default from _mh_rb_pre_rows
     except all select organization_id, application_id, status, is_default from admin.organization_application)) d;
  if v_n <> 0 then
    raise exception 'ROLLBACK POST-CONDITION FAILED: % provisioning row(s) differ. This rollback must not write data.', v_n;
  end if;

  raise warning 'M-H rolled back. Application entitlement is no longer structurally bounded: a descendant can again be actively provisioned an application its tenant root does not hold, a globally inactive application can again be provisioned, organizations outside the canonical hierarchy can again hold active rows, and duplicate (organization_id, application_id) rows become possible again for every writer except fn_save_organization_application''s INSERT branch. No row was changed.';
end $$;

commit;

notify pgrst, 'reload schema';
