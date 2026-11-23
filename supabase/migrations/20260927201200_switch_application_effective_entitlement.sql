-- ═══════════════════════════════════════════════════════════════════════════════
-- 20260927201200  —  switch application: effective entitlement  (M-H1)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- ⚠️ REBASED ONTO THE LIVE BODY. An earlier draft of this migration pinned
--    307a1779bc09 — the hash of the admin-schema body in
--    seeds/schema_admin_tables_creation.sql — and refused at P0 against the real
--    database, correctly. That seed body is STALE and is used nowhere in this file:
--    it has no Platform Administrator ceiling at all, admitting an administrator
--    through `v_is_admin or v_is_authorized`. The live body restricts them instead.
--    The authoritative pre-image is the captured live definition, 7b900266c814.
--
-- WHAT THIS CHANGES
--   admin.fn_switch_application(bigint)   7b900266c814 → e0ede75e048b
--   Four lines out, four lines in — the raw provisioning gate, nothing else. The
--   whole diff is reproduced at the bottom of this header. Signature, return type,
--   security posture, owner, search_path and ACL are unchanged and PART 3 asserts
--   each against a PART 0 capture rather than a literal. No row is written.
--
-- THE GAP, MEASURED ON THIS EXACT PRE-IMAGE
--     ORDINARY baseline      effective = true    switch -> ALLOWED
--     ORDINARY root revoked  effective = FALSE   switch -> ALLOWED   ← fail-open
--   M-H separated raw provisioning from effective entitlement: revoking a tenant
--   root deliberately leaves its descendants' rows active, and
--   fn_effective_organization_application turns false for that subtree at once. The
--   gate here never learned that — it asked only whether an active row existed.
--
-- ⚠️ THE REACHABLE GAP IS ON THE ORDINARY-USER PATH ONLY, AND THAT IS WORTH STATING
--    PRECISELY. Measured on the pre-image, a Platform Administrator was already
--    refused in every case the gate would have let through, because their own branch
--    is strictly stronger: it demands confirmation IN THAT ORGANIZATION, an
--    application whose code is 'ROOT', and application.status = true. The new gate
--    still runs ahead of the branch and so tightens both paths, but nothing about
--    the administrator ceiling was relying on the old gate, and nothing about it
--    changes here.
--
-- ⚠️ THE PLATFORM ADMINISTRATOR CEILING IS PRESERVED EXACTLY — NOT RELAXED, NOT
--    RESTRUCTURED, NOT BROADENED. It is a CEILING, not an extra arm: the ADMIN role
--    holds role_application rows for ROOT, MFIN and WFO, so an `or` against the
--    ordinary path would re-admit both products. Platform Root gets ROOT or nothing.
--    PART 1 refuses unless all five of its parts are present in the pre-image, and
--    PART 3 refuses unless all five survive:
--      admin.fn_is_confirmed_administrator()
--      admin.fn_is_confirmed_administrator_in_org(v_active_org_id)
--      a.application_code = 'ROOT'
--      a.status = true
--      'Platform administrators use the Administration application from Druthion Platform Operations.'
--
-- ⚠️ THE ORDINARY-USER PATH IS PRESERVED EXACTLY TOO. user_role ⋈ organization_role
--    ⋈ role_application with all three status checks, and its own message. Entitlement
--    is not authorization: if this half were ever dropped, every member of an entitled
--    organization could open every application it holds. Asserted in both directions.
--
-- ⚠️ NO HIERARCHY LOGIC IS DUPLICATED HERE. One call. The provider / tenant-root /
--    descendant rules, the ceiling, the application-status rule and every fail-closed
--    case live in admin.fn_effective_organization_application (M-H, 20260927201100).
--    PART 3 refuses if this body grows any provider or parent reasoning of its own.
--
-- ⚠️ THIS CAN ONLY REJECT MORE, NEVER LESS — SO NO ACCESS IS BROADENED. The helper's
--    first requirement is exactly the condition being replaced (an active
--    organization_application row for this organization); it then ADDS an active
--    application, an active organization and the tenant ceiling. Every input refused
--    before is still refused, on both paths.
--
-- ⚠️ THE NESTED CALL NEEDS NO GRANT, AND NONE IS MADE. The helper is executable by
--    postgres only. This function is SECURITY DEFINER owned by postgres and EXECUTE
--    on a nested call is checked against the DEFINER, so authenticated reaches the
--    helper through here and still cannot call it directly. PART 1 refuses if that
--    posture is not intact — otherwise every switch would fail at runtime with
--    "permission denied for function", for every user.
--
-- ⚠️ ONE COMMENT IN THE LIVE BODY GOES SLIGHTLY STALE AND IS DELIBERATELY LEFT ALONE.
--    The line above the gate reads "an application that is not provisioned to the
--    active organization is refused for everyone, Platform Root included". Its point —
--    that this check sits ahead of the branch and binds Platform Root too — remains
--    exactly true; only the word "provisioned" is now narrower than what is enforced.
--    Editing it would mean touching a line this migration promised not to touch.
--
-- THE ENTIRE DIFF
--   -  if not exists (
--   -    select 1 from admin.organization_application
--   -    where organization_id = v_active_org_id and application_id = p_application_id and status = true
--   +  if not admin.fn_effective_organization_application(
--   +    v_active_org_id,
--   +    p_application_id
--      ) then
--   -    raise exception 'Application % is not provisioned to the active organization.', p_application_id;
--   +    raise exception 'Application % is not available to the active organization.', p_application_id;
--      end if;
--
-- NOT MODIFIED (asserted in PART 1 and PART 3)
--   admin.fn_effective_organization_application · the M-H trigger and unique index ·
--   the organization_application RLS policies · admin.application ·
--   admin.role_application · admin.organization_role · fn_is_confirmed_administrator ·
--   fn_is_confirmed_administrator_in_org · fn_caller_user_id · admin.user_context ·
--   app_user · user_organization · user_role · Auth · every D1-owned object
--
-- ROLLBACK  supabase/rollbacks/20260927201200_switch_application_effective_entitlement_rollback.sql
--           restores 7b900266c814 — the live body, ceiling included — and reopens the
--           ordinary-user fail-open. Read its header.
-- VERIFIED BY  supabase/probes/switch_application_effective_entitlement_verify.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 0 — BASELINE, captured before anything is written.
-- ═══════════════════════════════════════════════════════════════════════════════
create temp table _mh1_pre on commit drop as
select p.oid::regprocedure::text                                       as signature,
       left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12) as def_hash,
       coalesce(array_to_string(p.proacl, ' '), '(NULL)')              as acl,
       pg_get_userbyid(p.proowner)                                     as owner,
       p.prosecdef                                                     as secdef,
       coalesce(array_to_string(p.proconfig, ','), '')                 as cfg
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.prokind = 'f';

create temp table _mh1_pre_ctx on commit drop as
select user_id, active_organization_id, active_application_id from admin.user_context;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 1 — PREFLIGHT. Every check refuses.
-- ═══════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_sig  text := 'admin.fn_switch_application(bigint)';
  v_eff  text := 'admin.fn_effective_organization_application(bigint,bigint)';
  v_txt  text;
  v_body text;
  v_bad  text;
  v_n    integer;
begin
  -- ── P0. The LIVE pre-image, and nothing else ──────────────────────────────
  -- ⚠️ 7b900266c814, THE CAPTURED LIVE BODY. Not the stale seed body 307a1779bc09,
  --    which has no Platform Administrator ceiling and must never be the target here.
  if to_regprocedure(v_sig) is null then
    raise exception 'PREFLIGHT P0 FAILED: % does not exist.', v_sig;
  end if;
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure(v_sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12) into v_txt;
  if v_txt <> '7b900266c814' then
    raise exception 'PREFLIGHT P0 FAILED: fn_switch_application is % , expected the captured live pre-image 7b900266c814. Re-capture and re-review before applying.', v_txt;
  end if;

  -- ── P1. Signature, posture and search_path are the reviewed ones ──────────
  -- ⚠️ THE DEFINER POSTURE IS LOAD-BEARING. The helper is postgres-only and EXECUTE
  --    on a nested call is checked against the definer. An INVOKER function, or one
  --    owned by anything but postgres, would raise "permission denied for function
  --    fn_effective_organization_application" on every switch, for every user.
  select case when p.prosecdef then '' else 'not SECURITY DEFINER; ' end
         || case when pg_get_userbyid(p.proowner) = 'postgres' then '' else 'owner is ' || pg_get_userbyid(p.proowner) || '; ' end
         || case when coalesce(array_to_string(p.proconfig, ','), '') = 'search_path=admin, pg_temp' then '' else 'search_path is ' || coalesce(array_to_string(p.proconfig, ','), '(unpinned)') || '; ' end
         || case when p.prorettype = 'void'::regtype then '' else 'returns ' || p.prorettype::regtype::text || '; ' end
    into v_txt
  from pg_proc p where p.oid = to_regprocedure(v_sig);
  if v_txt <> '' then
    raise exception 'PREFLIGHT P1 FAILED: %', v_txt;
  end if;

  if not has_function_privilege('authenticated', v_sig, 'EXECUTE') then
    raise exception 'PREFLIGHT P1 FAILED: authenticated cannot execute fn_switch_application. This migration preserves the ACL; it does not create one.';
  end if;

  -- ── P2. The defect is present, and is the shape this change was written for ─
  select regexp_replace(regexp_replace(pg_get_functiondef(to_regprocedure(v_sig)), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g')
    into v_body;
  if v_body ~ '\mfn_effective_organization_application\M' then
    raise exception 'PREFLIGHT P2 FAILED: fn_switch_application ALREADY calls the effective-entitlement helper. Nothing to close.';
  end if;
  if v_body !~* 'from\s+admin\.organization_application' then
    raise exception 'PREFLIGHT P2 FAILED: fn_switch_application does not read admin.organization_application. Its shape is not what this change was reviewed against.';
  end if;

  -- ── P3. M-H is applied, reviewed, and still closed ────────────────────────
  if to_regprocedure(v_eff) is null then
    raise exception 'PREFLIGHT P3 FAILED: % does not exist. M-H (20260927201100) must be applied first.', v_eff;
  end if;
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure(v_eff)), E'\r\n', E'\n'), E'\r', E'\n')), 12) into v_txt;
  if v_txt <> '24f5040133fb' then
    raise exception 'PREFLIGHT P3 FAILED: fn_effective_organization_application is % , expected the reviewed 24f5040133fb. This function is about to become its only consumer.', v_txt;
  end if;
  if has_function_privilege('public', v_eff, 'EXECUTE')
     or has_function_privilege('anon', v_eff, 'EXECUTE')
     or has_function_privilege('authenticated', v_eff, 'EXECUTE')
     or has_function_privilege('service_role', v_eff, 'EXECUTE') then
    raise exception 'PREFLIGHT P3 FAILED: fn_effective_organization_application is executable by a client role. This change relies on the definer boundary, not a grant.';
  end if;

  if not exists (select 1 from pg_trigger
                 where tgrelid = 'admin.organization_application'::regclass
                   and tgname = 'trg_protect_organization_application_scope'
                   and not tgisinternal and tgenabled = 'O') then
    raise exception 'PREFLIGHT P3 FAILED: the M-H structural trigger is absent or disabled. Hardening the read path against a rule the writes no longer obey is half a fix.';
  end if;
  if to_regclass('admin.uq_organization_application_organization_application') is null then
    raise exception 'PREFLIGHT P3 FAILED: the M-H unique index is absent.';
  end if;

  -- ── P4. EVERY PART THIS MIGRATION PROMISES TO PRESERVE, NAMED ─────────────
  -- ⚠️ THE PLATFORM ADMINISTRATOR CEILING AND THE ORDINARY PATH, FRAGMENT BY
  --    FRAGMENT, so a failure says WHICH half is missing rather than only that a hash
  --    moved. Checked against the comment-stripped body, so a header note naming a
  --    fragment cannot satisfy it.
  select string_agg(c.frag, ' | ' order by c.frag) into v_bad
  from (values
    ('admin.fn_caller_user_id()'),
    ('admin.fn_is_confirmed_administrator()'),
    ('admin.fn_is_confirmed_administrator_in_org(v_active_org_id)'),
    ('a.application_code = ''ROOT'''),
    ('a.status = true'),
    ('Platform administrators use the Administration application from Druthion Platform Operations.'),
    ('admin.user_role ur'),
    ('admin.organization_role orole'),
    ('admin.role_application ra'),
    ('orole.status = true'),
    ('ra.status = true'),
    ('ur.status = true'),
    ('You are not authorized to use this application in the active organization.'),
    ('insert into admin.user_context'),
    ('on conflict (user_id) do update'),
    ('No active organization. Switch organization before selecting an application.'),
    ('No active app user found for the current session.'),
    ('An application is required.')
  ) c(frag)
  where position(c.frag in v_body) = 0;
  if v_bad is not null then
    raise exception 'PREFLIGHT P4 FAILED: the pre-image is missing parts this change preserves: %', v_bad;
  end if;

  -- ── P5. The M-D posture ───────────────────────────────────────────────────
  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f' and has_function_privilege('public', p.oid, 'EXECUTE');
  if v_n <> 0 then
    raise exception 'PREFLIGHT P5 FAILED: % admin function(s) are already PUBLIC-executable.', v_n;
  end if;

  select coalesce(array_to_string(p.proacl, ' '), '(NULL)') into v_txt from pg_proc p where p.oid = to_regprocedure(v_sig);
  raise notice 'Preflight passed: fn_switch_application at the captured live pre-image 7b900266c814, raw gate present, Platform Administrator ceiling and ordinary path both intact, M-H installed and closed, ACL to preserve = [%].', v_txt;
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 2 — THE FUNCTION.
--
-- ⚠️ CREATE OR REPLACE, NEVER DROP. DROP would restore PUBLIC EXECUTE and discard
--    the authenticated/service_role grants this function needs to be callable from
--    the app at all. CREATE OR REPLACE preserves proacl byte for byte, which is why
--    PART 3 asserts the ACL is unchanged rather than re-granting it.
--
-- The captured LIVE body, reproduced verbatim, with the four-line gate replacement
-- applied mechanically — not retyped. A diff against 7b900266c814 shows four lines
-- out and four lines in, and nothing else.
-- ═══════════════════════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION admin.fn_switch_application(p_application_id bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_user_id bigint;
  v_active_org_id bigint;
  v_authorized boolean;
begin
  v_user_id := admin.fn_caller_user_id();
  if v_user_id is null then
    raise exception 'No active app user found for the current session.';
  end if;
  if p_application_id is null then
    raise exception 'An application is required.';
  end if;

  select active_organization_id into v_active_org_id from admin.user_context where user_id = v_user_id;
  if v_active_org_id is null then
    raise exception 'No active organization. Switch organization before selecting an application.';
  end if;

  -- Unchanged, and deliberately ahead of the branch: an application that is not provisioned to
  -- the active organization is refused for everyone, Platform Root included.
  if not admin.fn_effective_organization_application(
    v_active_org_id,
    p_application_id
  ) then
    raise exception 'Application % is not available to the active organization.', p_application_id;
  end if;

  if admin.fn_is_confirmed_administrator() then
    -- ⚠️ A CEILING, NOT AN EXTRA ARM. See the header: the ADMIN role holds role_application rows
    --    for ROOT, MFIN and WFO, so an `or` against the ordinary path below would re-admit both
    --    products. Platform Root gets ROOT or nothing, and only from within the control plane.
    v_authorized :=
      admin.fn_is_confirmed_administrator_in_org(v_active_org_id)
      and exists (
        select 1 from admin.application a
        where a.application_id = p_application_id
          and a.application_code = 'ROOT'
          and a.status = true
      );

    if not v_authorized then
      raise exception 'Platform administrators use the Administration application from Druthion Platform Operations.';
    end if;
  else
    select exists (
      select 1
      from admin.user_role ur
      join admin.organization_role orole
        on orole.organization_id = v_active_org_id and orole.role_id = ur.role_id and orole.status = true
      join admin.role_application ra
        on ra.role_id = ur.role_id and ra.application_id = p_application_id and ra.status = true
      where ur.user_id = v_user_id and ur.organization_id = v_active_org_id and ur.status = true
    ) into v_authorized;

    if not v_authorized then
      raise exception 'You are not authorized to use this application in the active organization.';
    end if;
  end if;

  insert into admin.user_context (user_id, active_organization_id, active_application_id, updated_at)
  values (v_user_id, v_active_org_id, p_application_id, now())
  on conflict (user_id) do update
  set active_application_id = excluded.active_application_id,
      updated_at = now();
end;
$function$
;

comment on function admin.fn_switch_application(bigint) is
  'Sets the active application for the caller''s active organization. Three gates, in order and all preserved: the organization must be EFFECTIVELY entitled to the application (admin.fn_effective_organization_application - provisioned, application active, organization active, and within its tenant root''s entitlement); then a confirmed Platform Administrator may use ROOT only, and only where they are confirmed in that organization; otherwise the caller must hold an active role in that organization carrying that application. Entitlement is recomputed on every call, so a revoked tenant-root entitlement blocks its descendants immediately even though their provisioning rows remain.';

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 3 — POST-CONDITIONS.
-- ═══════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_sig  text := 'admin.fn_switch_application(bigint)';
  v_eff  text := 'admin.fn_effective_organization_application(bigint,bigint)';
  v_txt  text;
  v_bad  text;
  v_body text;
  v_n    integer;
begin
  -- ── Q1. The reviewed post-image ───────────────────────────────────────────
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure(v_sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12) into v_txt;
  if v_txt <> 'e0ede75e048b' then
    raise exception 'POST-CONDITION Q1 FAILED: fn_switch_application is % , expected e0ede75e048b.', v_txt;
  end if;

  -- ── Q2. Signature, posture, owner, search_path and ACL all survived ───────
  select case when a.acl is distinct from b.acl then 'ACL changed: [' || b.acl || '] -> [' || a.acl || ']; ' else '' end
         || case when a.owner is distinct from b.owner then 'owner changed: ' || b.owner || ' -> ' || a.owner || '; ' else '' end
         || case when a.secdef is distinct from b.secdef then 'SECURITY DEFINER changed; ' else '' end
         || case when a.cfg is distinct from b.cfg then 'search_path changed: [' || b.cfg || '] -> [' || a.cfg || ']; ' else '' end
    into v_txt
  from _mh1_pre b
  join (select p.oid::regprocedure::text as signature,
               coalesce(array_to_string(p.proacl, ' '), '(NULL)') as acl,
               pg_get_userbyid(p.proowner) as owner, p.prosecdef as secdef,
               coalesce(array_to_string(p.proconfig, ','), '') as cfg
        from pg_proc p join pg_namespace n on n.oid = p.pronamespace
        where n.nspname = 'admin' and p.prokind = 'f') a on a.signature = b.signature
  where b.signature = v_sig;
  if coalesce(v_txt, 'the signature changed — an overload was created instead of replacing') <> '' then
    raise exception 'POST-CONDITION Q2 FAILED: %', v_txt;
  end if;

  -- ── Q3. THE GATE CHANGED, AND ONLY THE GATE ───────────────────────────────
  select regexp_replace(regexp_replace(pg_get_functiondef(to_regprocedure(v_sig)), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g')
    into v_body;
  if v_body !~ '\mfn_effective_organization_application\M' then
    raise exception 'POST-CONDITION Q3 FAILED: the body does not call fn_effective_organization_application.';
  end if;
  if v_body ~* 'from\s+admin\.organization_application' then
    raise exception 'POST-CONDITION Q3 FAILED: the body still reads admin.organization_application directly. The gate was to be REPLACED, not supplemented.';
  end if;
  if position('is not provisioned to the active organization' in v_body) > 0 then
    raise exception 'POST-CONDITION Q3 FAILED: the old gate''s message is still in the body.';
  end if;

  -- ⚠️ AND NO HIERARCHY LOGIC LEAKED IN. The rule must live in one place; a body that
  --    resolved the provider or walked parents itself would be a second, silently
  --    diverging copy of it.
  if v_body ~ '\m(fn_provider_organization_id|fn_tenant_root_organization_id|parent_organization_id)\M' then
    raise exception 'POST-CONDITION Q3 FAILED: the body now contains hierarchy reasoning of its own. It must delegate entirely to fn_effective_organization_application.';
  end if;

  -- ── Q4. THE CEILING AND THE ORDINARY PATH BOTH SURVIVED, FRAGMENT BY FRAGMENT ─
  -- ⚠️ THE SAME LIST PART 1 REQUIRED IN THE PRE-IMAGE. If the Platform Administrator
  --    ceiling lost a part, an administrator could reach MFIN or WFO; if the ordinary
  --    path lost one, every member of an entitled organization could open everything
  --    it holds. Neither failure would move the entitlement gate this migration is
  --    named for, so neither would be caught by Q3 alone.
  select string_agg(c.frag, ' | ' order by c.frag) into v_bad
  from (values
    ('admin.fn_caller_user_id()'),
    ('admin.fn_is_confirmed_administrator()'),
    ('admin.fn_is_confirmed_administrator_in_org(v_active_org_id)'),
    ('a.application_code = ''ROOT'''),
    ('a.status = true'),
    ('Platform administrators use the Administration application from Druthion Platform Operations.'),
    ('admin.user_role ur'),
    ('admin.organization_role orole'),
    ('admin.role_application ra'),
    ('orole.status = true'),
    ('ra.status = true'),
    ('ur.status = true'),
    ('You are not authorized to use this application in the active organization.'),
    ('insert into admin.user_context'),
    ('on conflict (user_id) do update'),
    ('No active organization. Switch organization before selecting an application.'),
    ('No active app user found for the current session.'),
    ('An application is required.')
  ) c(frag)
  where position(c.frag in v_body) = 0;
  if v_bad is not null then
    raise exception 'POST-CONDITION Q4 FAILED: the Platform Administrator ceiling or the ordinary authorization path lost: %', v_bad;
  end if;

  -- ⚠️ AND THE CEILING IS STILL A CEILING, NOT AN EXTRA ARM. The administrator branch
  --    must remain an if/else against the ordinary path — an `or` would re-admit MFIN
  --    and WFO, which the ADMIN role does hold role_application rows for.
  if v_body !~ 'if\s+admin\.fn_is_confirmed_administrator\(\)\s+then' or v_body !~ '\melse\M' then
    raise exception 'POST-CONDITION Q4 FAILED: the administrator branch is no longer an if/else ceiling over the ordinary path.';
  end if;

  -- ── Q5. Exactly ONE definition moved, across the whole schema ─────────────
  select string_agg(q.line, '; ') into v_bad from (
    select a.signature || ' (' || b.def_hash || ' -> ' || a.def_hash || ')' as line
    from _mh1_pre b
    join (select p.oid::regprocedure::text as signature,
                 left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12) as def_hash,
                 coalesce(array_to_string(p.proacl, ' '), '(NULL)') as acl
          from pg_proc p join pg_namespace n on n.oid = p.pronamespace
          where n.nspname = 'admin' and p.prokind = 'f') a on a.signature = b.signature
    where (a.def_hash is distinct from b.def_hash or a.acl is distinct from b.acl)
      and a.signature <> v_sig
    order by a.signature) q;
  if v_bad is not null then
    raise exception 'POST-CONDITION Q5 FAILED: definitions or ACLs changed that this migration does not touch: %', v_bad;
  end if;

  select string_agg(a.signature, ', ' order by a.signature) into v_bad
  from (select p.oid::regprocedure::text as signature
        from pg_proc p join pg_namespace n on n.oid = p.pronamespace
        where n.nspname = 'admin' and p.prokind = 'f') a
  left join _mh1_pre b on b.signature = a.signature
  where b.signature is null;
  if v_bad is not null then
    raise exception 'POST-CONDITION Q5 FAILED: unexpected new function(s) in admin: %', v_bad;
  end if;

  select string_agg(b.signature, ', ' order by b.signature) into v_bad
  from _mh1_pre b
  left join (select p.oid::regprocedure::text as signature
             from pg_proc p join pg_namespace n on n.oid = p.pronamespace
             where n.nspname = 'admin' and p.prokind = 'f') a on a.signature = b.signature
  where a.signature is null;
  if v_bad is not null then
    raise exception 'POST-CONDITION Q5 FAILED: function(s) disappeared from admin: %', v_bad;
  end if;

  -- ── Q6. No grant was made, and the M-D posture held ───────────────────────
  if has_function_privilege('public', v_eff, 'EXECUTE')
     or has_function_privilege('anon', v_eff, 'EXECUTE')
     or has_function_privilege('authenticated', v_eff, 'EXECUTE')
     or has_function_privilege('service_role', v_eff, 'EXECUTE') then
    raise exception 'POST-CONDITION Q6 FAILED: fn_effective_organization_application is now executable by a client role.';
  end if;
  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f' and has_function_privilege('public', p.oid, 'EXECUTE');
  if v_n <> 0 then
    raise exception 'POST-CONDITION Q6 FAILED: % admin function(s) are PUBLIC-executable after this migration.', v_n;
  end if;

  -- ── Q7. No row was written ────────────────────────────────────────────────
  select count(*) into v_n from (
    (select user_id, active_organization_id, active_application_id from admin.user_context
     except all select user_id, active_organization_id, active_application_id from _mh1_pre_ctx)
    union all
    (select user_id, active_organization_id, active_application_id from _mh1_pre_ctx
     except all select user_id, active_organization_id, active_application_id from admin.user_context)) d;
  if v_n <> 0 then
    raise exception 'POST-CONDITION Q7 FAILED: % user_context row(s) differ. This migration must not write data.', v_n;
  end if;

  raise notice 'M-H1 applied. Switching now requires EFFECTIVE entitlement before either authorization path: a revoked tenant-root entitlement blocks its descendants immediately. The Platform Administrator ROOT-only ceiling and the ordinary role/application path are both byte-identical to the live pre-image. No grant, no row, no other object changed.';
end $$;

commit;

notify pgrst, 'reload schema';
