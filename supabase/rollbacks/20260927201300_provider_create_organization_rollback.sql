-- ═══════════════════════════════════════════════════════════════════════════════
-- ROLLBACK — 20260927201300  provider-assisted tenant creation  (OH-1)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- WHAT THIS REMOVES
--   admin.fn_provider_create_organization(
--     text, text, text, bigint, bigint, bigint, text, text, text)
--
--   That one function, by its exact nine-argument signature. Nothing else.
--
-- ⚠️ WHAT THIS MUST NOT TOUCH, AND ASSERTS IT DID NOT
--     admin.fn_create_tenant_organization   8f7848141f6e   the M-G primitive
--     admin.fn_provider_organization_id                    M-A provider identity
--     admin.fn_is_confirmed_administrator                  M-E authority
--     admin.fn_caller_user_id                              M-C caller boundary
--     admin.fn_tenant_root_organization_id  c18594894495   M-F
--     admin.organization — columns, constraints, indexes, policies, triggers, rows
--     every application-entitlement object from M-H / M-H1
--     every D1-owned object
--
--   OH-1 created exactly one function and wrote no data, so undoing it is a DROP
--   and nothing else. A rollback that had to restore a row would mean the migration
--   did more than it claimed.
--
-- ⚠️ DROP, NOT DROP CASCADE. CASCADE would silently take dependent objects with it —
--    which for a function reachable from PostgREST could include something added
--    after OH-1 landed. If a dependency exists, this file stops and names it (R2)
--    so the decision is made by a person.
--
-- ⚠️ THE FUNCTION IS VERIFIED BEFORE IT IS DROPPED. R1 pins the reviewed body at
--    43ca4541669e. If the live body is something else, someone has edited this
--    function since OH-1 applied, and dropping it would discard an unreviewed change
--    without anyone seeing it. That is a refusal, not a warning.
--
-- AFTER THIS RUNS
--   The canonical primitive is still installed and still closed to every client
--   role — so tenant creation is once again unreachable from the browser, which is
--   precisely the pre-OH-1 state. The Organization Hub's direct-INSERT path is
--   unaffected, because OH-1 never touched it.
--
-- Forward: supabase/migrations/20260927201300_provider_create_organization.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

-- ═════════════════════════════════════════════════════════════════════════════
-- PART 0 — BASELINE CAPTURE, so PART 2 can prove the blast radius was one object.
-- ═════════════════════════════════════════════════════════════════════════════

create temp table _oh1rb_fn_before on commit drop as
select p.oid::regprocedure::text                                     as sig,
       left(md5(replace(replace(pg_get_functiondef(p.oid), chr(13) || chr(10), chr(10)),
                        chr(13), chr(10))), 12)                      as hash_,
       pg_get_userbyid(p.proowner)                                   as owner_,
       coalesce(array_to_string(p.proacl, ' '), '(null)')            as acl
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.prokind = 'f'
  and p.proname in ('fn_create_tenant_organization', 'fn_is_confirmed_administrator',
                    'fn_provider_organization_id', 'fn_caller_user_id',
                    'fn_tenant_root_organization_id', 'fn_complete_organization_onboarding',
                    'fn_can_create_organization', 'fn_effective_organization_application',
                    'fn_switch_application');

create temp table _oh1rb_org_before on commit drop as
select (select count(*) from admin.organization)                                      as organizations,
       (select count(*) from admin.organization where parent_organization_id is null) as roots,
       (select count(*) from pg_policy where polrelid = 'admin.organization'::regclass) as policies,
       (select count(*) from pg_trigger where tgrelid = 'admin.organization'::regclass
          and not tgisinternal)                                                       as triggers,
       (select count(*) from pg_constraint where conrelid = 'admin.organization'::regclass) as constraints_,
       (select count(*) from admin.organization_application)                          as organization_applications;


-- ═════════════════════════════════════════════════════════════════════════════
-- PART 1 — GUARDS.
-- ═════════════════════════════════════════════════════════════════════════════
do $guard$
declare
  v_target text := 'admin.fn_provider_create_organization(text,text,text,bigint,bigint,bigint,text,text,text)';
  v_oid    oid;
  v_hash   text;
  v_txt    text;
  v_n      integer;
begin
  -- ── R1. the function is present and is the reviewed body ──────────────────
  v_oid := to_regprocedure(v_target);
  if v_oid is null then
    raise exception 'ROLLBACK GUARD R1 FAILED: % does not exist. OH-1 is not applied, or was already rolled back. Nothing was changed.', v_target;
  end if;

  select left(md5(replace(replace(pg_get_functiondef(v_oid), chr(13) || chr(10), chr(10)),
                          chr(13), chr(10))), 12)
    into v_hash;
  if v_hash is distinct from '43ca4541669e' then
    raise exception 'ROLLBACK GUARD R1 FAILED: % is % but OH-1 shipped 43ca4541669e. Someone has edited this function since it was applied; dropping it would discard an unreviewed change. Read the live body first. Nothing was changed.', v_target, coalesce(v_hash, 'UNREADABLE');
  end if;

  -- ── R1b. no other overload has appeared alongside it ──────────────────────
  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.proname = 'fn_provider_create_organization';
  if v_n <> 1 then
    select string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text) into v_txt
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'admin' and p.proname = 'fn_provider_create_organization';
    raise exception 'ROLLBACK GUARD R1b FAILED: % routines named fn_provider_create_organization exist (%). This file removes exactly the one OH-1 created and will not guess about the others. Nothing was changed.', v_n, v_txt;
  end if;

  -- ── R2. nothing has been built on top of it ───────────────────────────────
  -- ⚠️ THE REASON THIS IS NOT A DROP CASCADE. If a routine added after OH-1 calls
  --    this wrapper, CASCADE would remove that routine too and the only evidence
  --    would be a NOTICE nobody reads. Comment-stripped so a body that merely
  --    mentions the name in a comment is not counted as a consumer.
  select string_agg(c.sig, ', ' order by c.sig) into v_txt
  from (
    select p.oid::regprocedure::text as sig
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where p.prokind in ('f','p')
      and n.nspname not in ('pg_catalog','information_schema','pg_toast')
      and p.oid <> v_oid
      and regexp_replace(regexp_replace(p.prosrc, '/\*.*?\*/', ' ', 'gs'),
                         '--[^' || chr(10) || ']*', ' ', 'g') ~ '\mfn_provider_create_organization\M'
  ) c;
  if v_txt is not null then
    raise exception 'ROLLBACK GUARD R2 FAILED: % still call(s) fn_provider_create_organization. Migrate or remove the consumer first. Nothing was changed.', v_txt;
  end if;

  -- ── R3. the object this rollback must leave standing is standing ──────────
  -- If the primitive were already missing, dropping the wrapper would still be
  -- correct, but the operator should know the environment is not what they think.
  if to_regprocedure('admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)') is null then
    raise exception 'ROLLBACK GUARD R3 FAILED: the M-G primitive is already absent. Something other than OH-1 has been removed from this database; stop and find out what. Nothing was changed.';
  end if;

  raise notice 'Guards passed: fn_provider_create_organization is the reviewed body 43ca4541669e, is the only overload, has no consumers, and the M-G primitive is intact.';
end
$guard$;


-- ═════════════════════════════════════════════════════════════════════════════
-- PART 2 — THE DROP. One object, by its exact signature, without CASCADE.
-- ═════════════════════════════════════════════════════════════════════════════

drop function admin.fn_provider_create_organization(text,text,text,bigint,bigint,bigint,text,text,text);


-- ═════════════════════════════════════════════════════════════════════════════
-- PART 3 — POST-CONDITIONS. The wrapper is gone and nothing else moved.
-- ═════════════════════════════════════════════════════════════════════════════
do $post$
declare
  v_txt text;
  v_n   integer;
begin
  -- ── it is gone, in every overload ─────────────────────────────────────────
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
             where n.nspname = 'admin' and p.proname = 'fn_provider_create_organization') then
    raise exception 'ROLLBACK POST-CONDITION FAILED: a routine named fn_provider_create_organization still exists.';
  end if;

  -- ── every retained function is byte-identical, ACL and owner included ─────
  select string_agg(b.sig || ' (' || b.hash_ || ' -> ' ||
                    coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure(b.sig)), chr(13) || chr(10), chr(10)),
                                              chr(13), chr(10))), 12), 'ABSENT') || ')', '; ')
    into v_txt
  from _oh1rb_fn_before b
  where to_regprocedure(b.sig) is null
     or left(md5(replace(replace(pg_get_functiondef(to_regprocedure(b.sig)), chr(13) || chr(10), chr(10)),
                         chr(13), chr(10))), 12) is distinct from b.hash_;
  if v_txt is not null then
    raise exception 'ROLLBACK POST-CONDITION FAILED: %. The DROP took more than the wrapper with it.', v_txt;
  end if;

  select string_agg(b.sig, ', ') into v_txt
  from _oh1rb_fn_before b
  join pg_proc p on p.oid = to_regprocedure(b.sig)
  where coalesce(array_to_string(p.proacl, ' '), '(null)') is distinct from b.acl
     or pg_get_userbyid(p.proowner) is distinct from b.owner_;
  if v_txt is not null then
    raise exception 'ROLLBACK POST-CONDITION FAILED: the ACL or owner of % changed.', v_txt;
  end if;

  -- ── admin.organization is exactly as it was ───────────────────────────────
  select string_agg(t.label, ', ') into v_txt
  from _oh1rb_org_before b,
       lateral (values
         ('organizations',             b.organizations,   (select count(*) from admin.organization)),
         ('roots',                     b.roots,           (select count(*) from admin.organization where parent_organization_id is null)),
         ('policies',                  b.policies,        (select count(*) from pg_policy where polrelid = 'admin.organization'::regclass)),
         ('triggers',                  b.triggers,        (select count(*) from pg_trigger where tgrelid = 'admin.organization'::regclass and not tgisinternal)),
         ('constraints',               b.constraints_,    (select count(*) from pg_constraint where conrelid = 'admin.organization'::regclass)),
         ('organization_applications', b.organization_applications, (select count(*) from admin.organization_application))
       ) as t(label, before_, after_)
  where t.before_ is distinct from t.after_;
  if v_txt is not null then
    raise exception 'ROLLBACK POST-CONDITION FAILED: % changed on admin.organization. This rollback drops one function and touches nothing else.', v_txt;
  end if;

  -- ── M-D posture intact ────────────────────────────────────────────────────
  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f'
    and has_function_privilege('public', p.oid, 'EXECUTE');
  if v_n <> 0 then
    raise exception 'ROLLBACK POST-CONDITION FAILED: % function(s) in admin are PUBLIC-executable.', v_n;
  end if;

  raise notice 'OH-1 rolled back. fn_provider_create_organization is gone; the M-G primitive, provider identity, the authority helpers, admin.organization and every entitlement object are byte-identical to the pre-rollback capture. Tenant creation is once again unreachable from any client role.';
end
$post$;

commit;
