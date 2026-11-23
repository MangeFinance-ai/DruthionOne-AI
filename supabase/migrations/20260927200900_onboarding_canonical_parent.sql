-- ═══════════════════════════════════════════════════════════════════════════════
-- 20260927200900  —  onboarding creates the organization through the canonical
--                     primitive  (D1 integration, "D1-1")
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- ⚠️ THIS IS A DEVELOPER 1 MIGRATION. It changes exactly one D1-owned object:
--    admin.fn_complete_organization_onboarding. It touches no D2 object, creates
--    nothing, grants nothing and revokes nothing. D2's M-G
--    (20260927200800) MUST already be live — PART 1 refuses otherwise.
--
--    ⚠️ COORDINATE BEFORE APPLYING. Once this lands, M-G's rollback refuses to run
--       (its guard R2 sees this function as a consumer of the creation primitive).
--       The two must be reverted in the reverse order they were applied:
--       this migration first, then M-G.
--
-- WHAT THIS CHANGES
--   admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,
--                                             text,text,text,bigint[])
--     18af20d6fd92 → 223234b33db3
--   Signature, return type, security posture, owner and ACL are all unchanged, and
--   PART 3 asserts each of them rather than assuming.
--
-- THE CHANGE, IN FULL
--   Removed — the global display_order calculation and the direct organization INSERT:
--     select coalesce(max(display_order), 0) + 1 into v_display_order from admin.organization;
--     insert into admin.organization (organization_code, organization_name, country_id,
--       state_id, city_id, time_zone, currency_code, currency_symbol, display_order, status)
--     values (...) returning organization_id into v_org_id;
--   Removed — the now-unused local:
--     v_display_order int;
--   Added — one scalar assignment:
--     v_org_id := admin.fn_create_tenant_organization(
--                   p_organization_code, p_organization_name, p_organization_type,
--                   p_country_id, p_state_id, p_city_id,
--                   p_time_zone, p_currency_code, p_currency_symbol);
--   Nothing else. Not one other statement, variable, guard or returned key.
--
-- ⚠️ WHY THE DEFECT WAS INVISIBLE. The old INSERT simply omitted
--    parent_organization_id from its column list, so every organization self-service
--    signup created was a NON-PROVIDER ROOT — outside the canonical hierarchy, with
--    fn_tenant_root_organization_id returning NULL for it and its entire subtree, and
--    every later reparent inside it refused. No error, no warning, no failing test.
--
-- WHAT IS DELIBERATELY NOT TOUCHED (asserted in PART 1 and PART 3)
--   the auth.uid() gate · the "no active app user" refusal · the "already belongs to an
--   organization" refusal · the required-field guards · the duplicate-code guard · the
--   application-validity guard · the FULL_ACCESS lookup · the app_user pointer update ·
--   user_organization · role · organization_role · organization_application ·
--   role_application · role_interface_privilege · user_role · the first-selected-
--   application default rule · the returned jsonb payload and every key in it
--
-- ATOMICITY
--   A nested SECURITY DEFINER call runs in the SAME transaction. If the membership,
--   role or application provisioning after it fails, the organization row rolls back
--   with the entire onboarding call, exactly as before. PART 3 does not assert this —
--   the probe does, by forcing a failure after creation and proving nothing persists.
--
-- PRIVILEGE
--   ⚠️ NO GRANT IS MADE, AND NONE IS NEEDED. admin.fn_create_tenant_organization is
--      executable by postgres only. This function is SECURITY DEFINER owned by
--      postgres, and EXECUTE on a nested call is checked against the DEFINER, not the
--      session role — so authenticated and service_role reach the primitive through
--      this function and still cannot call it directly. PART 3 asserts the primitive's
--      ACL is byte-identical to what PART 0 captured.
--
-- ROLLBACK  supabase/rollbacks/20260927200900_onboarding_canonical_parent_rollback.sql
--           restores 18af20d6fd92 — which reinstates the NULL-parent INSERT. Read its
--           header before running it.
-- VERIFIED BY  supabase/probes/onboarding_canonical_parent_verify.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 0 — BASELINE. Captured before anything is written so PART 3 can prove that
-- exactly one definition moved, that its own ACL survived CREATE OR REPLACE, and
-- that the D2 primitive's ACL was not quietly widened to make the call work. TEMP,
-- dropped at commit.
-- ═══════════════════════════════════════════════════════════════════════════════
create temp table _d1_pre on commit drop as
select p.oid::regprocedure::text                                       as signature,
       left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12) as def_hash,
       coalesce(array_to_string(p.proacl, ' '), '(NULL)')              as acl,
       pg_get_userbyid(p.proowner)                                     as owner,
       p.prosecdef                                                     as secdef
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.prokind = 'f';

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 1 — PREFLIGHT. Every check refuses. None adapts.
-- ═══════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_sig      text := 'admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])';
  v_prim     text := 'admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)';
  v_txt      text;
  v_bad      text;
  v_n        integer;
  v_provider bigint;
begin
  -- ── P0. The function being replaced is EXACTLY the reviewed pre-image ──────
  -- ⚠️ IF THIS HAS ALREADY BEEN PATCHED, OR PATCHED DIFFERENTLY, THIS MIGRATION
  --    STOPS. Re-running it over an unknown body would overwrite work nobody
  --    reviewed, in a function that owns identity provisioning.
  if to_regprocedure(v_sig) is null then
    raise exception 'PREFLIGHT P0 FAILED: % does not exist.', v_sig;
  end if;
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure(v_sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12) into v_txt;
  if v_txt <> '18af20d6fd92' then
    raise exception 'PREFLIGHT P0 FAILED: fn_complete_organization_onboarding is % , expected the reviewed pre-image 18af20d6fd92.', v_txt;
  end if;

  -- ── P1. This function is SECURITY DEFINER owned by postgres ───────────────
  -- ⚠️ THIS IS WHAT MAKES THE NESTED CALL LEGAL WITHOUT A GRANT. EXECUTE on a
  --    nested call is checked against the definer. If this function were INVOKER,
  --    or owned by anything but postgres, the patched body would fail at runtime
  --    with "permission denied for function fn_create_tenant_organization" — for
  --    every new customer, at signup, in production.
  select case when p.prosecdef then '' else 'not SECURITY DEFINER; ' end
         || case when pg_get_userbyid(p.proowner) = 'postgres' then '' else 'owner is ' || pg_get_userbyid(p.proowner) || '; ' end
    into v_txt
  from pg_proc p where p.oid = to_regprocedure(v_sig);
  if v_txt <> '' then
    raise exception 'PREFLIGHT P1 FAILED: the nested call would not be permitted: %', v_txt;
  end if;

  -- ── P2. D2's creation primitive is present, reviewed, and still closed ────
  if to_regprocedure(v_prim) is null then
    raise exception 'PREFLIGHT P2 FAILED: % does not exist. D2 migration 20260927200800 (M-G) must be applied first.', v_prim;
  end if;
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure(v_prim)), E'\r\n', E'\n'), E'\r', E'\n')), 12) into v_txt;
  if v_txt <> '8f7848141f6e' then
    raise exception 'PREFLIGHT P2 FAILED: fn_create_tenant_organization is % , expected the reviewed 8f7848141f6e.', v_txt;
  end if;
  select case when p.prosecdef then '' else 'not SECURITY DEFINER; ' end
         || case when pg_get_userbyid(p.proowner) = 'postgres' then '' else 'owner is ' || pg_get_userbyid(p.proowner) || '; ' end
         || case when p.prorettype = 'bigint'::regtype then '' else 'returns ' || p.prorettype::regtype::text || '; ' end
    into v_txt
  from pg_proc p where p.oid = to_regprocedure(v_prim);
  if v_txt <> '' then
    raise exception 'PREFLIGHT P2 FAILED: the creation primitive posture is wrong: %', v_txt;
  end if;
  if has_function_privilege('public', v_prim, 'EXECUTE')
     or has_function_privilege('anon', v_prim, 'EXECUTE')
     or has_function_privilege('authenticated', v_prim, 'EXECUTE')
     or has_function_privilege('service_role', v_prim, 'EXECUTE') then
    raise exception 'PREFLIGHT P2 FAILED: fn_create_tenant_organization is executable by a client role. This migration relies on the definer boundary, not on a grant — investigate before proceeding.';
  end if;

  -- ── P3. The hierarchy the primitive writes into is the M-G one ────────────
  -- Not strictly required for this function to run, but a signup that succeeds into
  -- a hierarchy whose rules are not the reviewed ones is not the change that was
  -- signed off.
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure('admin.fn_protect_organization_hierarchy()')), E'\r\n', E'\n'), E'\r', E'\n')), 12) into v_txt;
  if v_txt is distinct from '7bf95f66229e' then
    raise exception 'PREFLIGHT P3 FAILED: fn_protect_organization_hierarchy is % , expected the post-M-G body 7bf95f66229e.', coalesce(v_txt, 'ABSENT');
  end if;
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure('admin.fn_tenant_root_organization_id(bigint)')), E'\r\n', E'\n'), E'\r', E'\n')), 12) into v_txt;
  if v_txt is distinct from 'c18594894495' then
    raise exception 'PREFLIGHT P3 FAILED: fn_tenant_root_organization_id is % , expected c18594894495.', coalesce(v_txt, 'ABSENT');
  end if;

  -- ── P4. The provider resolves to exactly one active root ──────────────────
  -- The primitive checks this too, at call time. Checking it here means a broken
  -- marker is found at deploy, not by the first customer who tries to sign up.
  execute 'select admin.fn_provider_organization_id()' into v_provider;
  if v_provider is null then
    raise exception 'PREFLIGHT P4 FAILED: the provider resolver returned NULL. Signup would fail closed for every new customer.';
  end if;
  select count(*) into v_n from admin.organization o
  where o.organization_id = v_provider and o.parent_organization_id is null and o.status = true;
  if v_n <> 1 then
    raise exception 'PREFLIGHT P4 FAILED: the provider (organization_id %) is not a single active root — found % row(s).', v_provider, v_n;
  end if;

  -- ── P5. Every D1-owned relation and column this function still writes ─────
  -- ⚠️ THE POINT IS THE UNCHANGED PART. This migration edits one statement; if the
  --    surrounding provisioning no longer matches the schema, the review that said
  --    "nothing else changes" was made against a different database.
  select string_agg(c.rel || '.' || c.col, ', ' order by c.rel, c.col) into v_bad
  from (values
    ('app_user','organization_id'), ('app_user','auth_user_id'), ('app_user','user_id'), ('app_user','status'),
    ('user_organization','user_id'), ('user_organization','organization_id'), ('user_organization','is_primary'), ('user_organization','status'),
    ('role','role_code'), ('role','role_name'), ('role','role_description'), ('role','organization_id'), ('role','application_id'), ('role','status'),
    ('organization_role','organization_id'), ('organization_role','role_id'), ('organization_role','status'),
    ('organization_application','organization_id'), ('organization_application','application_id'), ('organization_application','is_default'),
    ('organization_application','provisioned_at'), ('organization_application','provisioned_by'), ('organization_application','created_by'), ('organization_application','updated_by'),
    ('role_application','role_id'), ('role_application','application_id'), ('role_application','status'),
    ('role_interface_privilege','role_id'), ('role_interface_privilege','interface_id'), ('role_interface_privilege','privilege_id'), ('role_interface_privilege','effect'), ('role_interface_privilege','status'),
    ('user_role','user_id'), ('user_role','role_id'), ('user_role','organization_id'), ('user_role','application_id'), ('user_role','module_id'), ('user_role','interface_id'), ('user_role','status'),
    ('application','application_id'), ('application','route'), ('application','status'),
    ('application_interface','application_id'), ('application_interface','module_id'), ('application_interface','interface_id'), ('application_interface','status'),
    ('privilege','privilege_id'), ('privilege','privilege_code')
  ) c(rel, col)
  where not exists (select 1 from information_schema.columns
                    where table_schema = 'admin' and table_name = c.rel and column_name = c.col);
  if v_bad is not null then
    raise exception 'PREFLIGHT P5 FAILED: relation(s)/column(s) this function writes are missing: %', v_bad;
  end if;

  -- ── P6. The M-D posture, before and after ─────────────────────────────────
  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f'
    and has_function_privilege('public', p.oid, 'EXECUTE');
  if v_n <> 0 then
    raise exception 'PREFLIGHT P6 FAILED: % admin function(s) are already PUBLIC-executable.', v_n;
  end if;

  select coalesce(array_to_string(p.proacl, ' '), '(NULL)') into v_txt from pg_proc p where p.oid = to_regprocedure(v_sig);
  raise notice 'Preflight passed: provider organization_id = %, onboarding pre-image 18af20d6fd92, primitive 8f7848141f6e closed to every client role, onboarding ACL to preserve = [%].', v_provider, v_txt;
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 2 — THE FUNCTION.
--
-- ⚠️ CREATE OR REPLACE, NEVER DROP. DROP would restore PUBLIC EXECUTE on the
--    replacement (PostgreSQL grants it on every new function and ALTER DEFAULT
--    PRIVILEGES cannot subtract it), discard the authenticated/service_role grants
--    this function needs, and silently drop anything that depends on it. CREATE OR
--    REPLACE preserves proacl byte for byte — which is why PART 3 asserts the ACL is
--    unchanged rather than re-granting it.
--
-- Reproduced in full below, verbatim from the live catalog, with the single change
-- described in the header. Diffing this against 18af20d6fd92 should show exactly one
-- statement removed, one local removed, and one assignment added.
-- ═══════════════════════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION admin.fn_complete_organization_onboarding(p_organization_code text, p_organization_name text, p_organization_type text, p_country_id bigint, p_state_id bigint, p_city_id bigint, p_time_zone text, p_currency_code text, p_currency_symbol text, p_application_ids bigint[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller_auth_id uuid := auth.uid();
  v_user_id bigint;
  v_existing_org_id bigint;
  v_org_id bigint;
  v_role_id bigint;
  v_role_code text;
  v_full_access_privilege_id bigint;
  v_invalid_application_ids bigint[];
  v_default_application_id bigint;
  v_default_application_route text;
begin
  if v_caller_auth_id is null then
    raise exception 'Not authenticated.';
  end if;

  select user_id, organization_id into v_user_id, v_existing_org_id
  from admin.app_user
  where auth_user_id = v_caller_auth_id and status = true;

  if v_user_id is null then
    raise exception 'No active app user found for the current session.';
  end if;
  if v_existing_org_id is not null then
    raise exception 'This account already belongs to an organization.';
  end if;

  if p_organization_code is null or btrim(p_organization_code) = '' then
    raise exception 'Organization code is required.';
  end if;
  if p_organization_name is null or btrim(p_organization_name) = '' then
    raise exception 'Organization name is required.';
  end if;
  if p_country_id is null or p_state_id is null or p_city_id is null then
    raise exception 'Country, state, and city are required.';
  end if;
  if p_application_ids is null or array_length(p_application_ids, 1) is null then
    raise exception 'Select at least one application.';
  end if;

  if exists (select 1 from admin.organization where organization_code = upper(btrim(p_organization_code))) then
    raise exception 'Organization code % is already in use.', upper(btrim(p_organization_code));
  end if;

  select array_agg(a) into v_invalid_application_ids
  from unnest(p_application_ids) as a
  where not exists (select 1 from admin.application where application_id = a and status = true);
  if v_invalid_application_ids is not null then
    raise exception 'One or more selected applications are invalid.'
      using detail = jsonb_build_object('rejected_application_ids', v_invalid_application_ids)::text;
  end if;

  select privilege_id into v_full_access_privilege_id from admin.privilege where privilege_code = 'FULL_ACCESS';
  if v_full_access_privilege_id is null then
    raise exception 'The FULL_ACCESS privilege is not configured in this environment.';
  end if;

  -- The canonical tenant organization is created by the D2-owned primitive, which resolves
  -- the platform provider internally, writes parent_organization_id itself, and takes
  -- display_order as the next position among the PROVIDER'S CHILDREN under a
  -- transaction-scoped advisory lock. Code/name normalisation, the required-field guards
  -- and the duplicate-code refusal moved with it and are unchanged in wording.
  --
  -- ⚠️ A SCALAR ASSIGNMENT, NEVER A PREDICATE. fn_create_tenant_organization is VOLATILE;
  --    placing it in a WHERE clause would have PostgreSQL evaluate it once per scanned row,
  --    and the second evaluation fails with "Organization code X is already in use".
  --
  -- ⚠️ NO GRANT IS NEEDED AND NONE IS MADE. The primitive is executable by postgres only.
  --    This function is SECURITY DEFINER owned by postgres, and EXECUTE on a nested call is
  --    checked against the definer, not the session role. authenticated and service_role
  --    still cannot reach the primitive directly.
  --
  -- Same transaction, so onboarding stays atomic: if the membership, role or application
  -- provisioning below fails, the organization row rolls back with the whole call.
  v_org_id := admin.fn_create_tenant_organization(
                p_organization_code,
                p_organization_name,
                p_organization_type,
                p_country_id,
                p_state_id,
                p_city_id,
                p_time_zone,
                p_currency_code,
                p_currency_symbol);

  update admin.app_user set organization_id = v_org_id where user_id = v_user_id;

  insert into admin.user_organization (user_id, organization_id, is_primary, status)
  values (v_user_id, v_org_id, true, true);

  v_default_application_id := p_application_ids[1];

  v_role_code := upper(btrim(p_organization_code)) || '_ADMIN';
  insert into admin.role (role_code, role_name, role_description, organization_id, application_id, status)
  values (v_role_code, 'Organization Administrator', 'Root administrator for ' || btrim(p_organization_name) || ', created at signup.', v_org_id, v_default_application_id, true)
  returning role_id into v_role_id;

  insert into admin.organization_role (organization_id, role_id, status)
  values (v_org_id, v_role_id, true);

  insert into admin.organization_application (organization_id, application_id, status, is_default, provisioned_at, provisioned_by, created_by, updated_by)
  select v_org_id, a, true, (a = v_default_application_id), now(), v_caller_auth_id, v_caller_auth_id, v_caller_auth_id
  from unnest(p_application_ids) as a;

  insert into admin.role_application (role_id, application_id, status)
  select v_role_id, a, true from unnest(p_application_ids) as a;

  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  select v_role_id, ai.interface_id, v_full_access_privilege_id, 'ALLOW', true
  from admin.application_interface ai
  where ai.application_id = any(p_application_ids) and ai.status = true;

  insert into admin.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
  select v_user_id, v_role_id, v_org_id, ai.application_id, ai.module_id, ai.interface_id, true
  from admin.application_interface ai
  where ai.application_id = any(p_application_ids) and ai.status = true;

  select route into v_default_application_route from admin.application where application_id = v_default_application_id;

  return jsonb_build_object(
    'organization_id', v_org_id,
    'role_id', v_role_id,
    'default_application_id', v_default_application_id,
    'default_application_route', v_default_application_route
  );
end;
$function$;

comment on function admin.fn_complete_organization_onboarding(text, text, text, bigint, bigint, bigint, text, text, text, bigint[]) is
  'Self-service signup, step 2 of 2: creates the organization through admin.fn_create_tenant_organization (a direct child of the platform provider), the caller''s own is_primary user_organization membership, an organization-scoped Root Administrator role (never the global ADMIN role_code), and provisions the selected applications. Refuses if the caller already belongs to an organization.';

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 3 — POST-CONDITIONS.
-- ═══════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_sig  text := 'admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])';
  v_prim text := 'admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)';
  v_txt  text;
  v_bad  text;
  v_body text;
  v_n    integer;
begin
  -- ── Q1. The reviewed post-image ───────────────────────────────────────────
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure(v_sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12) into v_txt;
  if v_txt <> '223234b33db3' then
    raise exception 'POST-CONDITION Q1 FAILED: fn_complete_organization_onboarding is % , expected 223234b33db3.', v_txt;
  end if;

  -- ── Q2. Signature, posture, owner and ACL all survived ────────────────────
  -- ⚠️ THE ACL IS COMPARED TO THE PART 0 CAPTURE, NOT TO A LITERAL. A literal would
  --    encode this environment's grants into the migration and fail in another.
  select case when a.acl is distinct from b.acl then 'ACL changed: [' || b.acl || '] -> [' || a.acl || ']; ' else '' end
         || case when a.owner is distinct from b.owner then 'owner changed: ' || b.owner || ' -> ' || a.owner || '; ' else '' end
         || case when a.secdef is distinct from b.secdef then 'SECURITY DEFINER changed; ' else '' end
    into v_txt
  from _d1_pre b
  join (select p.oid::regprocedure::text as signature,
               coalesce(array_to_string(p.proacl, ' '), '(NULL)') as acl,
               pg_get_userbyid(p.proowner) as owner, p.prosecdef as secdef
        from pg_proc p join pg_namespace n on n.oid = p.pronamespace
        where n.nspname = 'admin' and p.prokind = 'f') a on a.signature = b.signature
  where b.signature = v_sig;
  if coalesce(v_txt, 'the function signature changed — a new overload was created instead of replacing the old one') <> '' then
    raise exception 'POST-CONDITION Q2 FAILED: %', v_txt;
  end if;

  -- ── Q3. The defect is actually gone, and the primitive is actually used ───
  -- ⚠️ ASSERTED AGAINST THE COMMENT-STRIPPED BODY. A header note naming the old
  --    INSERT would otherwise satisfy or defeat these three checks by accident.
  select regexp_replace(regexp_replace(pg_get_functiondef(to_regprocedure(v_sig)), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g')
    into v_body;
  if v_body ~* 'insert\s+into\s+admin\.organization\s*\(' then
    raise exception 'POST-CONDITION Q3 FAILED: the body still contains a direct INSERT into admin.organization.';
  end if;
  if v_body ~ '\mv_display_order\M' then
    raise exception 'POST-CONDITION Q3 FAILED: the obsolete v_display_order local is still present.';
  end if;
  if v_body !~ '\mfn_create_tenant_organization\M' then
    raise exception 'POST-CONDITION Q3 FAILED: the body does not call fn_create_tenant_organization.';
  end if;

  -- ── Q4. Every unchanged write is still there ──────────────────────────────
  -- ⚠️ THE REVIEW SAID "NOTHING ELSE CHANGES". This is that claim, checked. The
  --    hash in Q1 already pins the body exactly; these named assertions exist so a
  --    future reviewer reading a FAILURE learns WHICH provisioning step vanished,
  --    rather than only that some hash moved.
  select string_agg(c.frag, ', ' order by c.frag) into v_bad
  from (values
    ('update admin.app_user set organization_id'),
    ('insert into admin.user_organization'),
    ('insert into admin.role '),
    ('insert into admin.organization_role'),
    ('insert into admin.organization_application'),
    ('insert into admin.role_application'),
    ('insert into admin.role_interface_privilege'),
    ('insert into admin.user_role'),
    ('This account already belongs to an organization.'),
    ('No active app user found for the current session.'),
    ('Not authenticated.'),
    ('is already in use'),
    ('FULL_ACCESS'),
    ('default_application_route')
  ) c(frag)
  where position(c.frag in v_body) = 0;
  if v_bad is not null then
    raise exception 'POST-CONDITION Q4 FAILED: provisioning step(s) or guard(s) that must not change are missing from the body: %', v_bad;
  end if;

  -- ── Q5. Exactly ONE definition moved, across the whole schema ─────────────
  select string_agg(q.line, '; ') into v_bad from (
    select a.signature || ' (' || b.def_hash || ' -> ' || a.def_hash || ')' as line
    from _d1_pre b
    join (select p.oid::regprocedure::text as signature,
                 left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12) as def_hash,
                 coalesce(array_to_string(p.proacl, ' '), '(NULL)') as acl
          from pg_proc p join pg_namespace n on n.oid = p.pronamespace
          where n.nspname = 'admin' and p.prokind = 'f') a on a.signature = b.signature
    where (a.def_hash is distinct from b.def_hash or a.acl is distinct from b.acl)
      and a.signature <> v_sig
    order by a.signature
  ) q;
  if v_bad is not null then
    raise exception 'POST-CONDITION Q5 FAILED: definitions or ACLs changed that this migration does not touch: %', v_bad;
  end if;

  select string_agg(a.signature, ', ' order by a.signature) into v_bad
  from (select p.oid::regprocedure::text as signature
        from pg_proc p join pg_namespace n on n.oid = p.pronamespace
        where n.nspname = 'admin' and p.prokind = 'f') a
  left join _d1_pre b on b.signature = a.signature
  where b.signature is null;
  if v_bad is not null then
    raise exception 'POST-CONDITION Q5 FAILED: unexpected new function(s) in admin: %. CREATE OR REPLACE must not have created an overload.', v_bad;
  end if;

  select string_agg(b.signature, ', ' order by b.signature) into v_bad
  from _d1_pre b
  left join (select p.oid::regprocedure::text as signature
             from pg_proc p join pg_namespace n on n.oid = p.pronamespace
             where n.nspname = 'admin' and p.prokind = 'f') a on a.signature = b.signature
  where a.signature is null;
  if v_bad is not null then
    raise exception 'POST-CONDITION Q5 FAILED: function(s) disappeared from admin: %', v_bad;
  end if;

  -- ── Q6. The D2 boundary held, in both directions ──────────────────────────
  -- Nothing D2 owns moved, AND nothing was granted to make the call work.
  if has_function_privilege('public', v_prim, 'EXECUTE')
     or has_function_privilege('anon', v_prim, 'EXECUTE')
     or has_function_privilege('authenticated', v_prim, 'EXECUTE')
     or has_function_privilege('service_role', v_prim, 'EXECUTE') then
    raise exception 'POST-CONDITION Q6 FAILED: fn_create_tenant_organization is now executable by a client role. This migration must not grant it.';
  end if;

  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f'
    and has_function_privilege('public', p.oid, 'EXECUTE');
  if v_n <> 0 then
    raise exception 'POST-CONDITION Q6 FAILED: % admin function(s) are PUBLIC-executable after this migration.', v_n;
  end if;

  raise notice 'D1 integration applied. Self-service signup now creates the customer organization through admin.fn_create_tenant_organization, as a direct child of the platform provider. Every identity, role and application-provisioning write is unchanged, the returned payload is unchanged, the function ACL is byte-identical, and no grant was made on the D2 primitive.';
end $$;

commit;

notify pgrst, 'reload schema';
