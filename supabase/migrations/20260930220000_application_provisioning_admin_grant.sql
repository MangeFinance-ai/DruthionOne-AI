-- Fixes two related defects in the application-provisioning / organization-admin access flow.
--
-- PART A: An application provisioned to an organization (admin.organization_application) was
--   visible in the application picker but unusable -- no Organization Administrator ever
--   automatically received the application's admin role, its interfaces, or FULL_ACCESS
--   privileges. This seeds one global administrator role per product application (MFIN_ADMIN,
--   WFO_ADMIN, DRUTHIAI_ADMIN, DTS_CORE_ADMIN) and adds a single shared, idempotent grant routine
--   that every active ORG_ADMIN holder of the provisioned organization is run through -- called
--   both when an application is added to an existing organization and when applications are
--   requested at organization-creation time (fn_provision_organization).
--
-- PART B: Requesting a login for an existing Workforce employee (wfo.fn_request_employee_login)
--   created an admin.user_creation_request with no memory of which employee asked for it. Once a
--   System Administrator approved and provisioned that request, a brand-new admin.app_user was
--   created correctly, but wfo.wfo_employee.app_user_id was never back-filled -- the employee row
--   (created earlier, with no login) and the new login it was requested for were never linked.
--   This adds the missing back-reference and the one back-fill statement that closes the loop.
--   While rewriting wfo.fn_request_employee_login to pass the employee id through, an existing,
--   separate latent bug was found and fixed in the same statement: it assigned the composite row
--   returned by admin.fn_submit_user_creation_request directly into a bigint variable, which has
--   no valid assignment cast and would fail the first time the statement actually ran.

begin;

-- ============================================================================================
-- PART A.1: SCHEMA -- which global role is an application's own administrator template
-- ============================================================================================

alter table admin.application
  add column if not exists default_admin_role_code text;

comment on column admin.application.default_admin_role_code is
  'role_code of the global (organization_id IS NULL) role that is this application''s own '
  'administrator template -- resolved by admin.fn_grant_application_admin_access_core to decide '
  'which role every Organization Admin should automatically receive once this application is '
  'provisioned to their organization. NULL means "no automatic grant for this application" -- '
  'ROOT/Administration deliberately stays NULL: its administrator identity is the existing global '
  'ADMIN anchor (role_id 1), which admin.fn_assign_access already protects with its own dedicated '
  '"new anchors only through the Platform Administrator workflow" rule, and this routine must '
  'never collide with that.';

-- ============================================================================================
-- PART A.2: SEED THE FOUR APPLICATION ADMINISTRATOR ROLE TEMPLATES
--
-- Global, reusable, organization_id IS NULL -- exactly the same shape as the existing ORG_ADMIN
-- template (role_id 13). Assignment stays organization-scoped through user_role.organization_id;
-- the role DEFINITION is created here exactly once and is never cloned per tenant.
-- ============================================================================================

insert into admin.role (role_code, role_name, role_description, organization_id, application_id, status)
select v.role_code, v.role_name, v.role_description, null, v.application_id, true
from (values
  ('MFIN_ADMIN', 'MFIN Administrator',
   'Full administrator access to every active MFIN interface. Automatically granted to an organization''s Organization Admin(s) when MFIN is provisioned to that organization.',
   4::bigint),
  ('WFO_ADMIN', 'Workforce Administrator',
   'Full administrator access to every active Workforce Ops interface. Automatically granted to an organization''s Organization Admin(s) when Workforce Ops is provisioned to that organization.',
   5::bigint),
  ('DRUTHIAI_ADMIN', 'Dhruti.ai Administrator',
   'Full administrator access to every active Dhruti.ai interface. Automatically granted to an organization''s Organization Admin(s) when Dhruti.ai is provisioned to that organization.',
   6::bigint),
  ('DTS_CORE_ADMIN', 'DTS Core Administrator',
   'Seeded administrator template for the Administration Hub application. The platform''s real System Administrator identity remains the existing global ADMIN role (role_id 1) -- this template is deliberately not wired into the automatic per-application grant (admin.application.default_admin_role_code stays NULL for ROOT) so the four required application administrator roles all exist without disturbing that identity.',
   2::bigint)
) as v(role_code, role_name, role_description, application_id)
where not exists (select 1 from admin.role r where r.role_code = v.role_code);

-- role_application: global, per role -- not per organization. Needed exactly once per role, so
-- admin.fn_assign_access (which joins role_application on role_id + application_id, no
-- organization_id column at all) treats each template as usable for its own application.
insert into admin.role_application (role_id, application_id, status)
select r.role_id, r.application_id, true
from admin.role r
where r.role_code in ('MFIN_ADMIN', 'WFO_ADMIN', 'DRUTHIAI_ADMIN', 'DTS_CORE_ADMIN')
  and r.organization_id is null
  and not exists (
    select 1 from admin.role_application ra where ra.role_id = r.role_id and ra.application_id = r.application_id
  );

-- role_interface_privilege: FULL_ACCESS on every currently-active interface of the role's own
-- application -- the same snapshot-at-seed-time shape admin.fn_provision_organization already
-- uses for ORG_ADMIN. A later interface added to MFIN/WFO/Dhruti.ai needs its own follow-up
-- grant, exactly as an interface added to any other application already does for every existing
-- role today -- this is not a new gap, it is the existing convention.
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, (select privilege_id from admin.privilege where privilege_code = 'FULL_ACCESS'), 'ALLOW', true
from admin.role r
join admin.application_interface ai on ai.application_id = r.application_id and ai.status = true
where r.role_code in ('MFIN_ADMIN', 'WFO_ADMIN', 'DRUTHIAI_ADMIN', 'DTS_CORE_ADMIN')
  and r.organization_id is null
  and not exists (
    select 1 from admin.role_interface_privilege rip where rip.role_id = r.role_id and rip.interface_id = ai.interface_id
  );

update admin.application set default_admin_role_code = 'MFIN_ADMIN' where application_id = 4 and default_admin_role_code is null;
update admin.application set default_admin_role_code = 'WFO_ADMIN' where application_id = 5 and default_admin_role_code is null;
update admin.application set default_admin_role_code = 'DRUTHIAI_ADMIN' where application_id = 6 and default_admin_role_code is null;
-- application_id = 2 (ROOT/Administration) deliberately left NULL -- see the column comment above.

-- ============================================================================================
-- PART A.3: THE SHARED GRANT ROUTINE
-- ============================================================================================

-- Internal primitive: no auth check, and (deliberately) never granted EXECUTE to authenticated or
-- anon -- the same "postgres only" shape as admin.fn_create_tenant_organization. Every caller
-- inside this database has already run its own authorization before reaching here; duplicating
-- that check here would let the two checks silently drift apart. Never call this from client
-- code -- call admin.fn_grant_application_admin_access below instead.
create or replace function admin.fn_grant_application_admin_access_core(p_organization_id bigint, p_application_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_role_code text;
  v_role_id bigint;
  v_org_admin_ids bigint[];
  v_assign_result jsonb;
  v_caller_id bigint := admin.fn_caller_user_id();
begin
  if not exists (
    select 1 from admin.organization_application oa
    where oa.organization_id = p_organization_id and oa.application_id = p_application_id and oa.status = true
  ) then
    return jsonb_build_object('admin_role_id', null, 'org_admins_granted', 0, 'note', 'Application is not actively provisioned to this organization.');
  end if;

  select a.default_admin_role_code into v_role_code from admin.application a where a.application_id = p_application_id;
  if v_role_code is null then
    return jsonb_build_object('admin_role_id', null, 'org_admins_granted', 0, 'note', 'No administrator role is configured for this application.');
  end if;

  select role_id into v_role_id from admin.role where role_code = v_role_code and organization_id is null and status = true;
  if v_role_id is null then
    return jsonb_build_object('admin_role_id', null, 'org_admins_granted', 0, 'note', 'The configured administrator role template is missing or inactive.');
  end if;

  -- Enable the template for this organization -- the same opt-in admin.fn_assign_access already
  -- reads for every ordinary role; never cloned, never duplicated per organization.
  insert into admin.organization_role (organization_id, role_id, status)
  select p_organization_id, v_role_id, true
  where not exists (select 1 from admin.organization_role where organization_id = p_organization_id and role_id = v_role_id);

  select array_agg(distinct ur.user_id) into v_org_admin_ids
  from admin.user_role ur
  join admin.role r on r.role_id = ur.role_id and r.role_code = 'ORG_ADMIN' and r.organization_id is null
  join admin.app_user au on au.user_id = ur.user_id and au.status = true
  where ur.organization_id = p_organization_id and ur.status = true;

  if v_org_admin_ids is null or array_length(v_org_admin_ids, 1) is null then
    return jsonb_build_object('admin_role_id', v_role_id, 'org_admins_granted', 0, 'note', 'No active Organization Admin was found for this organization yet.');
  end if;

  -- admin.fn_assign_access owns every rule about what may be materialized (active membership,
  -- active provisioning, role_application, no duplicate rows) -- none of it is reimplemented here,
  -- and it is naturally idempotent: retrying this whole routine skips rows it already created.
  v_assign_result := admin.fn_assign_access(v_org_admin_ids, ARRAY[p_organization_id], v_role_id);

  insert into admin.access_change_audit
    (action, actor_user_id, target_user_id, organization_id, role_id, previous_role_ids, resulting_role_ids, rows_created)
  values
    ('ASSIGN', v_caller_id, null, p_organization_id, v_role_id, '{}', ARRAY[v_role_id], coalesce((v_assign_result ->> 'rows_created')::int, 0));

  return jsonb_build_object(
    'admin_role_id', v_role_id,
    'org_admins_granted', array_length(v_org_admin_ids, 1),
    'assign_result', v_assign_result
  );
end;
$$;

-- Public entry point. Matches the existing RLS INSERT/UPDATE authority for organization_application
-- exactly (admin.fn_is_confirmed_administrator(), unconditional) -- this routine bypasses RLS as
-- SECURITY DEFINER, so replicating the same boundary here IS the authorization, not a formality.
create or replace function admin.fn_grant_application_admin_access(p_organization_id bigint, p_application_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
begin
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may grant application administrator access.';
  end if;
  if p_organization_id is null or p_application_id is null then
    raise exception 'Organization and application are required.';
  end if;
  return admin.fn_grant_application_admin_access_core(p_organization_id, p_application_id);
end;
$$;

grant execute on function admin.fn_grant_application_admin_access(bigint, bigint) to authenticated;

-- ============================================================================================
-- PART A.4: WIRE THE SAME SHARED ROUTINE INTO ORGANIZATION CREATION
--
-- fn_provision_organization's own per-application loop upserts organization_application but has
-- no Organization Admin yet to grant anything to (that user is created moments later, by whichever
-- caller -- fn_onboard_organization or the plain "New Organization" screen). The call added here
-- is still correct to make: it is a genuine no-op today (fn_grant_application_admin_access_core
-- returns org_admins_granted: 0) and becomes correct automatically the moment a caller assigns
-- ORG_ADMIN and this same routine runs again -- see fn_onboard_organization below, which does
-- exactly that in the same transaction, moments later.
-- ============================================================================================

create or replace function admin.fn_provision_organization(p_parent_organization_id bigint, p_organization_code text, p_organization_name text, p_organization_type text default 'OPERATING_ENTITY'::text, p_country_id bigint default null::bigint, p_state_id bigint default null::bigint, p_city_id bigint default null::bigint, p_time_zone text default null::text, p_currency_code text default null::text, p_currency_symbol text default null::text, p_application_ids bigint[] default '{}'::bigint[])
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_provider        bigint;
  v_parent          bigint;
  v_created         jsonb;
  v_new_org_id      bigint;
  v_org_admin_role  bigint;
  v_app_id          bigint;
  v_rejected        bigint[] := '{}';
  v_provisioned     integer := 0;
begin
  v_provider := admin.fn_provider_organization_id();
  if v_provider is null then
    raise exception 'No canonical provider organization is configured.';
  end if;

  -- ══ 1. AUTHORIZE, BEFORE ANYTHING IS WRITTEN ═════════════════════════════
  -- ⚠️ THE SAME ORACLE THE BUTTON USES. fn_can_create_organization is what the Organization Hub
  --    now consults to decide whether to render "Create Organization"; checking anything else
  --    here would let the UI offer an action the backend refuses, or hide one it would allow.
  if not admin.fn_can_create_organization(p_parent_organization_id) then
    raise exception 'You are not authorized to create an organization under that parent.';
  end if;

  -- A NULL parent means the provider. fn_can_create_organization has already established that
  -- only a confirmed administrator may reach this branch.
  v_parent := coalesce(p_parent_organization_id, v_provider);

  if not exists (select 1 from admin.organization where organization_id = v_parent and status = true) then
    raise exception 'Parent organization % is unknown or inactive.', v_parent;
  end if;

  -- ══ 2. CREATE, BY DELEGATION ═════════════════════════════════════════════
  -- Which routine is not a preference: a child of the provider is a tenant root and has its own
  -- creation path; anything else is a descendant inside an existing tenant. Neither can do the
  -- other's job.
  if v_parent = v_provider then
    v_created := admin.fn_provider_create_organization(
      p_organization_code, p_organization_name, p_organization_type,
      p_country_id, p_state_id, p_city_id, p_time_zone, p_currency_code, p_currency_symbol
    );
  else
    v_created := admin.fn_create_descendant_organization(
      v_parent, p_organization_code, p_organization_name, p_organization_type,
      p_country_id, p_state_id, p_city_id, p_time_zone, p_currency_code, p_currency_symbol
    );
  end if;

  v_new_org_id := (v_created ->> 'organization_id')::bigint;
  if v_new_org_id is null then
    raise exception 'Organization creation did not return an organization_id.';
  end if;

  -- ══ 3. ENTITLEMENT, BOUNDED BY THE PARENT'S OWN CEILING ══════════════════
  if p_application_ids is not null and array_length(p_application_ids, 1) is not null then
    select array_agg(distinct a)
    into v_rejected
    from unnest(p_application_ids) as x(a)
    where not admin.fn_effective_organization_application(v_parent, a);

    if v_rejected is not null and array_length(v_rejected, 1) is not null then
      raise exception 'The parent organization is not entitled to one or more of the requested applications.'
        using detail = jsonb_build_object('rejected_application_ids', v_rejected)::text;
    end if;

    foreach v_app_id in array p_application_ids
    loop
      update admin.organization_application
      set status = true, updated_at = now()
      where organization_id = v_new_org_id and application_id = v_app_id;

      if not found then
        insert into admin.organization_application (organization_id, application_id, status, provisioned_at)
        values (v_new_org_id, v_app_id, true, now());
      end if;
      v_provisioned := v_provisioned + 1;

      -- ⚠️ 20260930220000: SAME SHARED ROUTINE AS THE STANDALONE "ADD APPLICATION" ACTION. Calling
      --    the no-auth core directly is correct here: fn_can_create_organization has already
      --    authorized this whole operation above, and re-running fn_is_confirmed_administrator()
      --    would wrongly block a non-ROOT Organization Admin who is creating their OWN descendant
      --    organization with applications, which fn_can_create_organization already permits.
      perform admin.fn_grant_application_admin_access_core(v_new_org_id, v_app_id);
    end loop;
  end if;

  -- ══ 4. ENABLE THE ORG_ADMIN TEMPLATE FOR THE NEW ORGANIZATION ════════════
  select role_id into v_org_admin_role
  from admin.role where role_code = 'ORG_ADMIN' and organization_id is null and status = true;

  if v_org_admin_role is null then
    raise exception 'The global ORG_ADMIN template is missing or inactive.';
  end if;

  insert into admin.organization_role (organization_id, role_id, status)
  select v_new_org_id, v_org_admin_role, true
  where not exists (
    select 1 from admin.organization_role
    where organization_id = v_new_org_id and role_id = v_org_admin_role
  );

  insert into admin.role_application (role_id, application_id, status)
  select v_org_admin_role, a.application_id, true
  from (select 2::bigint as application_id union select unnest(coalesce(p_application_ids, '{}'))) a
  where a.application_id is not null
    and not exists (
      select 1 from admin.role_application ra
      where ra.role_id = v_org_admin_role and ra.application_id = a.application_id
    );

  return v_created
    || jsonb_build_object(
         'applications_provisioned', v_provisioned,
         'org_admin_role_id', v_org_admin_role
       );
end;
$function$;

-- fn_onboard_organization itself is unchanged up to the point ORG_ADMIN is assigned; the one
-- addition is the second pass below, run only after that assignment exists.
create or replace function admin.fn_onboard_organization(p_parent_organization_id bigint, p_organization_code text, p_organization_name text, p_organization_type text DEFAULT 'OPERATING_ENTITY'::text, p_country_id bigint DEFAULT NULL::bigint, p_state_id bigint DEFAULT NULL::bigint, p_city_id bigint DEFAULT NULL::bigint, p_time_zone text DEFAULT NULL::text, p_currency_code text DEFAULT NULL::text, p_currency_symbol text DEFAULT NULL::text, p_application_ids bigint[] DEFAULT '{}'::bigint[], p_admin_auth_user_id uuid DEFAULT NULL::uuid, p_admin_email text DEFAULT NULL::text, p_admin_display_name text DEFAULT NULL::text, p_admin_first_name text DEFAULT NULL::text, p_admin_last_name text DEFAULT NULL::text, p_admin_phone text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
DECLARE
    v_actor_id        bigint;
    v_org             jsonb;
    v_new_org_id      bigint;
    v_org_admin_role  bigint;
    v_new_user_id     bigint;
    v_user_code       text;
    v_email           text := lower(btrim(coalesce(p_admin_email, '')));
    v_assigned        jsonb := '{}'::jsonb;
    v_audit_id        bigint;
    v_app_id          bigint;
BEGIN
    -- ══ 1. CALLER, FROM THE SESSION -- NEVER FROM AN ARGUMENT ═══════════════
    v_actor_id := admin.fn_caller_user_id();
    IF v_actor_id IS NULL THEN
        RAISE EXCEPTION 'No active app user found for the current session.';
    END IF;

    -- ══ 2. THE LOGIN IDENTITY MUST ALREADY EXIST ═════════════════════════════
    IF p_admin_auth_user_id IS NULL THEN
        RAISE EXCEPTION 'A login identity is required. The Auth user must be created before this routine is called.';
    END IF;
    IF v_email = '' THEN
        RAISE EXCEPTION 'An administrator email address is required.';
    END IF;
    IF p_admin_display_name IS NULL OR btrim(p_admin_display_name) = '' THEN
        RAISE EXCEPTION 'An administrator display name is required.';
    END IF;

    -- ══ 3. REFUSE A DUPLICATE BEFORE WRITING ANYTHING ════════════════════════
    IF EXISTS (SELECT 1 FROM admin.app_user WHERE lower(email) = v_email) THEN
        RAISE EXCEPTION 'An app user with the email % already exists.', v_email;
    END IF;
    IF EXISTS (SELECT 1 FROM admin.app_user WHERE auth_user_id = p_admin_auth_user_id) THEN
        RAISE EXCEPTION 'That login identity is already linked to an app user.';
    END IF;

    -- ══ 4. THE ORGANIZATION ═══════════════════════════════════════════════
    v_org := admin.fn_provision_organization(
        p_parent_organization_id, p_organization_code, p_organization_name, p_organization_type,
        p_country_id, p_state_id, p_city_id, p_time_zone, p_currency_code, p_currency_symbol,
        p_application_ids
    );
    v_new_org_id     := (v_org ->> 'organization_id')::bigint;
    v_org_admin_role := (v_org ->> 'org_admin_role_id')::bigint;

    IF v_new_org_id IS NULL THEN
        RAISE EXCEPTION 'Organization creation did not return an organization_id.';
    END IF;
    IF v_org_admin_role IS NULL THEN
        RAISE EXCEPTION 'The global ORG_ADMIN template is missing or inactive.';
    END IF;

    -- ══ 5. THE FIRST ORGANIZATION ADMINISTRATOR'S PROFILE ═══════════════════
    v_new_user_id := nextval(pg_get_serial_sequence('admin.app_user', 'user_id'));
    v_user_code   := 'USR' || lpad(v_new_user_id::text, 6, '0');

    INSERT INTO admin.app_user (
        user_id, user_code, auth_user_id, organization_id,
        email, display_name, first_name, last_name, phone,
        status, account_state, created_by_user_id, activated_at
    ) VALUES (
        v_new_user_id, v_user_code, p_admin_auth_user_id, v_new_org_id,
        v_email, btrim(p_admin_display_name),
        nullif(btrim(coalesce(p_admin_first_name, '')), ''), nullif(btrim(coalesce(p_admin_last_name, '')), ''),
        nullif(btrim(coalesce(p_admin_phone, '')), ''),
        true, 'ACTIVE', v_actor_id, now()
    );

    -- ══ 6. MEMBERSHIP -- REQUIRED BEFORE fn_assign_access WILL DO ANYTHING ══
    INSERT INTO admin.user_organization (user_id, organization_id, status, is_primary)
    VALUES (v_new_user_id, v_new_org_id, true, true);

    -- ══ 7. ORG_ADMIN, THROUGH THE EXISTING ROUTINE ═══════════════════════════
    v_assigned := admin.fn_assign_access(ARRAY[v_new_user_id], ARRAY[v_new_org_id], v_org_admin_role);

    -- ⚠️ 20260930220000: SECOND PASS OF THE SHARED PER-APPLICATION GRANT, NOW THAT ORG_ADMIN
    --    EXISTS. fn_provision_organization's own pass (step 4, inside itself) ran before this
    --    user existed and granted nothing to anyone -- calling the exact same routine again here,
    --    after the founding Organization Administrator is assigned, is what actually gets them
    --    MFIN_ADMIN/WFO_ADMIN/DRUTHIAI_ADMIN for whatever they requested at signup, immediately,
    --    in the same transaction. Same function, not a second implementation.
    IF p_application_ids IS NOT NULL AND array_length(p_application_ids, 1) IS NOT NULL THEN
        FOREACH v_app_id IN ARRAY p_application_ids LOOP
            PERFORM admin.fn_grant_application_admin_access_core(v_new_org_id, v_app_id);
        END LOOP;
    END IF;

    -- ══ 8. AUDIT ══════════════════════════════════════════════════════════
    INSERT INTO admin.access_change_audit
        (action, actor_user_id, target_user_id, organization_id, role_id,
         previous_role_ids, resulting_role_ids, rows_created)
    VALUES
        ('ASSIGN', v_actor_id, v_new_user_id, v_new_org_id, v_org_admin_role,
         '{}', ARRAY[v_org_admin_role], coalesce((v_assigned ->> 'rows_created')::int, 0))
    RETURNING access_change_audit_id INTO v_audit_id;

    RETURN v_org || jsonb_build_object(
        'admin_user_id',   v_new_user_id,
        'admin_user_code', v_user_code,
        'admin_role_id',   v_org_admin_role,
        'access',          v_assigned,
        'audit_reference', v_audit_id
    );
END;
$function$;

-- ============================================================================================
-- PART B.1: SCHEMA -- soft reference from the request to the employee that asked for it
-- ============================================================================================

alter table admin.user_creation_request
  add column if not exists requesting_employee_id uuid;

comment on column admin.user_creation_request.requesting_employee_id is
  'Set only when this request originated from wfo.fn_request_employee_login, for an existing '
  'Workforce employee who has no login yet. Deliberately NOT a foreign key: admin owns nothing '
  'about the wfo schema''s tables (see docs/ARCHITECTURE.md), so the existence check that matters '
  '-- the employee is real, belongs to the requested organization, and still has no login -- is '
  'made explicitly inside wfo.fn_request_employee_login and again inside '
  'admin.fn_submit_user_creation_request and admin.fn_provision_app_user_from_request at the '
  'points those checks and the back-fill actually happen, rather than through a cross-schema '
  'constraint.';

-- ============================================================================================
-- PART B.2: THE REQUEST NOW REMEMBERS ITS EMPLOYEE
--
-- Adding a parameter changes this function's signature, so CREATE OR REPLACE cannot reuse the
-- existing object (Postgres identifies a function by name + argument type list) -- the old
-- 12-argument overload is dropped first so exactly one version of this name ever exists, then the
-- 13-argument replacement is created and re-granted explicitly (DROP removes the object and its
-- ACL together; GRANT below restores the same authenticated access the old function had).
-- ============================================================================================

drop function if exists admin.fn_submit_user_creation_request(bigint, bigint, bigint, text, text, text, text, text, text, text, bigint, date);

create or replace function admin.fn_submit_user_creation_request(p_requested_organization_id bigint, p_requested_application_id bigint, p_requested_role_id bigint, p_first_name text, p_last_name text, p_display_name text, p_personal_email text, p_work_email text, p_phone text, p_address text, p_manager_user_id bigint, p_requested_start_date date, p_requesting_employee_id uuid default null)
 returns admin.user_creation_request
 language plpgsql
 security definer
 set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_caller_user_id bigint;
  v_row admin.user_creation_request;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  v_caller_user_id := admin.fn_caller_user_id();
  if v_caller_user_id is null then raise exception 'No active app user found for the caller.'; end if;

  if p_requested_organization_id is null then raise exception 'Organization is required.'; end if;
  if not (
    admin.fn_can_access_organization(p_requested_organization_id)
    and admin.fn_has_interface_privilege_in_org(p_requested_organization_id, array['USER_CREATION_REQUESTS'], 'CREATE')
  ) then
    raise exception 'You do not have permission to submit user creation requests for this organization.';
  end if;

  if not exists (select 1 from admin.organization where organization_id = p_requested_organization_id and status = true) then
    raise exception 'The selected organization does not exist or is inactive.';
  end if;
  if coalesce(btrim(p_first_name), '') = '' then raise exception 'First name is required.'; end if;
  if coalesce(btrim(p_last_name), '') = '' then raise exception 'Last name is required.'; end if;
  if coalesce(btrim(p_display_name), '') = '' then raise exception 'Display name is required.'; end if;
  if coalesce(btrim(p_personal_email), '') = '' then raise exception 'Personal email is required.'; end if;

  if p_requested_application_id is not null and not exists (
    select 1 from admin.organization_application
    where organization_id = p_requested_organization_id and application_id = p_requested_application_id and status = true
  ) then
    raise exception 'The selected application is not provisioned to the selected organization.';
  end if;

  if p_requested_role_id is not null and not exists (
    select 1 from admin.role
    where role_id = p_requested_role_id and status = true
      and (organization_id is null or organization_id = p_requested_organization_id)
      and (p_requested_application_id is null or application_id = p_requested_application_id)
  ) then
    raise exception 'The selected role does not belong to the selected organization and application.';
  end if;

  if p_manager_user_id is not null and not exists (select 1 from admin.app_user where user_id = p_manager_user_id and status = true) then
    raise exception 'The selected manager was not found or is inactive.';
  end if;

  if exists (
    select 1 from admin.user_creation_request
    where lower(personal_email) = lower(btrim(p_personal_email))
      and status not in ('Rejected', 'Retired', 'Provisioned')
  ) then
    raise exception 'There is already an open user creation request for this email address.';
  end if;

  -- ⚠️ 20260930220000: EMPLOYEE-ORIGINATED REQUESTS. p_requesting_employee_id travels only from
  --    wfo.fn_request_employee_login, which has already verified the employee exists, belongs to
  --    the requested organization, and has no linked login. Re-checked here anyway: this function
  --    has its own EXECUTE grant and must never trust a caller-supplied uuid on its word alone.
  if p_requesting_employee_id is not null and not exists (
    select 1 from wfo.wfo_employee
    where employee_id = p_requesting_employee_id
      and organization_id = p_requested_organization_id
      and app_user_id is null
  ) then
    raise exception 'The requesting employee was not found, belongs to a different organization, or already has a linked login.';
  end if;

  insert into admin.user_creation_request (
    requested_organization_id, requested_application_id, requested_role_id,
    first_name, last_name, display_name, personal_email, work_email, phone, address,
    manager_user_id, requested_start_date, requested_by_user_id, requested_at, status,
    requesting_employee_id
  ) values (
    p_requested_organization_id, p_requested_application_id, p_requested_role_id,
    btrim(p_first_name), btrim(p_last_name), btrim(p_display_name), lower(btrim(p_personal_email)),
    nullif(btrim(coalesce(p_work_email, '')), ''), nullif(btrim(coalesce(p_phone, '')), ''), nullif(btrim(coalesce(p_address, '')), ''),
    p_manager_user_id, p_requested_start_date, v_caller_user_id, now(), 'Submitted',
    p_requesting_employee_id
  )
  returning * into v_row;

  return v_row;
end;
$function$;

grant execute on function admin.fn_submit_user_creation_request(bigint, bigint, bigint, text, text, text, text, text, text, text, bigint, date, uuid) to authenticated;

-- ============================================================================================
-- PART B.3: PROVISIONING BACK-FILLS THE EMPLOYEE LINK
-- ============================================================================================

create or replace function admin.fn_provision_app_user_from_request(p_request_id bigint)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_caller_user_id bigint;
  v_row admin.user_creation_request;
  v_login_email text;
  v_new_user_id bigint;
  v_sequence text;
begin
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may provision an App User from a request.';
  end if;
  v_caller_user_id := admin.fn_caller_user_id();

  select * into v_row from admin.user_creation_request where user_creation_request_id = p_request_id for update;
  if not found then raise exception 'User creation request % was not found.', p_request_id; end if;
  if v_row.status <> 'Approved' then
    raise exception 'Only an Approved request can be provisioned (this one is %).', v_row.status;
  end if;

  v_login_email := lower(coalesce(nullif(btrim(v_row.work_email), ''), v_row.personal_email));

  if exists (select 1 from admin.app_user where lower(email) = v_login_email) then
    raise exception 'An app user with this email already exists.';
  end if;

  v_sequence := pg_get_serial_sequence('admin.app_user', 'user_id');
  v_new_user_id := nextval(v_sequence);

  insert into admin.app_user (user_id, organization_id, email, display_name, first_name, last_name, status, user_code)
  overriding system value
  values (v_new_user_id, v_row.requested_organization_id, v_login_email, v_row.display_name, v_row.first_name, v_row.last_name, true, 'USR' || lpad(v_new_user_id::text, 6, '0'));

  update admin.user_creation_request
  set status = 'Provisioned', provisioned_by_user_id = v_caller_user_id, provisioned_at = now(), created_app_user_id = v_new_user_id
  where user_creation_request_id = p_request_id;

  -- ⚠️ 20260930220000: CLOSES THE EMPLOYEE-LOGIN LOOP. This request may have come from
  --    wfo.fn_request_employee_login (requesting_employee_id set), in which case the employee row
  --    wfo.fn_hire_employee already created still has app_user_id null -- this is the one and
  --    only place that back-fill happens, guarded by "still unlinked" so a request approved
  --    twice, or a race with a manual Link Existing Login, can never overwrite an existing link.
  if v_row.requesting_employee_id is not null then
    update wfo.wfo_employee
    set app_user_id = v_new_user_id
    where employee_id = v_row.requesting_employee_id
      and organization_id = v_row.requested_organization_id
      and app_user_id is null;
  end if;

  return jsonb_build_object('app_user_id', v_new_user_id, 'email', v_login_email);
end;
$function$;

-- ============================================================================================
-- PART B.4: THE REQUEST NOW TELLS THE SUBMIT ROUTINE WHICH EMPLOYEE IT IS FOR
--
-- Same signature as before (3 arguments) -- CREATE OR REPLACE safely reuses the existing object
-- and its existing grants.
-- ============================================================================================

create or replace function wfo.fn_request_employee_login(p_employee_id uuid, p_application_id bigint, p_role_id bigint)
 returns bigint
 language plpgsql
 security definer
 set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
  v_employee wfo.wfo_employee%rowtype;
  v_request admin.user_creation_request;
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_LOGIN']::text[], 'CREATE') then
    raise exception 'Not authorized to request a login for this employee.' using errcode = '42501';
  end if;
  select * into v_employee from wfo.wfo_employee where employee_id = p_employee_id and organization_id = v_org;
  if not found then
    raise exception 'Employee % not found in this organization.', p_employee_id using errcode = 'P0002';
  end if;
  if v_employee.app_user_id is not null then
    raise exception 'This employee already has a linked login.' using errcode = '23514';
  end if;

  -- ⚠️ 20260930220000: FIXED A LATENT BUG FOUND WHILE ADDING THE EMPLOYEE-LINK PARAMETER BELOW.
  --    The previous version of this statement was `SELECT fn(...) INTO v_request;` (no FROM) --
  --    that form does not assign the returned composite into a matching record variable the way
  --    it looks like it should, and failed at runtime with "invalid input syntax for type bigint"
  --    the moment it actually ran (verified live, then fixed, before this migration shipped).
  --    `SELECT * INTO v_request FROM fn(...);` is the verified-working form.
  select * into v_request from admin.fn_submit_user_creation_request(
    v_org, p_application_id, p_role_id,
    v_employee.first_name, v_employee.last_name, trim(v_employee.first_name || ' ' || v_employee.last_name),
    coalesce(v_employee.work_email, ''), v_employee.work_email, v_employee.work_phone, null,
    null, v_employee.hire_date, p_employee_id
  );

  return v_request.user_creation_request_id;
end;
$function$;

-- ============================================================================================
-- PART C: NON-SENSITIVE ADMIN-ONLY PROVISIONING DIAGNOSTICS FOR ONE APP USER
--
-- No passwords, password hashes, tokens or secret values are read or returned -- admin.app_user
-- already carries its own copy of auth_user_id and email, so this never touches auth.users.
-- ============================================================================================

create or replace function admin.fn_provisioning_diagnostics(p_app_user_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_user admin.app_user%rowtype;
  v_org admin.organization%rowtype;
  v_employee jsonb;
  v_org_roles jsonb;
  v_app_roles jsonb;
  v_provisioned jsonb;
  v_warnings text[] := '{}';
  v_is_org_admin boolean;
  v_missing_admin_apps text[];
begin
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may view provisioning diagnostics.';
  end if;

  select * into v_user from admin.app_user where user_id = p_app_user_id;
  if not found then
    raise exception 'App user % was not found.', p_app_user_id;
  end if;

  select * into v_org from admin.organization where organization_id = v_user.organization_id;

  if v_user.auth_user_id is null then
    v_warnings := array_append(v_warnings, 'App User exists but has no linked Auth identity yet -- the invitation has not been sent or not yet accepted.');
  end if;

  select jsonb_build_object('employee_id', e.employee_id, 'employment_status', e.employment_status)
  into v_employee
  from wfo.wfo_employee e where e.app_user_id = v_user.user_id
  limit 1;

  if v_employee is null and exists (
    select 1 from admin.organization_application oa
    where oa.organization_id = v_user.organization_id and oa.application_id = 5 and oa.status = true
  ) then
    v_warnings := array_append(v_warnings, 'Workforce Ops is provisioned to this organization but this App User has no linked Employee record.');
  end if;

  select jsonb_agg(jsonb_build_object('role_id', r.role_id, 'role_code', r.role_code, 'role_name', r.role_name))
  into v_org_roles
  from (select distinct ur.role_id from admin.user_role ur where ur.user_id = v_user.user_id and ur.organization_id = v_user.organization_id and ur.status = true) x
  join admin.role r on r.role_id = x.role_id
  where r.application_id = 2;

  select jsonb_agg(jsonb_build_object('application_id', a.application_id, 'application_code', a.application_code, 'role_id', r.role_id, 'role_code', r.role_code))
  into v_app_roles
  from (select distinct ur.role_id from admin.user_role ur where ur.user_id = v_user.user_id and ur.organization_id = v_user.organization_id and ur.status = true) x
  join admin.role r on r.role_id = x.role_id
  join admin.application a on a.application_id = r.application_id and a.application_id <> 2;

  select jsonb_agg(jsonb_build_object('application_id', a.application_id, 'application_code', a.application_code, 'application_name', a.application_name, 'status', oa.status))
  into v_provisioned
  from admin.organization_application oa join admin.application a on a.application_id = oa.application_id
  where oa.organization_id = v_user.organization_id;

  v_is_org_admin := exists (
    select 1 from admin.user_role ur
    join admin.role r on r.role_id = ur.role_id and r.role_code = 'ORG_ADMIN' and r.organization_id is null
    where ur.user_id = v_user.user_id and ur.organization_id = v_user.organization_id and ur.status = true
  );

  if v_is_org_admin then
    select array_agg(a.application_name) into v_missing_admin_apps
    from admin.organization_application oa
    join admin.application a on a.application_id = oa.application_id
    where oa.organization_id = v_user.organization_id and oa.status = true and a.default_admin_role_code is not null
      and not exists (
        select 1 from admin.user_role ur
        join admin.role r on r.role_id = ur.role_id and r.role_code = a.default_admin_role_code and r.organization_id is null
        where ur.user_id = v_user.user_id and ur.organization_id = v_user.organization_id and ur.status = true
      );
    if v_missing_admin_apps is not null and array_length(v_missing_admin_apps, 1) > 0 then
      v_warnings := array_append(v_warnings, 'Organization Admin, but missing the automatic application administrator role for: ' || array_to_string(v_missing_admin_apps, ', ') || '.');
    end if;
  end if;

  return jsonb_build_object(
    'app_user_id', v_user.user_id,
    'email', v_user.email,
    'display_name', v_user.display_name,
    'status', v_user.status,
    'auth_user_id', v_user.auth_user_id,
    'organization_id', v_user.organization_id,
    'organization_name', v_org.organization_name,
    'employee', v_employee,
    'organization_roles', coalesce(v_org_roles, '[]'::jsonb),
    'application_roles', coalesce(v_app_roles, '[]'::jsonb),
    'provisioned_applications', coalesce(v_provisioned, '[]'::jsonb),
    'warnings', to_jsonb(v_warnings)
  );
end;
$$;

grant execute on function admin.fn_provisioning_diagnostics(bigint) to authenticated;

commit;
