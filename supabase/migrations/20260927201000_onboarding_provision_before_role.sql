-- ═══════════════════════════════════════════════════════════════════════════════
-- 20260927201000  —  onboarding provisions applications before the role
--                     (D1 integration fix, "D1-2")
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- ⚠️ THIS IS A DEVELOPER 1 MIGRATION, AND IT FIXES A PRE-EXISTING DEFECT, NOT THE
--    ONE BEFORE IT. The write-order bug predates 20260927200900 — it was simply
--    unreachable until that migration made the live verification probe exercise the
--    real signup path end to end. Nothing D2 owns is touched here.
--
-- WHAT THIS CHANGES
--   admin.fn_complete_organization_onboarding   223234b33db3 → ddd7e8f5f322
--   ONE statement block is relocated. Not rewritten, not duplicated, not
--   reimplemented: the same INSERT, three statements earlier. Signature, return type,
--   security posture, owner and ACL are all unchanged and PART 3 asserts each.
--
-- THE FAILURE THIS FIXES
--   ERROR:  Application 2 is not provisioned to organization 35.
--   CONTEXT: admin.fn_protect_role_scope()
--            → insert into admin.role
--            → admin.fn_complete_organization_onboarding(...)
--
-- THE INVARIANT
--   admin.role carries trg_protect_role_scope. Its function refuses any
--   organization-owned role whose (organization_id, application_id) pair is not
--   already present in admin.organization_application with status true. A role must
--   not grant access to an application the organization does not hold. That is
--   correct, and this migration does not weaken, bypass, disable, defer or modify it
--   in any way — admin.fn_protect_role_scope is not referenced by a single statement
--   below. Onboarding was writing in the wrong order; the order moved.
--
-- ORDER, BEFORE → AFTER
--     1. fn_create_tenant_organization          1. fn_create_tenant_organization
--     2. app_user.organization_id               2. app_user.organization_id
--     3. user_organization                      3. user_organization
--     4. role                    ← FAILED HERE  4. organization_application   ← MOVED
--     5. organization_role                      5. role
--     6. organization_application  ← TOO LATE   6. organization_role
--     7. role_application                       7. role_application
--     8. role_interface_privilege               8. role_interface_privilege
--     9. user_role                              9. user_role
--    10. return payload                        10. return payload
--
--   v_default_application_id is assigned before either block, so is_default is still
--   computed from the same value the role INSERT then uses. Moving the block changes
--   no value it writes — only when it writes them.
--
-- ⚠️ SECONDARY ORDERING DEPENDENCIES. Moving a write EARLIER can only break something
--    if a trigger on admin.organization_application reads a table written later in
--    this function. PART 1 check P7 enumerates the triggers on all six provisioning
--    tables at deploy time and REFUSES if any trigger on organization_application
--    reads role, organization_role, role_application, role_interface_privilege or
--    user_role — the only shape that could turn this fix into a new failure. It also
--    refuses on any DEFERRABLE constraint between those tables, which would make
--    "order" mean something different inside one transaction.
--
-- WHAT IS DELIBERATELY NOT TOUCHED (asserted in PART 1 and PART 3)
--   the auth.uid() gate · the "no active app user" refusal · the "already belongs to
--   an organization" refusal · the required-field guards · the duplicate-code guard ·
--   the application-validity guard · the FULL_ACCESS lookup · the
--   fn_create_tenant_organization call · user_organization semantics · the role's
--   code, name and description · organization_role · role_application ·
--   role_interface_privilege · user_role · the first-selected-application default
--   rule · the returned jsonb payload and every key in it · ACL · SECURITY DEFINER ·
--   owner · signature · every D2 object
--
-- ROLLBACK  supabase/rollbacks/20260927201000_onboarding_provision_before_role_rollback.sql
--           restores exactly 223234b33db3 — which reinstates the broken order, so
--           every signup fails again at the role INSERT. Read its header first.
-- VERIFIED BY  supabase/probes/onboarding_provision_before_role_verify.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 0 — BASELINE, captured before anything is written.
-- ═══════════════════════════════════════════════════════════════════════════════
create temp table _d2_pre on commit drop as
select p.oid::regprocedure::text                                       as signature,
       left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12) as def_hash,
       coalesce(array_to_string(p.proacl, ' '), '(NULL)')              as acl,
       pg_get_userbyid(p.proowner)                                     as owner,
       p.prosecdef                                                     as secdef
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.prokind = 'f';

create temp table _d2_pre_trg on commit drop as
select c.relname as on_table, t.tgname, pg_get_triggerdef(t.oid) as def
from pg_trigger t
join pg_class c on c.oid = t.tgrelid
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'admin' and not t.tgisinternal;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 1 — PREFLIGHT.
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
  -- ── P0. The function being replaced is exactly the live post-D1-1 body ────
  if to_regprocedure(v_sig) is null then
    raise exception 'PREFLIGHT P0 FAILED: % does not exist.', v_sig;
  end if;
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure(v_sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12) into v_txt;
  if v_txt <> '223234b33db3' then
    raise exception 'PREFLIGHT P0 FAILED: fn_complete_organization_onboarding is % , expected the live post-D1-1 body 223234b33db3. Apply 20260927200900 first, or review what changed.', v_txt;
  end if;

  -- ── P1. The defect is actually present in that body ───────────────────────
  -- ⚠️ THIS MIGRATION MUST NOT BE A NO-OP DRESSED AS A FIX. If organization_application
  --    already precedes the role INSERT, the body is not the one this change was
  --    written against and applying it would be blind.
  select regexp_replace(regexp_replace(pg_get_functiondef(to_regprocedure(v_sig)), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g')
    into v_body;
  if position('insert into admin.organization_application' in v_body) < position('insert into admin.role ' in v_body) then
    raise exception 'PREFLIGHT P1 FAILED: organization_application is ALREADY provisioned before the role INSERT. This migration has nothing to move.';
  end if;

  -- ── P2. Exactly one organization_application INSERT, so the move cannot fork ─
  select count(*) into v_n from regexp_matches(v_body, 'insert into admin\.organization_application', 'g');
  if v_n <> 1 then
    raise exception 'PREFLIGHT P2 FAILED: the body contains % INSERT(s) into admin.organization_application, expected exactly 1. This migration RELOCATES one block; it does not merge duplicates.', v_n;
  end if;
  select count(*) into v_n from regexp_matches(v_body, 'insert into admin\.role ', 'g');
  if v_n <> 1 then
    raise exception 'PREFLIGHT P2 FAILED: the body contains % INSERT(s) into admin.role, expected exactly 1.', v_n;
  end if;

  -- ── P3. The posture that makes the nested D2 call legal is intact ─────────
  select case when p.prosecdef then '' else 'not SECURITY DEFINER; ' end
         || case when pg_get_userbyid(p.proowner) = 'postgres' then '' else 'owner is ' || pg_get_userbyid(p.proowner) || '; ' end
    into v_txt
  from pg_proc p where p.oid = to_regprocedure(v_sig);
  if v_txt <> '' then
    raise exception 'PREFLIGHT P3 FAILED: %', v_txt;
  end if;

  -- ── P4. D2's objects are the reviewed ones and still closed ───────────────
  select string_agg(q.line, '; ') into v_bad from (
    select e.sig || ' is ' || coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12), 'ABSENT') as line
    from (values (v_prim, '8f7848141f6e'),
                 ('admin.fn_protect_organization_hierarchy()',    '7bf95f66229e'),
                 ('admin.fn_tenant_root_organization_id(bigint)', 'c18594894495')) e(sig, h)
    where to_regprocedure(e.sig) is null
       or left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12) is distinct from e.h
    order by e.sig) q;
  if v_bad is not null then
    raise exception 'PREFLIGHT P4 FAILED: D2 object(s) are not the reviewed ones: %', v_bad;
  end if;
  if has_function_privilege('public', v_prim, 'EXECUTE')
     or has_function_privilege('anon', v_prim, 'EXECUTE')
     or has_function_privilege('authenticated', v_prim, 'EXECUTE')
     or has_function_privilege('service_role', v_prim, 'EXECUTE') then
    raise exception 'PREFLIGHT P4 FAILED: fn_create_tenant_organization is executable by a client role.';
  end if;

  -- ── P5. The invariant this reorder serves is present and NOT being changed ─
  if to_regprocedure('admin.fn_protect_role_scope()') is null then
    raise exception 'PREFLIGHT P5 FAILED: admin.fn_protect_role_scope() does not exist. The ordering requirement this migration satisfies is not present — review before applying.';
  end if;
  if not exists (
    select 1 from pg_trigger t
    join pg_class c on c.oid = t.tgrelid
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'admin' and c.relname = 'role' and not t.tgisinternal
      and t.tgfoid = to_regprocedure('admin.fn_protect_role_scope()')
      and (t.tgtype & 4) <> 0          -- fires on INSERT
      and (t.tgtype & 2) <> 0          -- BEFORE
  ) then
    raise exception 'PREFLIGHT P5 FAILED: no BEFORE INSERT trigger on admin.role runs fn_protect_role_scope. The failure this migration fixes cannot occur here, so the reorder is unreviewed for this database.';
  end if;
  -- The invariant must still be the organization_application one.
  if regexp_replace(regexp_replace(pg_get_functiondef(to_regprocedure('admin.fn_protect_role_scope()')), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g')
     !~ '\morganization_application\M' then
    raise exception 'PREFLIGHT P5 FAILED: fn_protect_role_scope no longer reads admin.organization_application. Its rule has changed; this reorder was reviewed against the old one.';
  end if;

  -- ── P6. Every relation and column the moved block writes ──────────────────
  select string_agg(c.col, ', ' order by c.col) into v_bad
  from (values ('organization_id'),('application_id'),('status'),('is_default'),
               ('provisioned_at'),('provisioned_by'),('created_by'),('updated_by')) c(col)
  where not exists (select 1 from information_schema.columns
                    where table_schema = 'admin' and table_name = 'organization_application'
                      and column_name = c.col);
  if v_bad is not null then
    raise exception 'PREFLIGHT P6 FAILED: admin.organization_application is missing column(s) the moved block writes: %', v_bad;
  end if;

  -- ── P7. SECONDARY ORDERING DEPENDENCY AUDIT ───────────────────────────────
  -- ⚠️ THE ONE WAY THIS FIX COULD ITSELF BREAK SOMETHING. Moving a write EARLIER is
  --    safe unless a trigger on the moved table reads a table that is still written
  --    LATER. Enumerated from the catalog at deploy time, not assumed from a
  --    repository that defines none of these triggers.
  select string_agg(t.tgname || ' on organization_application reads ' || x.rel, '; ' order by t.tgname, x.rel)
    into v_bad
  from pg_trigger t
  join pg_class c on c.oid = t.tgrelid
  join pg_namespace n on n.oid = c.relnamespace
  cross join (values ('role'),('organization_role'),('role_application'),
                     ('role_interface_privilege'),('user_role')) x(rel)
  where n.nspname = 'admin' and c.relname = 'organization_application' and not t.tgisinternal
    and regexp_replace(regexp_replace(pg_get_functiondef(t.tgfoid), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g')
        ~ ('\madmin\.' || x.rel || '\M');
  if v_bad is not null then
    raise exception 'PREFLIGHT P7 FAILED: moving organization_application earlier would break a trigger that reads a table written later: %. Report this before proceeding — do not reorder further.', v_bad;
  end if;

  -- A DEFERRABLE constraint between these tables changes what "order" means inside a
  -- transaction, which would make this whole analysis unsound.
  select string_agg(conrelid::regclass::text || '.' || conname, ', ' order by conrelid::regclass::text || '.' || conname)
    into v_bad
  from pg_constraint
  where connamespace = 'admin'::regnamespace and condeferrable
    and conrelid::regclass::text in ('admin.organization_application','admin.role','admin.organization_role',
                                     'admin.role_application','admin.role_interface_privilege','admin.user_role');
  if v_bad is not null then
    raise exception 'PREFLIGHT P7 FAILED: DEFERRABLE constraint(s) exist between the provisioning tables (%), so statement order is not the only thing that decides when they are enforced. Review before reordering.', v_bad;
  end if;

  -- ── P8. The M-D posture ───────────────────────────────────────────────────
  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f' and has_function_privilege('public', p.oid, 'EXECUTE');
  if v_n <> 0 then
    raise exception 'PREFLIGHT P8 FAILED: % admin function(s) are already PUBLIC-executable.', v_n;
  end if;

  select count(*) into v_n from pg_trigger t
  join pg_class c on c.oid = t.tgrelid join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'admin' and not t.tgisinternal
    and c.relname in ('organization_application','role','organization_role','role_application','role_interface_privilege','user_role');
  raise notice 'Preflight passed: onboarding at 223234b33db3 with organization_application AFTER the role INSERT, exactly one of each, % trigger(s) across the six provisioning tables, none of them an ordering conflict, no deferrable constraints.', v_n;
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 2 — THE FUNCTION, with the block relocated.
--
-- ⚠️ CREATE OR REPLACE, NEVER DROP. DROP would restore PUBLIC EXECUTE on the
--    replacement, discard the authenticated/service_role grants, and silently drop
--    dependents. CREATE OR REPLACE preserves proacl byte for byte — which is why
--    PART 3 asserts the ACL is unchanged rather than re-granting it.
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

  -- ⚠️ MOVED HERE, AND THE ORDER IS AN INTEGRITY REQUIREMENT, NOT A PREFERENCE.
  --    admin.role carries trg_protect_role_scope, whose function refuses any
  --    organization-owned role whose (organization_id, application_id) pair is not
  --    ALREADY provisioned in admin.organization_application with status true. This
  --    exact block used to run three statements later, so every signup failed at the
  --    role INSERT with "Application % is not provisioned to organization %." — the
  --    trigger was correct and onboarding was writing in the wrong order.
  --
  --    ⚠️ THE TRIGGER IS NOT WEAKENED, DEFERRED OR BYPASSED, AND MUST NOT BE. It is a
  --       real invariant: a role may not grant access to an application the
  --       organization does not hold. The write order moved to satisfy it.
  --
  --    This is the SAME statement, relocated — not a second provisioning path. There
  --    is exactly one INSERT into admin.organization_application in this function, and
  --    the probe asserts that.
  --
  --    v_default_application_id is already assigned above, so is_default is computed
  --    from the same value the role INSERT is about to use.
  insert into admin.organization_application (organization_id, application_id, status, is_default, provisioned_at, provisioned_by, created_by, updated_by)
  select v_org_id, a, true, (a = v_default_application_id), now(), v_caller_auth_id, v_caller_auth_id, v_caller_auth_id
  from unnest(p_application_ids) as a;

  v_role_code := upper(btrim(p_organization_code)) || '_ADMIN';
  insert into admin.role (role_code, role_name, role_description, organization_id, application_id, status)
  values (v_role_code, 'Organization Administrator', 'Root administrator for ' || btrim(p_organization_name) || ', created at signup.', v_org_id, v_default_application_id, true)
  returning role_id into v_role_id;

  insert into admin.organization_role (organization_id, role_id, status)
  values (v_org_id, v_role_id, true);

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
  'Self-service signup, step 2 of 2: creates the organization through admin.fn_create_tenant_organization (a direct child of the platform provider), the caller''s own is_primary user_organization membership, provisions the selected applications, then creates an organization-scoped Root Administrator role (never the global ADMIN role_code) and its grants. Applications are provisioned BEFORE the role because trg_protect_role_scope refuses a role whose application is not already held by the organization. Refuses if the caller already belongs to an organization.';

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
  if v_txt <> 'ddd7e8f5f322' then
    raise exception 'POST-CONDITION Q1 FAILED: fn_complete_organization_onboarding is % , expected ddd7e8f5f322.', v_txt;
  end if;

  -- ── Q2. THE FIX: the order is now correct, and it is still ONE block ──────
  select regexp_replace(regexp_replace(pg_get_functiondef(to_regprocedure(v_sig)), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g')
    into v_body;
  if position('insert into admin.organization_application' in v_body) > position('insert into admin.role ' in v_body) then
    raise exception 'POST-CONDITION Q2 FAILED: organization_application is STILL provisioned after the role INSERT.';
  end if;
  select count(*) into v_n from regexp_matches(v_body, 'insert into admin\.organization_application', 'g');
  if v_n <> 1 then
    raise exception 'POST-CONDITION Q2 FAILED: the body now contains % INSERT(s) into admin.organization_application. The block was to be MOVED, not duplicated.', v_n;
  end if;

  -- ⚠️ THE FULL ORDER, NOT JUST THE ONE PAIR. Asserting only "oa before role" would
  --    pass a body where the move had dragged something else out of place with it.
  if not (position('admin.fn_create_tenant_organization' in v_body)
            < position('update admin.app_user set organization_id' in v_body)
          and position('update admin.app_user set organization_id' in v_body)
            < position('insert into admin.user_organization' in v_body)
          and position('insert into admin.user_organization' in v_body)
            < position('insert into admin.organization_application' in v_body)
          and position('insert into admin.organization_application' in v_body)
            < position('insert into admin.role ' in v_body)
          and position('insert into admin.role ' in v_body)
            < position('insert into admin.organization_role' in v_body)
          and position('insert into admin.organization_role' in v_body)
            < position('insert into admin.role_application' in v_body)
          and position('insert into admin.role_application' in v_body)
            < position('insert into admin.role_interface_privilege' in v_body)
          and position('insert into admin.role_interface_privilege' in v_body)
            < position('insert into admin.user_role' in v_body)) then
    raise exception 'POST-CONDITION Q2 FAILED: the write order is not the reviewed one.';
  end if;

  -- ── Q3. Signature, posture, owner and ACL all survived ────────────────────
  select case when a.acl is distinct from b.acl then 'ACL changed: [' || b.acl || '] -> [' || a.acl || ']; ' else '' end
         || case when a.owner is distinct from b.owner then 'owner changed: ' || b.owner || ' -> ' || a.owner || '; ' else '' end
         || case when a.secdef is distinct from b.secdef then 'SECURITY DEFINER changed; ' else '' end
    into v_txt
  from _d2_pre b
  join (select p.oid::regprocedure::text as signature,
               coalesce(array_to_string(p.proacl, ' '), '(NULL)') as acl,
               pg_get_userbyid(p.proowner) as owner, p.prosecdef as secdef
        from pg_proc p join pg_namespace n on n.oid = p.pronamespace
        where n.nspname = 'admin' and p.prokind = 'f') a on a.signature = b.signature
  where b.signature = v_sig;
  if coalesce(v_txt, 'the function signature changed — a new overload was created instead of replacing the old one') <> '' then
    raise exception 'POST-CONDITION Q3 FAILED: %', v_txt;
  end if;

  -- ── Q4. Every unchanged write and guard is still there ────────────────────
  select string_agg(c.frag, ', ' order by c.frag) into v_bad
  from (values
    ('admin.fn_create_tenant_organization'),
    ('update admin.app_user set organization_id'),
    ('insert into admin.user_organization'),
    ('insert into admin.organization_application'),
    ('insert into admin.role '),
    ('insert into admin.organization_role'),
    ('insert into admin.role_application'),
    ('insert into admin.role_interface_privilege'),
    ('insert into admin.user_role'),
    ('This account already belongs to an organization.'),
    ('No active app user found for the current session.'),
    ('Not authenticated.'),
    ('is already in use'),
    ('Select at least one application.'),
    ('One or more selected applications are invalid.'),
    ('FULL_ACCESS'),
    ('Organization Administrator'),
    ('_ADMIN'),
    ('default_application_route')
  ) c(frag)
  where position(c.frag in v_body) = 0;
  if v_bad is not null then
    raise exception 'POST-CONDITION Q4 FAILED: statement(s) or guard(s) that must not change are missing from the body: %', v_bad;
  end if;

  -- ── Q5. Exactly ONE definition moved, across the whole schema ─────────────
  select string_agg(q.line, '; ') into v_bad from (
    select a.signature || ' (' || b.def_hash || ' -> ' || a.def_hash || ')' as line
    from _d2_pre b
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
  left join _d2_pre b on b.signature = a.signature
  where b.signature is null;
  if v_bad is not null then
    raise exception 'POST-CONDITION Q5 FAILED: unexpected new function(s) in admin: %', v_bad;
  end if;

  select string_agg(b.signature, ', ' order by b.signature) into v_bad
  from _d2_pre b
  left join (select p.oid::regprocedure::text as signature
             from pg_proc p join pg_namespace n on n.oid = p.pronamespace
             where n.nspname = 'admin' and p.prokind = 'f') a on a.signature = b.signature
  where a.signature is null;
  if v_bad is not null then
    raise exception 'POST-CONDITION Q5 FAILED: function(s) disappeared from admin: %', v_bad;
  end if;

  -- ── Q6. NOT ONE TRIGGER WAS TOUCHED ───────────────────────────────────────
  -- ⚠️ THE CENTRAL PROMISE OF THIS MIGRATION. The whole point is that the invariant
  --    stays exactly as it is and the writes move around it. Every trigger in the
  --    schema is compared to the PART 0 capture, in both directions.
  select string_agg(q.line, '; ') into v_bad from (
    select a.on_table || '.' || a.tgname as line
    from (select c.relname as on_table, t.tgname, pg_get_triggerdef(t.oid) as def
          from pg_trigger t join pg_class c on c.oid = t.tgrelid
          join pg_namespace n on n.oid = c.relnamespace
          where n.nspname = 'admin' and not t.tgisinternal) a
    full join _d2_pre_trg b on b.on_table = a.on_table and b.tgname = a.tgname
    where a.def is distinct from b.def
    order by 1) q;
  if v_bad is not null then
    raise exception 'POST-CONDITION Q6 FAILED: trigger(s) added, removed or changed: %', v_bad;
  end if;

  if regexp_replace(regexp_replace(pg_get_functiondef(to_regprocedure('admin.fn_protect_role_scope()')), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g')
     !~ '\morganization_application\M' then
    raise exception 'POST-CONDITION Q6 FAILED: fn_protect_role_scope no longer reads admin.organization_application.';
  end if;

  -- ── Q7. The D2 boundary held, in both directions ──────────────────────────
  if has_function_privilege('public', v_prim, 'EXECUTE')
     or has_function_privilege('anon', v_prim, 'EXECUTE')
     or has_function_privilege('authenticated', v_prim, 'EXECUTE')
     or has_function_privilege('service_role', v_prim, 'EXECUTE') then
    raise exception 'POST-CONDITION Q7 FAILED: fn_create_tenant_organization is now executable by a client role.';
  end if;
  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f' and has_function_privilege('public', p.oid, 'EXECUTE');
  if v_n <> 0 then
    raise exception 'POST-CONDITION Q7 FAILED: % admin function(s) are PUBLIC-executable after this migration.', v_n;
  end if;

  raise notice 'D1-2 applied. Onboarding now provisions the selected applications to the new organization BEFORE creating its organization-scoped role, which is what trg_protect_role_scope requires. One statement block moved; no trigger, no other function, no ACL, no D2 object and no returned value changed.';
end $$;

commit;

notify pgrst, 'reload schema';
