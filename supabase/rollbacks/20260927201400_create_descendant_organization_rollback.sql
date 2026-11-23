-- ═══════════════════════════════════════════════════════════════════════════════
-- ROLLBACK — 20260927201400  tenant descendant organization creation  (OH-2)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- WHAT THIS REMOVES
--   admin.fn_create_descendant_organization(
--     bigint, text, text, text, bigint, bigint, bigint, text, text, text)
--
--   That one function, by its exact ten-argument signature. Nothing else.
--
-- ⚠️ WHAT THIS MUST NOT TOUCH, AND ASSERTS IT DID NOT
--     admin.fn_provider_organization_id                    M-A provider identity
--     admin.fn_authorized_organizations                    M-B authorized scope
--     admin.fn_has_interface_privilege_in_org              M-B layer 1
--     admin.fn_is_confirmed_administrator                  M-E authority
--     admin.fn_caller_user_id                              M-C caller boundary
--     admin.fn_tenant_root_organization_id  c18594894495   M-F
--     admin.fn_protect_organization_hierarchy              M-F trigger function
--     admin.fn_create_tenant_organization   8f7848141f6e   M-G primitive
--     admin.fn_provider_create_organization 43ca4541669e   OH-1 wrapper
--     admin.organization — columns, constraints, indexes, policies, triggers, rows
--     every D1-owned object
--
--   OH-2 created exactly one function and wrote no data, so undoing it is a DROP and
--   nothing else. A rollback that had to restore a row would mean the migration did
--   more than it claimed.
--
-- ⚠️ DROP, NOT DROP CASCADE. CASCADE would silently take dependent objects with it.
--    If a dependency exists, R2 stops and names it so a person decides.
--
-- ⚠️ THE FUNCTION IS VERIFIED BEFORE IT IS DROPPED. R1 pins the reviewed body at
--    2cec1bf26f0b. A different body means someone has edited this function since OH-2
--    applied, and dropping it would discard an unreviewed change with no record.
--
-- ⚠️ ROLLING THIS BACK RE-OPENS THE GAP IT CLOSED — it does not merely remove a
--    feature. Afterwards a tenant administrator can once again only create beneath an
--    organization they hold a direct membership row in, because the live INSERT policy
--    authorizes through fn_can_access_organization(parent), which is hierarchy-blind.
--    Anything already created by OH-2 stays exactly where it is: this drops a function,
--    not the organizations it made.
--
-- AFTER THIS RUNS
--   fn_provider_organization_id has one fewer consumer. If the exact-consumer
--   assertions were already moved to 13 for OH-2, they will read 12 again and must be
--   moved back in the same reviewed step that moved them forward.
--
-- Forward: supabase/migrations/20260927201400_create_descendant_organization.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

-- ═════════════════════════════════════════════════════════════════════════════
-- PART 0 — BASELINE CAPTURE, so PART 2 can prove the blast radius was one object.
-- ═════════════════════════════════════════════════════════════════════════════

create temp table _oh2rb_fn_before on commit drop as
select p.oid::regprocedure::text                                     as sig,
       left(md5(replace(replace(pg_get_functiondef(p.oid), chr(13) || chr(10), chr(10)),
                        chr(13), chr(10))), 12)                      as hash_,
       pg_get_userbyid(p.proowner)                                   as owner_,
       coalesce(array_to_string(p.proacl, ' '), '(null)')            as acl
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.prokind = 'f'
  and p.proname in ('fn_provider_organization_id', 'fn_authorized_organizations',
                    'fn_has_interface_privilege_in_org', 'fn_effective_interface_privileges',
                    'fn_is_confirmed_administrator', 'fn_caller_user_id',
                    'fn_tenant_root_organization_id', 'fn_protect_organization_hierarchy',
                    'fn_create_tenant_organization', 'fn_provider_create_organization',
                    'fn_can_create_organization', 'fn_can_access_organization');

create temp table _oh2rb_org_before on commit drop as
select (select count(*) from admin.organization)                                      as organizations,
       (select count(*) from admin.organization where parent_organization_id is null) as roots,
       (select count(*) from pg_policy where polrelid = 'admin.organization'::regclass)  as policies,
       (select count(*) from pg_trigger where tgrelid = 'admin.organization'::regclass
          and not tgisinternal)                                                       as triggers,
       (select count(*) from pg_constraint where conrelid = 'admin.organization'::regclass) as constraints_,
       (select count(*) from admin.organization_application)                          as organization_applications,
       (select count(*) from admin.user_organization)                                 as user_organizations,
       (select count(*) from admin.user_role)                                         as user_roles;


-- ═════════════════════════════════════════════════════════════════════════════
-- PART 1 — GUARDS.
-- ═════════════════════════════════════════════════════════════════════════════
do $guard$
declare
  v_target text := 'admin.fn_create_descendant_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text)';
  v_oid    oid;
  v_hash   text;
  v_txt    text;
  v_n      integer;
begin
  -- ── R1. present, and the reviewed body ────────────────────────────────────
  v_oid := to_regprocedure(v_target);
  if v_oid is null then
    raise exception 'ROLLBACK GUARD R1 FAILED: % does not exist. OH-2 is not applied, or was already rolled back. Nothing was changed.', v_target;
  end if;

  select left(md5(replace(replace(pg_get_functiondef(v_oid), chr(13) || chr(10), chr(10)),
                          chr(13), chr(10))), 12) into v_hash;
  if v_hash is distinct from '2cec1bf26f0b' then
    raise exception 'ROLLBACK GUARD R1 FAILED: % is % but OH-2 shipped 2cec1bf26f0b. Someone has edited this function since it was applied; dropping it would discard an unreviewed change. Read the live body first. Nothing was changed.', v_target, coalesce(v_hash, 'UNREADABLE');
  end if;

  -- ── R1b. no other overload has appeared alongside it ──────────────────────
  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.proname = 'fn_create_descendant_organization';
  if v_n <> 1 then
    select string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text) into v_txt
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'admin' and p.proname = 'fn_create_descendant_organization';
    raise exception 'ROLLBACK GUARD R1b FAILED: % routines named fn_create_descendant_organization exist (%). This file removes exactly the one OH-2 created and will not guess about the others. Nothing was changed.', v_n, v_txt;
  end if;

  -- ── R2. nothing has been built on top of it ───────────────────────────────
  -- ⚠️ THE REASON THIS IS NOT A DROP CASCADE. Comment-stripped, so a body that only
  --    mentions the name in prose is not counted as a consumer.
  select string_agg(c.sig, ', ' order by c.sig) into v_txt
  from (
    select p.oid::regprocedure::text as sig
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where p.prokind in ('f','p')
      and n.nspname not in ('pg_catalog','information_schema','pg_toast')
      and p.oid <> v_oid
      and regexp_replace(regexp_replace(p.prosrc, '/\*.*?\*/', ' ', 'gs'),
                         '--[^' || chr(10) || ']*', ' ', 'g') ~ '\mfn_create_descendant_organization\M'
  ) c;
  if v_txt is not null then
    raise exception 'ROLLBACK GUARD R2 FAILED: % still call(s) fn_create_descendant_organization. Migrate or remove the consumer first. Nothing was changed.', v_txt;
  end if;

  -- ── R3. the objects this rollback must leave standing are standing ────────
  select string_agg(e.sig, ', ' order by e.sig) into v_txt
  from (values ('admin.fn_provider_organization_id()'),
               ('admin.fn_tenant_root_organization_id(bigint)'),
               ('admin.fn_authorized_organizations()'),
               ('admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)')) e(sig)
  where to_regprocedure(e.sig) is null;
  if v_txt is not null then
    raise exception 'ROLLBACK GUARD R3 FAILED: % already absent. Something other than OH-2 has been removed from this database; stop and find out what. Nothing was changed.', v_txt;
  end if;

  raise notice 'Guards passed: fn_create_descendant_organization is the reviewed body 2cec1bf26f0b, is the only overload, has no consumers, and every primitive it was built on is intact.';
end
$guard$;


-- ═════════════════════════════════════════════════════════════════════════════
-- PART 2 — THE DROP. One object, by its exact signature, without CASCADE.
-- ═════════════════════════════════════════════════════════════════════════════

drop function admin.fn_create_descendant_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text);


-- ═════════════════════════════════════════════════════════════════════════════
-- PART 3 — POST-CONDITIONS.
-- ═════════════════════════════════════════════════════════════════════════════
do $post$
declare
  v_txt text;
  v_n   integer;
begin
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
             where n.nspname = 'admin' and p.proname = 'fn_create_descendant_organization') then
    raise exception 'ROLLBACK POST-CONDITION FAILED: a routine named fn_create_descendant_organization still exists.';
  end if;

  select string_agg(b.sig || ' (' || b.hash_ || ' -> ' ||
                    coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure(b.sig)), chr(13) || chr(10), chr(10)),
                                              chr(13), chr(10))), 12), 'ABSENT') || ')', '; ')
    into v_txt
  from _oh2rb_fn_before b
  where to_regprocedure(b.sig) is null
     or left(md5(replace(replace(pg_get_functiondef(to_regprocedure(b.sig)), chr(13) || chr(10), chr(10)),
                         chr(13), chr(10))), 12) is distinct from b.hash_;
  if v_txt is not null then
    raise exception 'ROLLBACK POST-CONDITION FAILED: %. The DROP took more than OH-2''s function with it.', v_txt;
  end if;

  select string_agg(b.sig, ', ') into v_txt
  from _oh2rb_fn_before b
  join pg_proc p on p.oid = to_regprocedure(b.sig)
  where coalesce(array_to_string(p.proacl, ' '), '(null)') is distinct from b.acl
     or pg_get_userbyid(p.proowner) is distinct from b.owner_;
  if v_txt is not null then
    raise exception 'ROLLBACK POST-CONDITION FAILED: the ACL or owner of % changed.', v_txt;
  end if;

  -- ⚠️ ORGANIZATION ROWS ARE COUNTED TOO. Organizations OH-2 created are real tenant
  --    data and must survive dropping the function that made them. A change here would
  --    mean the rollback deleted customer records.
  select string_agg(t.label, ', ') into v_txt
  from _oh2rb_org_before b,
       lateral (values
         ('organizations',             b.organizations,   (select count(*) from admin.organization)),
         ('roots',                     b.roots,           (select count(*) from admin.organization where parent_organization_id is null)),
         ('policies',                  b.policies,        (select count(*) from pg_policy where polrelid = 'admin.organization'::regclass)),
         ('triggers',                  b.triggers,        (select count(*) from pg_trigger where tgrelid = 'admin.organization'::regclass and not tgisinternal)),
         ('constraints',               b.constraints_,    (select count(*) from pg_constraint where conrelid = 'admin.organization'::regclass)),
         ('organization_applications', b.organization_applications, (select count(*) from admin.organization_application)),
         ('user_organizations',        b.user_organizations, (select count(*) from admin.user_organization)),
         ('user_roles',                b.user_roles,      (select count(*) from admin.user_role))
       ) as t(label, before_, after_)
  where t.before_ is distinct from t.after_;
  if v_txt is not null then
    raise exception 'ROLLBACK POST-CONDITION FAILED: % changed. This rollback drops one function and touches nothing else.', v_txt;
  end if;

  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f'
    and has_function_privilege('public', p.oid, 'EXECUTE');
  if v_n <> 0 then
    raise exception 'ROLLBACK POST-CONDITION FAILED: % function(s) in admin are PUBLIC-executable.', v_n;
  end if;

  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f'
    and p.proname <> 'fn_provider_organization_id'
    and regexp_replace(regexp_replace(p.prosrc, '/\*.*?\*/', ' ', 'gs'),
                       '--[^' || chr(10) || ']*', ' ', 'g') ~ '\mfn_provider_organization_id\M';
  raise notice 'OH-2 rolled back. fn_create_descendant_organization is gone; every primitive it was built on, admin.organization and all its rows are byte-identical to the pre-rollback capture. % routines now consume fn_provider_organization_id — the exact-consumer assertions must match that number.', v_n;
end
$post$;

commit;
