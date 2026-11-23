-- ═══════════════════════════════════════════════════════════════════════════════
-- 20260927201300  —  provider-assisted tenant creation  (OH-1)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- WHAT THIS ADDS
--   admin.fn_provider_create_organization(
--     text, text, text, bigint, bigint, bigint, text, text, text) returns jsonb
--
--   One new function. Nothing else is created, altered or dropped. No policy, no
--   trigger, no constraint, no index, no column, no row, no D1-owned object.
--
-- WHAT IT IS
--   A thin, caller-derived, authority-checked wrapper over the M-G primitive
--   admin.fn_create_tenant_organization (8f7848141f6e), which is closed to every
--   client role and therefore unreachable from the browser today. This wrapper is
--   the one door: EXECUTE to `authenticated`, and a confirmed-Platform-Administrator
--   check in the body that every caller must pass.
--
-- ⚠️ THE GRANT IS NOT THE AUTHORIZATION. `authenticated` is every signed-in user on
--    the platform. EXECUTE only lets them reach the function; admin.fn_is_confirmed_
--    administrator() inside the body is what decides. Both are asserted in PART 4,
--    and the probe proves an ordinary authenticated caller is refused.
--
-- ⚠️ THIS WRAPPER NEVER INSERTS admin.organization. It delegates. Normalization,
--    the duplicate-code refusal, the country/state/city requirement, provider
--    resolution, the per-parent display_order under pg_advisory_xact_lock and the
--    canonical parent all stay with the primitive — one implementation of the rules,
--    not two that drift. PART 4 asserts the body contains no INSERT against the table.
--
-- WHAT IT DOES NOT DO — asserted in PART 4, not merely intended
--   no user, no role, no user_organization, no user_role, no organization_application,
--   no invitation or activation object, no Auth object. Nothing D1 owns is read for
--   authority beyond the caller lookup every D2 function already performs, and
--   nothing D1 owns is written at all.
--
-- ⚠️ p_organization_type IS ACCEPTED AND CURRENTLY DISCARDED — FOUND WHILE AUTHORING
--    THIS SLICE, AND NOT FIXED HERE. The live primitive's INSERT column list is
--    (organization_code, organization_name, parent_organization_id, country_id,
--    state_id, city_id, time_zone, currency_code, currency_symbol, display_order,
--    status). organization_type is not in it, so the column takes its default. Today
--    that is undetectable: the live CHECK admits only 'OPERATING_ENTITY', which is
--    also the default, so every possible argument produces the same stored value.
--    It becomes a silent no-op the day a second organization_type is permitted. The
--    signature keeps the argument because it must mirror the primitive's; correcting
--    the behaviour means editing the primitive, which is a separate slice against a
--    live, validated M-G object. PART 4 records the current behaviour so the next
--    reader finds a measurement rather than an assumption.
--
-- POSTURE
--   owner postgres · SECURITY DEFINER · VOLATILE · SET search_path = admin, pg_temp
--   ACL after PART 3: postgres=X/postgres authenticated=X/postgres
--
-- ⚠️ SUPABASE GRANTS service_role AND PUBLIC EXECUTE AT CREATE TIME, WITH NO GRANT
--    STATEMENT ANYWHERE. Measured on a PG17 fixture while authoring this file: the
--    proacl immediately after CREATE was `=X/postgres postgres=X/postgres
--    service_role=X/postgres`. `=X/postgres` is PUBLIC. That is the defect M-A
--    shipped and M-B documented; PART 3 revokes it and PART 4 refuses to finish
--    while any of the three can still execute.
--
-- NOT TOUCHED (asserted in PART 1 and re-asserted in PART 4)
--   fn_create_tenant_organization           8f7848141f6e   (M-G — the primitive)
--   fn_is_confirmed_administrator                          (M-E authority)
--   fn_provider_organization_id                            (M-A — provider identity)
--   fn_caller_user_id                                      (M-C caller boundary)
--   fn_tenant_root_organization_id          c18594894495   (M-F)
--   admin.organization — its columns, constraints, indexes, policies and triggers
--   every D1-owned object
--
-- ⚠️ PROVIDER IDENTITY IS RESOLVED ONLY THROUGH admin.fn_provider_organization_id().
--    organization_code = 'DRUTHION_PLATFORM' appears nowhere in this file as a
--    correctness key. Preflight E does cross-check the marker against the single
--    NULL-parent row, but the marker is the authority and a disagreement is a refusal,
--    never a fallback.
--
-- Reversible: supabase/rollbacks/20260927201300_provider_create_organization_rollback.sql
-- Verified by: supabase/probes/provider_create_organization_verify.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

-- ═════════════════════════════════════════════════════════════════════════════
-- PART 0 — BASELINE CAPTURE.
-- Everything PART 4 compares against is measured HERE, before anything changes,
-- so the post-conditions test "unchanged" rather than "equal to a literal I typed".
-- ═════════════════════════════════════════════════════════════════════════════

create temp table _oh1_fn_before on commit drop as
select p.oid::regprocedure::text                                     as sig,
       left(md5(replace(replace(pg_get_functiondef(p.oid), chr(13) || chr(10), chr(10)),
                        chr(13), chr(10))), 12)                      as hash_,
       pg_get_userbyid(p.proowner)                                   as owner_,
       p.prosecdef                                                   as secdef,
       coalesce(array_to_string(p.proacl, ' '), '(null)')            as acl
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.prokind = 'f'
  and p.proname in ('fn_create_tenant_organization', 'fn_is_confirmed_administrator',
                    'fn_provider_organization_id', 'fn_caller_user_id',
                    'fn_tenant_root_organization_id', 'fn_complete_organization_onboarding',
                    'fn_can_create_organization', 'fn_can_update_organization',
                    'fn_effective_organization_application', 'fn_switch_application');

create temp table _oh1_pol_before on commit drop as
select p.polname,
       p.polcmd::text                                          as cmd,
       coalesce(pg_get_expr(p.polqual, p.polrelid), '')        as qual,
       coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '')   as with_check
from pg_policy p
where p.polrelid = 'admin.organization'::regclass;

create temp table _oh1_trg_before on commit drop as
select t.tgname, t.tgtype, t.tgenabled, pg_get_triggerdef(t.oid) as def
from pg_trigger t
where t.tgrelid = 'admin.organization'::regclass and not t.tgisinternal;

create temp table _oh1_con_before on commit drop as
select c.conname, c.contype::text as contype, pg_get_constraintdef(c.oid) as def
from pg_constraint c
where c.conrelid = 'admin.organization'::regclass;

create temp table _oh1_rows_before on commit drop as
select (select count(*) from admin.organization)                            as organizations,
       (select count(*) from admin.organization where parent_organization_id is null) as roots,
       (select count(*) from admin.organization_application)                as organization_applications,
       (select count(*) from admin.app_user)                                as app_users,
       (select count(*) from admin.user_organization)                       as user_organizations,
       (select count(*) from admin.user_role)                               as user_roles;


-- ═════════════════════════════════════════════════════════════════════════════
-- PART 1 — PREFLIGHT. Every live assumption this slice rests on, checked before
-- anything is created. Any failure aborts the transaction with nothing changed.
-- ═════════════════════════════════════════════════════════════════════════════
do $preflight$
declare
  v_primitive   text := 'admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)';
  v_target      text := 'admin.fn_provider_create_organization(text,text,text,bigint,bigint,bigint,text,text,text)';
  v_hash        text;
  v_provider    bigint;
  v_roots       bigint;
  v_root_id     bigint;
  v_n           integer;
  v_txt         text;
begin
  -- ── A. the canonical primitive exists ─────────────────────────────────────
  if to_regprocedure(v_primitive) is null then
    raise exception 'PREFLIGHT A FAILED: % does not exist. OH-1 is a wrapper and has nothing to wrap. Nothing was changed.', v_primitive;
  end if;

  -- ── B. and it is the exact reviewed body ──────────────────────────────────
  -- ⚠️ PINNED, NOT SNIFFED. This wrapper delegates every validation to that body.
  --    If it has moved, the guarantees this slice advertises are no longer the
  --    guarantees being delegated to, and the correct answer is to stop.
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure(v_primitive)), chr(13) || chr(10), chr(10)),
                          chr(13), chr(10))), 12)
    into v_hash;
  if v_hash is distinct from '8f7848141f6e' then
    raise exception 'PREFLIGHT B FAILED: % is % but OH-1 was authored against 8f7848141f6e. Re-read the body before proceeding. Nothing was changed.', v_primitive, coalesce(v_hash, 'UNREADABLE');
  end if;

  -- ── C. the authority helper exists ────────────────────────────────────────
  if to_regprocedure('admin.fn_is_confirmed_administrator()') is null then
    raise exception 'PREFLIGHT C FAILED: admin.fn_is_confirmed_administrator() does not exist. The wrapper would have no authority check. Nothing was changed.';
  end if;

  -- ── D. provider identity exists ───────────────────────────────────────────
  if to_regprocedure('admin.fn_provider_organization_id()') is null then
    raise exception 'PREFLIGHT D FAILED: admin.fn_provider_organization_id() does not exist. Nothing was changed.';
  end if;

  -- ── D2. the two helpers the wrapper also calls ────────────────────────────
  if to_regprocedure('admin.fn_caller_user_id()') is null then
    raise exception 'PREFLIGHT D2 FAILED: admin.fn_caller_user_id() does not exist. The caller could not be derived. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_tenant_root_organization_id(bigint)') is null then
    raise exception 'PREFLIGHT D2 FAILED: admin.fn_tenant_root_organization_id(bigint) does not exist. The returned metadata could not be assembled. Nothing was changed.';
  end if;

  -- ── E. exactly one NULL-parent organization, and it is the provider ───────
  -- ⚠️ THE MARKER IS THE AUTHORITY. The NULL-parent row is compared to
  --    fn_provider_organization_id(), never to organization_code. A mismatch means
  --    provider identity has drifted since M-A and this slice stops rather than
  --    creating tenants under a parent nobody has agreed on.
  select admin.fn_provider_organization_id() into v_provider;
  if v_provider is null then
    raise exception 'PREFLIGHT E FAILED: fn_provider_organization_id() returned NULL — no provider is designated. Nothing was changed.';
  end if;

  select count(*) into v_roots from admin.organization where parent_organization_id is null;
  if v_roots <> 1 then
    raise exception 'PREFLIGHT E FAILED: % organizations have a NULL parent; exactly 1 was expected. Attach or remove the others before adding a creation path. Nothing was changed.', v_roots;
  end if;

  select organization_id into v_root_id from admin.organization where parent_organization_id is null;
  if v_root_id is distinct from v_provider then
    raise exception 'PREFLIGHT E FAILED: the only NULL-parent organization is % but the designated provider is %. Provider identity has drifted. Nothing was changed.', v_root_id, v_provider;
  end if;

  if not exists (select 1 from admin.organization
                 where organization_id = v_provider and status = true) then
    raise exception 'PREFLIGHT E FAILED: the provider organization (%) is not active. The primitive would refuse every call. Nothing was changed.', v_provider;
  end if;

  -- ── F. nothing already occupies the name ──────────────────────────────────
  -- ⚠️ ANY OVERLOAD, NOT JUST THE EXACT SIGNATURE. A differently-shaped
  --    fn_provider_create_organization would be adopted-by-accident from the
  --    frontend's point of view: PostgREST routes by name and argument names, so a
  --    stray overload could answer calls this slice believes it owns. There is no
  --    expected pre-image for OH-1 — it creates the function — so the correct
  --    response to finding one is to stop and look at it.
  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.proname = 'fn_provider_create_organization';
  if v_n > 0 then
    select string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text) into v_txt
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'admin' and p.proname = 'fn_provider_create_organization';
    raise exception 'PREFLIGHT F FAILED: admin.fn_provider_create_organization already exists (%). This migration creates it and will not adopt an object it did not create. Run the OH-1 rollback first if this is a re-apply. Nothing was changed.', v_txt;
  end if;

  -- ── G. organization_code uniqueness is still guaranteed ───────────────────
  -- ⚠️ THE DUPLICATE-CODE REFUSAL THE PRIMITIVE PERFORMS IS A PROCEDURAL CHECK, not
  --    a constraint: it reads the table and raises. Under concurrency that is a
  --    race, and the UNIQUE index is what actually closes it. OH-1 exposes this
  --    path to a browser button, which is exactly when two clicks a millisecond
  --    apart stop being hypothetical. If the index were gone, this slice would be
  --    shipping the race, so it refuses.
  if not exists (
    select 1
    from pg_index x
    join pg_attribute a
      on a.attrelid = x.indrelid and a.attnum = x.indkey[0] and a.attname = 'organization_code'
    where x.indrelid = 'admin.organization'::regclass
      and x.indisunique and x.indisvalid and x.indisready
      and x.indnkeyatts = 1 and x.indexprs is null and x.indpred is null
  ) then
    raise exception 'PREFLIGHT G FAILED: no table-wide single-column UNIQUE index on admin.organization.organization_code. The primitive''s duplicate-code check is procedural and races without it. Nothing was changed.';
  end if;

  -- ── H. the three Supabase client roles exist ──────────────────────────────
  -- PART 3 revokes from each by name; a missing role would abort mid-normalization
  -- and leave the CREATE-time grants in place, which is the one outcome worse than
  -- not applying at all.
  if to_regrole('anon') is null or to_regrole('authenticated') is null or to_regrole('service_role') is null then
    raise exception 'PREFLIGHT H FAILED: one of anon / authenticated / service_role does not exist, so PART 3 could not normalize the ACL. Nothing was changed.';
  end if;

  raise notice 'Preflight passed: primitive at 8f7848141f6e, authority and provider helpers present, exactly one NULL-parent organization and it is the provider (%), organization_code uniqueness intact, no fn_provider_create_organization in the way.', v_provider;
end
$preflight$;


-- ═════════════════════════════════════════════════════════════════════════════
-- PART 2 — THE WRAPPER.
--
-- CREATE, not CREATE OR REPLACE. Preflight F has already established that nothing
-- of this name exists; a plain CREATE makes accidental adoption of a stray object
-- impossible rather than merely unlikely.
-- ═════════════════════════════════════════════════════════════════════════════

create function admin.fn_provider_create_organization(
  p_organization_code text,
  p_organization_name text,
  p_organization_type text,
  p_country_id bigint,
  p_state_id bigint,
  p_city_id bigint,
  p_time_zone text,
  p_currency_code text,
  p_currency_symbol text
)
returns jsonb
language plpgsql
volatile
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_user_id  bigint;
  v_provider bigint;
  v_org_id   bigint;
  v_result   jsonb;
begin
  -- ── 1. THE CALLER IS DERIVED, NEVER SUPPLIED ──────────────────────────────
  -- ⚠️ SECURITY DEFINER DOES NOT CHANGE auth.uid(). It is read from the request's
  --    JWT GUC, not from the session role, so fn_caller_user_id() still resolves the
  --    human who made the call even though the body executes as postgres. That is
  --    the whole reason this wrapper can be authorized at all, and it is why no
  --    caller id, provider id or parent id appears in the signature: every one of
  --    them would be a claim the caller gets to make about themselves.
  v_user_id := admin.fn_caller_user_id();
  if v_user_id is null then
    raise exception 'No active app user found for the current session.';
  end if;

  -- ── 2. AUTHORITY: CONFIRMED PLATFORM ADMINISTRATOR, CHECKED IN THE BODY ───
  -- ⚠️ THE GRANT IS NOT THE AUTHORIZATION. EXECUTE is granted to `authenticated`,
  --    which is every signed-in user on the platform. This check is what separates
  --    them, and it must never be moved into the ACL or into a policy.
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed Platform Administrator may create a tenant organization.';
  end if;

  -- ── 3. FAIL CLOSED BEFORE DELEGATING ──────────────────────────────────────
  -- The canonical primitive resolves the provider itself and refuses on NULL. Both
  -- are re-checked here so the refusal names what is actually wrong, rather than
  -- surfacing "function does not exist" to a frontend if the primitive were ever
  -- dropped out from under this wrapper.
  if to_regprocedure(
       'admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)'
     ) is null then
    raise exception 'The canonical tenant creation primitive is not installed. Refusing to create an organization by any other route.';
  end if;

  v_provider := admin.fn_provider_organization_id();
  if v_provider is null then
    raise exception 'The platform provider organization is not configured. Refusing to create a tenant organization with no canonical parent.';
  end if;

  -- ── 4. DELEGATE. THIS WRAPPER NEVER INSERTS admin.organization ────────────
  -- ⚠️ EVERY VALIDATION STAYS WITH THE PRIMITIVE, DELIBERATELY: code and name
  --    normalization, the duplicate-code refusal, the country/state/city
  --    requirement, provider resolution, the per-parent display_order taken under
  --    pg_advisory_xact_lock, and the canonical parent itself. Re-implementing any
  --    of them here would create a second, drifting copy of the rules — which is
  --    the exact failure mode that made a separate creation path necessary in the
  --    first place.
  --
  -- ⚠️ p_organization_type IS ACCEPTED AND CURRENTLY DISCARDED. The live primitive
  --    (8f7848141f6e) does not name organization_type in its INSERT column list, so
  --    the column takes its default. Today that is invisible, because the live CHECK
  --    constraint admits only 'OPERATING_ENTITY' — the default and the only legal
  --    value are the same string. It stops being invisible the moment a second type
  --    is allowed, at which point this argument becomes a silent no-op that the UI
  --    would have no way to notice. The argument is kept because the signature must
  --    mirror the primitive's; the fix belongs in the primitive, not in a wrapper
  --    that would then diverge from it. PART 4's post-condition records the
  --    behaviour so it is documented rather than assumed.
  v_org_id := admin.fn_create_tenant_organization(
    p_organization_code,
    p_organization_name,
    p_organization_type,
    p_country_id,
    p_state_id,
    p_city_id,
    p_time_zone,
    p_currency_code,
    p_currency_symbol
  );

  -- ── 5. METADATA FOR THE FRONTEND ──────────────────────────────────────────
  -- A read, not a write. The row is read back from the table rather than assembled
  -- from the arguments, so what the caller receives is what was actually stored —
  -- including the normalization the primitive applied to the code and the
  -- display_order it computed, neither of which the caller supplied.
  select jsonb_build_object(
           'organization_id',             o.organization_id,
           'organization_code',           o.organization_code,
           'organization_name',           o.organization_name,
           'parent_organization_id',      o.parent_organization_id,
           'status',                      o.status,
           'organization_type',           o.organization_type,
           'display_order',               o.display_order,
           'tenant_root_organization_id', admin.fn_tenant_root_organization_id(o.organization_id)
         )
    into v_result
  from admin.organization o
  where o.organization_id = v_org_id;

  if v_result is null then
    raise exception 'The tenant organization was created (id %) but could not be read back.', v_org_id;
  end if;

  -- ⚠️ THE CANONICAL PARENT IS ASSERTED, NOT ASSUMED. If this ever fails, the
  --    primitive has changed under this wrapper and the transaction must not commit
  --    a non-canonical organization just because the call returned an id.
  if (v_result ->> 'parent_organization_id')::bigint is distinct from v_provider then
    raise exception 'Refusing to return organization %: its parent is % but the canonical provider is %.',
      v_org_id, v_result ->> 'parent_organization_id', v_provider;
  end if;

  return v_result;
end
$function$;

comment on function admin.fn_provider_create_organization(text,text,text,bigint,bigint,bigint,text,text,text) is
  'Provider-assisted tenant creation. Derives the caller from the request, requires a confirmed Platform Administrator, and delegates the INSERT to admin.fn_create_tenant_organization — it never writes admin.organization itself and accepts no caller, provider, parent, status or display_order argument. Returns the created organization as jsonb. Creates no user, role, membership or application provisioning, and touches no D1-owned object. EXECUTE is granted to authenticated; the authority check in the body, not the grant, is the authorization.';


-- ═════════════════════════════════════════════════════════════════════════════
-- PART 3 — ACL NORMALIZATION.
--
-- ⚠️ THIS IS NOT BOILERPLATE. Measured on a PG17 fixture: immediately after the
--    CREATE above, proacl was `=X/postgres postgres=X/postgres service_role=X/postgres`
--    with no GRANT written anywhere in this file. `=X/postgres` is PUBLIC. Schema
--    DEFAULT PRIVILEGES hand that out at CREATE time. Every REVOKE below removes a
--    privilege that genuinely exists at this point in the transaction.
--
-- authenticated is revoked and then granted rather than left alone, so the final
-- ACL is exactly what this file says it is and not a merge with whatever the
-- defaults happened to include.
-- ═════════════════════════════════════════════════════════════════════════════

revoke all on function admin.fn_provider_create_organization(text,text,text,bigint,bigint,bigint,text,text,text) from public;
revoke all on function admin.fn_provider_create_organization(text,text,text,bigint,bigint,bigint,text,text,text) from anon;
revoke all on function admin.fn_provider_create_organization(text,text,text,bigint,bigint,bigint,text,text,text) from service_role;
revoke all on function admin.fn_provider_create_organization(text,text,text,bigint,bigint,bigint,text,text,text) from authenticated;

grant execute on function admin.fn_provider_create_organization(text,text,text,bigint,bigint,bigint,text,text,text) to authenticated;


-- ═════════════════════════════════════════════════════════════════════════════
-- PART 4 — POST-CONDITIONS. Nothing here trusts that PARTS 2 and 3 did what they
-- say; every claim in the header is measured, and a failure rolls the whole
-- transaction back.
-- ═════════════════════════════════════════════════════════════════════════════
do $post$
declare
  v_target text := 'admin.fn_provider_create_organization(text,text,text,bigint,bigint,bigint,text,text,text)';
  v_oid    oid;
  v_body   text;
  v_hash   text;
  v_n      integer;
  v_txt    text;
begin
  -- ── Q1. it exists, with exactly the intended posture ──────────────────────
  v_oid := to_regprocedure(v_target);
  if v_oid is null then
    raise exception 'POST-CONDITION Q1 FAILED: % was not created.', v_target;
  end if;

  select case when pg_get_userbyid(p.proowner) <> 'postgres' then 'owner is ' || pg_get_userbyid(p.proowner)
              when not p.prosecdef                           then 'not SECURITY DEFINER'
              when p.provolatile <> 'v'                      then 'not VOLATILE'
              when p.prorettype <> 'jsonb'::regtype          then 'does not return jsonb'
              when p.pronargs <> 9                           then 'does not take 9 arguments'
              when coalesce(array_to_string(p.proconfig, ','), '') !~ 'search_path=admin, pg_temp'
                                                             then 'search_path is not pinned to admin, pg_temp'
              else null end
    into v_txt
  from pg_proc p where p.oid = v_oid;
  if v_txt is not null then
    raise exception 'POST-CONDITION Q1 FAILED: %.', v_txt;
  end if;

  -- ── Q2. the ACL is closed to every client role but authenticated ──────────
  -- ⚠️ MEASURED WITH has_function_privilege, NOT READ OFF THE ACL STRING. An empty
  --    or inherited grant does not appear in proacl the way an explicit one does.
  if has_function_privilege('public', v_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION Q2 FAILED: PUBLIC can EXECUTE %. The CREATE-time default privileges were not revoked.', v_target;
  end if;
  if has_function_privilege('anon', v_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION Q2 FAILED: anon can EXECUTE %.', v_target;
  end if;
  if has_function_privilege('service_role', v_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION Q2 FAILED: service_role can EXECUTE %. The schema default privileges grant this at CREATE time; PART 3 revokes it. This is exactly the defect M-A shipped.', v_target;
  end if;
  if not has_function_privilege('authenticated', v_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION Q2 FAILED: authenticated cannot EXECUTE %. The one intended grant is missing.', v_target;
  end if;

  -- ── Q3. the body is a wrapper, and is shaped the way the header claims ────
  -- ⚠️ COMMENTS ARE STRIPPED FIRST. This body is heavily commented, and several of
  --    those comments name the very statements being searched for. Without stripping,
  --    "does not INSERT admin.organization" would fail on its own explanation of why
  --    it does not.
  select regexp_replace(regexp_replace(p.prosrc, '/\*.*?\*/', ' ', 'gs'),
                        '--[^' || chr(10) || ']*', ' ', 'g')
    into v_body
  from pg_proc p where p.oid = v_oid;

  if v_body !~ '\mfn_create_tenant_organization\M' then
    raise exception 'POST-CONDITION Q3 FAILED: the body does not call fn_create_tenant_organization. A wrapper that does not delegate is a second creation path.';
  end if;
  if v_body ~* '\minsert\s+into\s+(admin\.)?organization\M' then
    raise exception 'POST-CONDITION Q3 FAILED: the body INSERTs admin.organization directly. OH-1 must delegate, never write.';
  end if;
  if v_body ~* '\mupdate\s+(admin\.)?organization\M' or v_body ~* '\mdelete\s+from\s+(admin\.)?organization\M' then
    raise exception 'POST-CONDITION Q3 FAILED: the body UPDATEs or DELETEs admin.organization.';
  end if;
  if v_body !~ '\mfn_is_confirmed_administrator\M' then
    raise exception 'POST-CONDITION Q3 FAILED: the body does not call fn_is_confirmed_administrator. The grant alone is not authorization.';
  end if;
  if v_body !~ '\mfn_caller_user_id\M' then
    raise exception 'POST-CONDITION Q3 FAILED: the body does not derive the caller.';
  end if;

  -- ── Q3b. the signature accepts nothing the caller must not be able to claim ─
  select coalesce(array_to_string(p.proargnames, ','), '') into v_txt
  from pg_proc p where p.oid = v_oid;
  if v_txt ~ '\mp_parent' or v_txt ~ '\mp_provider' or v_txt ~ '\mp_user'
     or v_txt ~ '\mp_caller' or v_txt ~ '\mp_status' or v_txt ~ '\mp_display_order'
     or v_txt ~ '\mp_application' then
    raise exception 'POST-CONDITION Q3b FAILED: the signature accepts a parent, provider, caller, status, display_order or application argument (%). Every one of those is a claim the caller would be making about themselves.', v_txt;
  end if;
  if v_txt <> 'p_organization_code,p_organization_name,p_organization_type,p_country_id,p_state_id,p_city_id,p_time_zone,p_currency_code,p_currency_symbol' then
    raise exception 'POST-CONDITION Q3b FAILED: the argument names are (%), not the primitive''s nine.', v_txt;
  end if;

  -- ── Q3c. it writes nothing else, and nothing D1 owns ──────────────────────
  if v_body ~* '\minsert\s+into\s+(admin\.)?(app_user|user_organization|user_role|user_context|organization_application|role|organization_role|role_application|role_interface_privilege)\M'
     or v_body ~* '\mupdate\s+(admin\.)?(app_user|user_organization|user_role|user_context|organization_application|role|organization_role|role_application|role_interface_privilege)\M'
     or v_body ~* '\mdelete\s+from\s+(admin\.)?(app_user|user_organization|user_role|user_context|organization_application|role|organization_role|role_application|role_interface_privilege)\M' then
    raise exception 'POST-CONDITION Q3c FAILED: the body writes a user, role, membership or application-provisioning table. OH-1 creates an organization and nothing else.';
  end if;

  -- ── Q4. nothing this slice depends on has moved ───────────────────────────
  select string_agg(b.sig || ' moved (' || b.hash_ || ' -> ' ||
                    coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure(b.sig)), chr(13) || chr(10), chr(10)),
                                              chr(13), chr(10))), 12), 'ABSENT') || ')', '; ')
    into v_txt
  from _oh1_fn_before b
  where to_regprocedure(b.sig) is null
     or left(md5(replace(replace(pg_get_functiondef(to_regprocedure(b.sig)), chr(13) || chr(10), chr(10)),
                         chr(13), chr(10))), 12) is distinct from b.hash_;
  if v_txt is not null then
    raise exception 'POST-CONDITION Q4 FAILED: %. OH-1 creates one function and must change nothing else.', v_txt;
  end if;

  -- and their ACLs and owners are untouched too
  select string_agg(b.sig, ', ') into v_txt
  from _oh1_fn_before b
  join pg_proc p on p.oid = to_regprocedure(b.sig)
  where coalesce(array_to_string(p.proacl, ' '), '(null)') is distinct from b.acl
     or pg_get_userbyid(p.proowner) is distinct from b.owner_
     or p.prosecdef is distinct from b.secdef;
  if v_txt is not null then
    raise exception 'POST-CONDITION Q4 FAILED: the ACL, owner or security mode of % changed.', v_txt;
  end if;

  -- ── Q5. admin.organization itself is untouched ────────────────────────────
  select count(*) into v_n from (
    (select polname, cmd, qual, with_check from _oh1_pol_before
     except
     select p.polname, p.polcmd::text,
            coalesce(pg_get_expr(p.polqual, p.polrelid), ''),
            coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '')
     from pg_policy p where p.polrelid = 'admin.organization'::regclass)
    union all
    (select p.polname, p.polcmd::text,
            coalesce(pg_get_expr(p.polqual, p.polrelid), ''),
            coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '')
     from pg_policy p where p.polrelid = 'admin.organization'::regclass
     except
     select polname, cmd, qual, with_check from _oh1_pol_before)
  ) d;
  if v_n <> 0 then
    raise exception 'POST-CONDITION Q5 FAILED: % RLS policy difference(s) on admin.organization. OH-1 changes no policy.', v_n;
  end if;

  select count(*) into v_n from (
    (select tgname, tgtype, tgenabled, def from _oh1_trg_before
     except
     select t.tgname, t.tgtype, t.tgenabled, pg_get_triggerdef(t.oid)
     from pg_trigger t where t.tgrelid = 'admin.organization'::regclass and not t.tgisinternal)
    union all
    (select t.tgname, t.tgtype, t.tgenabled, pg_get_triggerdef(t.oid)
     from pg_trigger t where t.tgrelid = 'admin.organization'::regclass and not t.tgisinternal
     except
     select tgname, tgtype, tgenabled, def from _oh1_trg_before)
  ) d;
  if v_n <> 0 then
    raise exception 'POST-CONDITION Q5 FAILED: % trigger difference(s) on admin.organization. OH-1 changes no trigger.', v_n;
  end if;

  select count(*) into v_n from (
    (select conname, contype, def from _oh1_con_before
     except
     select c.conname, c.contype::text, pg_get_constraintdef(c.oid)
     from pg_constraint c where c.conrelid = 'admin.organization'::regclass)
    union all
    (select c.conname, c.contype::text, pg_get_constraintdef(c.oid)
     from pg_constraint c where c.conrelid = 'admin.organization'::regclass
     except
     select conname, contype, def from _oh1_con_before)
  ) d;
  if v_n <> 0 then
    raise exception 'POST-CONDITION Q5 FAILED: % constraint difference(s) on admin.organization. OH-1 changes no constraint.', v_n;
  end if;

  -- ── Q6. not one row was written, anywhere ─────────────────────────────────
  -- ⚠️ INCLUDING THE D1-OWNED TABLES. This migration creates a function; a row
  --    count that moved would mean something executed that should not have.
  select string_agg(t.label, ', ') into v_txt
  from _oh1_rows_before b,
       lateral (values
         ('admin.organization',             b.organizations,              (select count(*) from admin.organization)),
         ('admin.organization (roots)',     b.roots,                      (select count(*) from admin.organization where parent_organization_id is null)),
         ('admin.organization_application', b.organization_applications,  (select count(*) from admin.organization_application)),
         ('admin.app_user',                 b.app_users,                  (select count(*) from admin.app_user)),
         ('admin.user_organization',        b.user_organizations,         (select count(*) from admin.user_organization)),
         ('admin.user_role',                b.user_roles,                 (select count(*) from admin.user_role))
       ) as t(label, before_, after_)
  where t.before_ is distinct from t.after_;
  if v_txt is not null then
    raise exception 'POST-CONDITION Q6 FAILED: the row count changed for %. OH-1 writes no data.', v_txt;
  end if;

  -- ── Q7. M-D posture survives a new function ───────────────────────────────
  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f'
    and has_function_privilege('public', p.oid, 'EXECUTE');
  if v_n <> 0 then
    raise exception 'POST-CONDITION Q7 FAILED: % function(s) in schema admin are PUBLIC-executable. M-D''s posture must survive every new function.', v_n;
  end if;

  -- ── Q8. the recorded behaviour of the discarded organization_type argument ─
  -- ⚠️ A MEASUREMENT, NOT AN ASSERTION — it changes nothing and fails nothing. It
  --    exists so that the next person to read this file finds the current answer
  --    rather than re-deriving it, and so that the day the primitive starts writing
  --    organization_type, this notice stops matching and someone notices.
  select case when v_body ~ '\mp_organization_type\M' then 'passed through by the wrapper' else 'NOT PASSED THROUGH' end
    into v_txt;
  select regexp_replace(regexp_replace(p.prosrc, '/\*.*?\*/', ' ', 'gs'),
                        '--[^' || chr(10) || ']*', ' ', 'g')
    into v_body
  from pg_proc p
  where p.oid = to_regprocedure('admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)');
  raise notice 'Recorded: p_organization_type is % and the primitive % name organization_type in its INSERT column list — so the column takes its default today.',
    v_txt,
    case when v_body ~ '\morganization_type\M' then 'DOES' else 'does NOT' end;

  raise notice 'OH-1 applied. admin.fn_provider_create_organization created: SECURITY DEFINER, owner postgres, search_path pinned, EXECUTE to authenticated only, PUBLIC/anon/service_role closed. It delegates every insert to fn_create_tenant_organization (8f7848141f6e, unchanged) and writes nothing itself. No policy, trigger, constraint or row changed.';
end
$post$;

commit;
