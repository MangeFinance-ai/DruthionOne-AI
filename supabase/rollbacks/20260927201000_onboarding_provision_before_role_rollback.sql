-- ═══════════════════════════════════════════════════════════════════════════════
-- ROLLBACK — 20260927201000  onboarding provisions applications before the role
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- WHAT THIS RESTORES
--   admin.fn_complete_organization_onboarding   ddd7e8f5f322 → 223234b33db3
--   Nothing else. No trigger, no D2 object, no grant, no revoke.
--
-- ⚠️ THIS PUTS SELF-SERVICE SIGNUP BACK IN A STATE WHERE IT CANNOT SUCCEED. The
--    restored body creates the organization-scoped role BEFORE provisioning the
--    selected applications, and trg_protect_role_scope refuses exactly that. Every
--    signup attempt will fail with
--        ERROR: Application % is not provisioned to organization %.
--    and roll back whole. No customer can complete onboarding while this stands.
--
--    That is not a side effect to weigh — it is the entire behaviour of the restored
--    body. Roll back only to get off ddd7e8f5f322 for a reason unrelated to signup,
--    and expect signup to be down until something else lands.
--
-- ⚠️ THE ALTERNATIVE IS NOT "DISABLE THE TRIGGER". trg_protect_role_scope is an
--    integrity invariant: a role must not grant access to an application its
--    organization does not hold. Disabling it would let signup "succeed" while
--    writing exactly the rows the invariant exists to prevent.
--
-- ⚠️ ORDER. This rollback leaves 223234b33db3 in place, which still calls
--    admin.fn_create_tenant_organization — so M-G's rollback continues to refuse, as
--    it should. Full unwind order is: this → 20260927200900's rollback → M-G's.
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

create temp table _d2_rb_pre on commit drop as
select p.oid::regprocedure::text                                       as signature,
       left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12) as def_hash,
       coalesce(array_to_string(p.proacl, ' '), '(NULL)')              as acl
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.prokind = 'f';

create temp table _d2_rb_pre_trg on commit drop as
select c.relname as on_table, t.tgname, pg_get_triggerdef(t.oid) as def
from pg_trigger t
join pg_class c on c.oid = t.tgrelid
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'admin' and not t.tgisinternal;

do $$
declare
  v_sig text := 'admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])';
  v_txt text;
begin
  -- ── R1. The fix is actually in effect ─────────────────────────────────────
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure(v_sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12) into v_txt;
  if v_txt is distinct from 'ddd7e8f5f322' then
    raise exception 'ROLLBACK GUARD R1 FAILED: fn_complete_organization_onboarding is % , expected the post-D1-2 body ddd7e8f5f322.', coalesce(v_txt, 'ABSENT');
  end if;

  -- ── R2. The posture the restored body needs ───────────────────────────────
  select case when p.prosecdef then '' else 'not SECURITY DEFINER; ' end
         || case when pg_get_userbyid(p.proowner) = 'postgres' then '' else 'owner is ' || pg_get_userbyid(p.proowner) || '; ' end
    into v_txt
  from pg_proc p where p.oid = to_regprocedure(v_sig);
  if v_txt <> '' then
    raise exception 'ROLLBACK GUARD R2 FAILED: %', v_txt;
  end if;

  -- ── R3. State plainly what is about to break ──────────────────────────────
  if exists (
    select 1 from pg_trigger t
    join pg_class c on c.oid = t.tgrelid
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'admin' and c.relname = 'role' and not t.tgisinternal
      and t.tgfoid = to_regprocedure('admin.fn_protect_role_scope()')
      and t.tgenabled = 'O'
  ) then
    raise notice 'Guards passed. trg_protect_role_scope is ENABLED on admin.role, so the body about to be restored WILL fail at the role INSERT for every signup. Proceeding because that is what this rollback is.';
  else
    raise notice 'Guards passed. trg_protect_role_scope is not enabled on admin.role in this database, so the restored ordering will not fail here — which also means the defect this rollback reverses was never reachable here.';
  end if;
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- RESTORE — the post-D1-1 body, verbatim. CREATE OR REPLACE, never DROP.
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

do $$
declare
  v_sig text := 'admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])';
  v_txt text;
  v_bad text;
begin
  select left(md5(replace(replace(pg_get_functiondef(to_regprocedure(v_sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12) into v_txt;
  if v_txt is distinct from '223234b33db3' then
    raise exception 'ROLLBACK POST-CONDITION FAILED: fn_complete_organization_onboarding is % , expected 223234b33db3.', coalesce(v_txt, 'ABSENT');
  end if;

  select string_agg(q.line, '; ') into v_bad from (
    select a.signature || ' (' || b.def_hash || ' -> ' || a.def_hash || ')' as line
    from _d2_rb_pre b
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
    raise exception 'ROLLBACK POST-CONDITION FAILED: definitions or ACLs changed that this rollback does not touch: %', v_bad;
  end if;

  select string_agg(q.line, '; ') into v_bad from (
    select a.on_table || '.' || a.tgname as line
    from (select c.relname as on_table, t.tgname, pg_get_triggerdef(t.oid) as def
          from pg_trigger t join pg_class c on c.oid = t.tgrelid
          join pg_namespace n on n.oid = c.relnamespace
          where n.nspname = 'admin' and not t.tgisinternal) a
    full join _d2_rb_pre_trg b on b.on_table = a.on_table and b.tgname = a.tgname
    where a.def is distinct from b.def
    order by 1) q;
  if v_bad is not null then
    raise exception 'ROLLBACK POST-CONDITION FAILED: trigger(s) changed: %', v_bad;
  end if;

  raise warning 'D1-2 rolled back to 223234b33db3. Self-service signup now creates the organization-scoped role BEFORE provisioning its applications, so trg_protect_role_scope will reject every signup with "Application %% is not provisioned to organization %%." until this is reapplied. Do not disable that trigger to work around it.';
end $$;

commit;

notify pgrst, 'reload schema';
