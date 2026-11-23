-- Druthion One -- STAGE 4d of the admin.app_user decommissioning: organization lifecycle, deletion and owner designation on Auth UUIDs. (docs/APP-USER-DECOMMISSION-PLAN.md)
--   fn_create_descendant_organization / fn_provider_create_organization / fn_set_organization_status / fn_protect_organization_hierarchy /
--   fn_organization_status_impact / fn_preview_organization_deletion / fn_delete_organization_cascade: rewritten in place (same signatures).
--   fn_preview_organization_deletion now reports `login_count` (distinct memberships) instead of `app_user_count`; the deletion counts report `login`.
--   fn_delete_organization_cascade: the Auth identities it returns for deletion are those with a membership or employee record in the subtree who hold NOTHING outside it
--     and are not the System Administrator; deleting organizations never touches memberships elsewhere.
--   fn_set_organization_owner_designation: NEW overload (organization, auth_user_id uuid, status).
--   fn_root_organization_owner_contacts: RETURNS auth_user_id uuid (was user_id bigint) with the name/email taken from the employee record.
begin;
do $pre$ begin
  if to_regprocedure('admin.fn_remove_access(uuid,bigint,bigint)') is null then raise exception '20261007160000 requires migration 20261007140000. Nothing was changed.'; end if;
end $pre$;

CREATE OR REPLACE FUNCTION admin.fn_create_descendant_organization(p_parent_organization_id bigint, p_organization_code text, p_organization_name text, p_organization_type text, p_country_id bigint, p_state_id bigint, p_city_id bigint, p_time_zone text, p_currency_code text, p_currency_symbol text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_provider      bigint;
  v_tenant_root   bigint;
  v_scope_source  text;
  v_anchor        bigint;
  v_authorized    boolean := false;
  v_code          text;
  v_name          text;
  v_type          text;
  v_display_order integer;
  v_org_id        bigint;
  v_result        jsonb;
begin
  -- ── 1. THE CALLER IS DERIVED, NEVER SUPPLIED ──────────────────────────────
  -- ⚠️ SECURITY DEFINER DOES NOT CHANGE auth.uid(). It comes from the request's JWT
  --    GUC, not the session role, so every helper below still resolves the human who
  --    made the call even though this body executes as postgres. That is why no
  --    caller id, provider id or tenant root id appears in the signature: each would
  --    be a claim the caller gets to make about themselves.
  if auth.uid() is null or not admin.fn_auth_account_usable(auth.uid()) then
    raise exception 'No active account was found for the current session.';
  end if;

  -- ── 2. A PARENT IS REQUIRED, AND IT IS NEVER THE PROVIDER ─────────────────
  -- ⚠️ THIS IS THE WHOLE NON-OVERLAP WITH OH-1. A direct child of the provider IS a
  --    tenant root; creating one is provider-assisted work and belongs to
  --    fn_provider_create_organization. Refusing a NULL parent and refusing the
  --    provider as parent is what makes it structurally impossible for this function
  --    to mint a tenant root or a second platform root.
  if p_parent_organization_id is null then
    raise exception 'A parent organization is required. Tenant roots are created through the provider-assisted path, not here.';
  end if;

  v_provider := admin.fn_provider_organization_id();
  if v_provider is null then
    raise exception 'The platform provider organization is not configured. Refusing to place an organization in a hierarchy with no canonical root.';
  end if;

  if p_parent_organization_id = v_provider then
    raise exception 'The platform provider organization cannot be the parent here. A direct child of the provider is a tenant root, which is created through the provider-assisted path.';
  end if;

  -- ── 3. THE PARENT MUST EXIST, BE ACTIVE, AND BE CANONICAL ─────────────────
  if not exists (select 1 from admin.organization o
                 where o.organization_id = p_parent_organization_id and o.status = true) then
    raise exception 'Parent organization % does not exist or is not active.', p_parent_organization_id;
  end if;

  -- ⚠️ A NULL TENANT ROOT IS THE SIGNATURE OF AN ORPHAN SUBTREE — an organization
  --    that is not connected to the canonical provider hierarchy at all. M-F refuses
  --    to reparent those, and this refuses to grow them. Note the provider's own
  --    tenant root is also NULL, so this check would catch the provider too; the
  --    explicit check above exists only to give that case its own message.
  v_tenant_root := admin.fn_tenant_root_organization_id(p_parent_organization_id);
  if v_tenant_root is null then
    raise exception 'Parent organization % is not connected to the canonical provider hierarchy. Refusing to create an organization inside a subtree that has no tenant root.', p_parent_organization_id;
  end if;

  -- ── 4. AUTHORIZATION ──────────────────────────────────────────────────────
  -- ⚠️ TWO DIFFERENT QUESTIONS, ASKED OF TWO DIFFERENT PRIMITIVES, IN ORDER.
  --
  --    (a) IS THE PARENT IN THE CALLER'S SCOPE, AND ON WHAT BASIS?
  --        fn_authorized_organizations() answers both at once. It returns at most one
  --        row per organization, with a deterministic precedence
  --        (PROVIDER > ADMIN_ANCHOR > SUBTREE > MEMBERSHIP), and — crucially — the
  --        ANCHOR the row was admitted by.
  --
  --    (b) DOES THE CALLER HOLD ORGANIZATIONS/CREATE FOR THAT BASIS?
  --        fn_has_interface_privilege_in_org is exact-match and hierarchy-blind by
  --        M-B's layer-1 rule. Asking it about the PARENT would defeat the entire
  --        point of this function: a tenant administrator anchored at their tenant
  --        root holds no direct row on a descendant, so the answer there is false
  --        even though they demonstrably administer the whole subtree. It is asked
  --        about the ANCHOR instead — the organization the caller does hold a direct
  --        row in, and the one whose administration the subtree hangs off.
  --
  -- ⚠️ THE ORACLE IS STILL NEVER CALLED WITH AN ORGANIZATION THE CALLER HAS NO ROW
  --    IN. That is M-B's non-circularity invariant, and anchors satisfy it by
  --    construction — fn_authorized_organizations derives them from the caller's own
  --    user_organization and user_role rows. This composition therefore adds no new
  --    recursion risk, which is also why it lives in a SECURITY DEFINER RPC and not
  --    in an RLS policy, where layer 1 calling layer 2 would reopen the loop.
  select s.scope_source, s.anchor_organization_id
    into v_scope_source, v_anchor
  from admin.fn_authorized_organizations() s
  where s.organization_id = p_parent_organization_id;

  if v_scope_source is null then
    raise exception 'You are not authorized to administer organization %.', p_parent_organization_id;
  end if;

  if v_scope_source = 'PROVIDER' then
    -- The caller sees everything because they are a confirmed Platform Administrator.
    -- Re-asked directly rather than inferred from the label.
    v_authorized := coalesce(admin.fn_is_confirmed_administrator(), false);

  elsif v_scope_source in ('ADMIN_ANCHOR', 'SUBTREE') then
    -- ADMIN_ANCHOR: the anchor IS the parent, so this is the exact-match test.
    -- SUBTREE:      the anchor is the administered ancestor the parent descends from.
    if v_anchor is null then
      raise exception 'Organization % is in your scope as % but names no anchor. Refusing to create beneath a scope row that cannot be attributed.', p_parent_organization_id, v_scope_source;
    end if;
    v_authorized := coalesce(
      admin.fn_has_interface_privilege_in_org(v_anchor, array['ORGANIZATIONS'], 'CREATE'), false);

  elsif v_scope_source = 'MEMBERSHIP' then
    -- ⚠️ MEMBERSHIP IS VISIBILITY, NOT AUTHORITY. A plain user_organization row makes
    --    an organization visible and confers no administrative privilege whatsoever.
    --    If this arm ever granted creation, every member of every tenant could grow
    --    the hierarchy. It is named explicitly rather than left to fall through a
    --    default, so the refusal is a decision in the code and not an accident of
    --    control flow.
    v_authorized := false;

  else
    -- ⚠️ AN UNRECOGNISED SCOPE ARM FAILS CLOSED, LOUDLY. If fn_authorized_organizations
    --    ever grows a new scope_source, a bare `else false` would deny it silently and
    --    whoever added the arm would be left guessing. Refusing by name says which
    --    arm nobody has reviewed for creation authority yet.
    raise exception 'Organization % is in your scope as an unrecognised scope source (%). Refusing to create beneath a scope arm that has not been reviewed for creation authority.', p_parent_organization_id, v_scope_source;
  end if;

  if not v_authorized then
    raise exception 'You are not authorized to create organizations under organization %.', p_parent_organization_id;
  end if;

  -- ── 5. NORMALIZATION AND REQUIRED FIELDS ──────────────────────────────────
  -- ⚠️ NORMALISED IDENTICALLY TO fn_create_tenant_organization AND
  --    fn_complete_organization_onboarding: upper(btrim()) on the code, btrim() on the
  --    name, nullif(btrim(coalesce(...,'')),'') on the optional text. Three creation
  --    paths that normalize differently produce three different ideas of what a
  --    duplicate is.
  v_code := upper(btrim(coalesce(p_organization_code, '')));
  if v_code = '' then
    raise exception 'Organization code is required.';
  end if;

  v_name := btrim(coalesce(p_organization_name, ''));
  if v_name = '' then
    raise exception 'Organization name is required.';
  end if;

  if p_country_id is null or p_state_id is null or p_city_id is null then
    raise exception 'Country, state, and city are required.';
  end if;

  -- ⚠️ organization_type IS WRITTEN EXPLICITLY HERE, DELIBERATELY UNLIKE M-G. The
  --    live primitive accepts p_organization_type and omits the column from its
  --    INSERT list, so the argument is silently discarded and the column takes its
  --    default. That is invisible today only because the live CHECK admits exactly
  --    one value. This function validates the argument and writes the column, so the
  --    day a second type is permitted the caller's choice is honoured rather than
  --    dropped. The accepted set is pinned to the live CHECK, and the migration's
  --    preflight asserts that the CHECK still permits only OPERATING_ENTITY — so if
  --    the constraint is ever widened, the preflight says this function needs
  --    revisiting instead of silently rejecting a now-legal value.
  v_type := upper(btrim(coalesce(p_organization_type, '')));
  if v_type = '' then
    v_type := 'OPERATING_ENTITY';
  end if;
  if v_type <> 'OPERATING_ENTITY' then
    raise exception 'Organization type % is not permitted. This platform currently allows only OPERATING_ENTITY.', v_type;
  end if;

  -- ── 6. THE WRITE ──────────────────────────────────────────────────────────
  -- ⚠️ THE SAME ADVISORY KEY M-F AND M-G USE (4924017023110001), ON PURPOSE. One
  --    shared key across every hierarchy writer means there is exactly one lock to
  --    acquire and therefore no lock-ordering problem between them. It is taken
  --    BEFORE the duplicate-code read and before max(display_order) is read, so both
  --    are serialized against concurrent creations rather than racing them.
  --
  -- ⚠️ AND THE UNIQUE INDEX IS STILL THE REAL GUARANTEE. The duplicate check below is
  --    procedural; it produces the message a person should see. If it were ever the
  --    only protection, two sessions that somehow skipped this lock would both pass
  --    it. The migration's preflight refuses to install this function on a database
  --    where the UNIQUE index on organization_code is missing.
  perform pg_advisory_xact_lock(4924017023110001);

  if exists (select 1 from admin.organization o where o.organization_code = v_code) then
    raise exception 'Organization code % is already in use.', v_code;
  end if;

  -- display_order is per sibling group — among the CHOSEN PARENT's children, not
  -- platform-wide. The caller does not supply it and cannot influence it.
  select coalesce(max(o.display_order), 0) + 1
    into v_display_order
  from admin.organization o
  where o.parent_organization_id = p_parent_organization_id;

  insert into admin.organization (
    organization_code, organization_name, organization_type, parent_organization_id,
    country_id, state_id, city_id,
    time_zone, currency_code, currency_symbol,
    display_order, status
  )
  values (
    v_code, v_name, v_type, p_parent_organization_id,
    p_country_id, p_state_id, p_city_id,
    nullif(btrim(coalesce(p_time_zone, '')), ''),
    nullif(btrim(coalesce(p_currency_code, '')), ''),
    nullif(btrim(coalesce(p_currency_symbol, '')), ''),
    v_display_order, true
  )
  returning organization_id into v_org_id;

  -- ── 7. THE RESULT MUST BE IN THE SAME TENANT, MEASURED AFTER THE FACT ─────
  -- ⚠️ ASSERTED, NOT ASSUMED. The parent's tenant was resolved before the insert; the
  --    new row's tenant is resolved after it, by the same M-F function, and they must
  --    agree. If they ever do not, the hierarchy moved underneath this transaction and
  --    it must not commit a cross-tenant organization just because the INSERT returned
  --    an id.
  if admin.fn_tenant_root_organization_id(v_org_id) is distinct from v_tenant_root then
    raise exception 'Refusing to create organization %: it resolves to tenant root % but its parent % resolves to %.',
      v_org_id,
      coalesce(admin.fn_tenant_root_organization_id(v_org_id)::text, 'NULL'),
      p_parent_organization_id,
      v_tenant_root;
  end if;

  -- ── 8. METADATA FOR THE FRONTEND ──────────────────────────────────────────
  -- Read back from the table, so the caller sees what was stored — including the
  -- normalization applied to the code and the display_order they did not supply.
  select jsonb_build_object(
           'organization_id',             o.organization_id,
           'organization_code',           o.organization_code,
           'organization_name',           o.organization_name,
           'organization_type',           o.organization_type,
           'parent_organization_id',      o.parent_organization_id,
           'tenant_root_organization_id', admin.fn_tenant_root_organization_id(o.organization_id),
           'status',                      o.status,
           'display_order',               o.display_order
         )
    into v_result
  from admin.organization o
  where o.organization_id = v_org_id;

  if v_result is null then
    raise exception 'The organization was created (id %) but could not be read back.', v_org_id;
  end if;

  return v_result;
end
$function$;

CREATE OR REPLACE FUNCTION admin.fn_provider_create_organization(p_organization_code text, p_organization_name text, p_organization_type text, p_country_id bigint, p_state_id bigint, p_city_id bigint, p_time_zone text, p_currency_code text, p_currency_symbol text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_provider bigint;
  v_org_id   bigint;
  v_result   jsonb;
begin
  -- ── 1. THE CALLER IS DERIVED, NEVER SUPPLIED ──────────────────────────────
  -- ⚠️ SECURITY DEFINER DOES NOT CHANGE auth.uid(). It is read from the request's
  --    JWT GUC, not from the session role, so auth.uid() still resolves the
  --    human who made the call even though the body executes as postgres. That is
  --    the whole reason this wrapper can be authorized at all, and it is why no
  --    caller id, provider id or parent id appears in the signature: every one of
  --    them would be a claim the caller gets to make about themselves.
  if auth.uid() is null or not admin.fn_auth_account_usable(auth.uid()) then
    raise exception 'No active account was found for the current session.';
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

CREATE OR REPLACE FUNCTION admin.fn_set_organization_status(p_organization_id bigint, p_status boolean, p_reason text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_before jsonb;
  v_org admin.organization%rowtype;
  v_audit_id bigint;
begin
  if auth.uid() is null or not admin.fn_auth_account_usable(auth.uid()) then
    raise exception 'No active account was found for the current session.';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  if p_organization_id is null or p_status is null then
    raise exception 'An organization and a status are required.';
  end if;

  -- Impact/preview, computed BEFORE the write (previous_status is what it says).
  v_before := admin.fn_organization_status_impact(p_organization_id);

  select * into v_org from admin.organization where organization_id = p_organization_id;
  if not found then
    raise exception 'Organization % was not found.', p_organization_id;
  end if;

  if (v_before ->> 'current_status')::boolean is not distinct from p_status then
    -- No-op: still audited, so a "Save Changes" that doesn't touch status never
    -- fires the trigger's authorization path unnecessarily, but an explicit
    -- Activate/Deactivate on a status that already matches is a no-op worth a
    -- clear answer rather than a silent success.
    return v_before || jsonb_build_object('changed', false, 'previous_status', v_org.status, 'new_status', p_status);
  end if;

  update admin.organization set status = p_status where organization_id = p_organization_id;

  insert into admin.organization_status_audit
    (organization_id, organization_code, organization_name, actor_auth_user_id,
     previous_status, new_status, reason, descendant_count, affected_user_count)
  values
    (p_organization_id, v_org.organization_code, v_org.organization_name, auth.uid(),
     v_org.status, p_status, p_reason,
     coalesce((v_before ->> 'descendant_count')::int, 0),
     coalesce((v_before ->> 'affected_user_count')::int, 0))
  returning organization_status_audit_id into v_audit_id;

  return admin.fn_organization_status_impact(p_organization_id)
    || jsonb_build_object('changed', true, 'previous_status', v_org.status, 'new_status', p_status, 'audit_reference', v_audit_id);
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_protect_organization_hierarchy()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_provider        bigint;
  v_parent_changed  boolean;
  v_status_changed  boolean;
  v_old_tenant      bigint;
  v_new_tenant      bigint;
  v_caller_active_org bigint;
begin
  v_provider       := admin.fn_provider_organization_id();
  v_parent_changed := new.parent_organization_id is distinct from old.parent_organization_id;
  v_status_changed := new.status is distinct from old.status;

  -- ══ 1. PROVIDER PROTECTION ═══════════════════════════════════════════════
  if v_provider is not null and new.organization_id = v_provider then
    if new.parent_organization_id is not null then
      raise exception 'The platform provider organization must remain a root. Reparenting it would revoke every administrator''s authority platform-wide (organization_id %).', v_provider;
    end if;
    if new.status is distinct from true then
      raise exception 'The platform provider organization must remain active. Deactivating it would revoke every administrator''s authority platform-wide (organization_id %).', v_provider;
    end if;
  end if;

  -- ══ 1B. STATUS-CHANGE AUTHORIZATION ═══════════════════════════════════════
  -- ⚠️ 20260930210000: NEW. Runs for every status-only change on a non-provider
  --    row (the provider's own status change already raised above, unconditionally,
  --    for every caller). ROOT may change any non-provider organization's status.
  --    Anyone else needs ORGANIZATIONS/UPDATE on the row AND the target must be
  --    their own active organization or a direct child of it -- matching "may
  --    activate/deactivate its own organization, or a direct child it is
  --    authorized to manage", not any organization it merely has a grant on.
  if v_status_changed and not (v_provider is not null and new.organization_id = v_provider) then
    if not admin.fn_is_confirmed_administrator() then
      if auth.uid() is null or not admin.fn_auth_account_usable(auth.uid()) then
        raise exception 'No active account was found for the current session.';
      end if;

      select active_organization_id into v_caller_active_org
      from admin.user_context where auth_user_id = auth.uid();

      if not (
        admin.fn_has_interface_privilege_in_org(new.organization_id, array['ORGANIZATIONS'], 'UPDATE')
        and v_caller_active_org is not null
        and (
          new.organization_id = v_caller_active_org
          or new.parent_organization_id = v_caller_active_org
        )
      ) then
        raise exception 'You do not have permission to change the status of organization %.', new.organization_id;
      end if;
    end if;
  end if;

  -- Nothing below concerns a row whose parent did not move.
  if not v_parent_changed then
    return new;
  end if;

  -- ══ 2. AUTHORITY -- UNCHANGED ═════════════════════════════════════════════
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed Platform Administrator may change an organization''s parent.';
  end if;

  -- ══ 3. CONCURRENCY ═══════════════════════════════════════════════════════
  perform pg_advisory_xact_lock(4924017023110001::bigint);

  -- ══ 4. SELF-PARENT ═══════════════════════════════════════════════════════
  if new.parent_organization_id = new.organization_id then
    raise exception 'An organization cannot be its own parent (organization_id %).', new.organization_id;
  end if;

  -- ══ 5. TARGET PARENT MUST NOT BE INSIDE THE MOVING SUBTREE ═══════════════
  if exists (
    with recursive subtree as (
      select o.organization_id,
             1                        as depth,
             array[o.organization_id] as visited
      from admin.organization o
      where o.organization_id = new.organization_id
      union all
      select child.organization_id,
             s.depth + 1,
             array_append(s.visited, child.organization_id)
      from subtree s
      join admin.organization child
        on child.parent_organization_id = s.organization_id
      where s.depth < 64
        and not (child.organization_id = any (s.visited))
    )
    select 1 from subtree where organization_id = new.parent_organization_id
  ) then
    raise exception 'This move would create a circular organization hierarchy: organization % is inside the subtree of organization %.', new.parent_organization_id, new.organization_id;
  end if;

  -- ══ 6. ORPHAN ATTACHMENT ═══════════════════════════════════════════════
  if old.parent_organization_id is null
     and v_provider is not null
     and new.parent_organization_id = v_provider
     and old.organization_id is distinct from v_provider then
    return new;
  end if;

  -- ══ 7. PROVIDER IS THE ONLY ROOT ═════════════════════════════════════════
  if new.parent_organization_id is null then
    raise exception 'Only the platform provider organization may be a root. Organization % cannot be promoted to a root.', new.organization_id;
  end if;

  -- ══ 8. TENANT BOUNDARY ═══════════════════════════════════════════════════
  if old.parent_organization_id is not distinct from v_provider then
    raise exception 'A tenant root organization must remain a direct child of the platform provider (organization_id %).', new.organization_id;
  end if;

  v_old_tenant := admin.fn_tenant_root_organization_id(new.organization_id);
  v_new_tenant := admin.fn_tenant_root_organization_id(new.parent_organization_id);

  if v_old_tenant is null then
    raise exception 'Organization % is not connected to the canonical provider hierarchy, so its tenant cannot be established. Refusing the move rather than inventing one.', new.organization_id;
  end if;
  if v_new_tenant is null then
    raise exception 'The proposed parent (organization %) is not inside a tenant of the canonical provider hierarchy. Organization % cannot be moved there.', new.parent_organization_id, new.organization_id;
  end if;
  if v_old_tenant <> v_new_tenant then
    raise exception 'Cross-tenant moves are not permitted through a generic update. Organization % belongs to tenant %, and the proposed parent belongs to tenant %.', new.organization_id, v_old_tenant, v_new_tenant;
  end if;

  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_organization_status_impact(p_organization_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_org admin.organization%rowtype;
  v_descendant_count integer;
  v_user_count integer;
  v_app_count integer;
  v_ancestor_inactive boolean;
begin
  select * into v_org from admin.organization where organization_id = p_organization_id;
  if not found then
    raise exception 'Organization % was not found.', p_organization_id;
  end if;

  if not admin.fn_can_access_organization(p_organization_id) then
    raise exception 'You do not have permission to view this organization.';
  end if;

  with recursive subtree as (
    select organization_id from admin.organization where organization_id = p_organization_id
    union all
    select o.organization_id
    from subtree s
    join admin.organization o on o.parent_organization_id = s.organization_id
  )
  select count(*) - 1 into v_descendant_count from subtree;

  with recursive subtree as (
    select organization_id from admin.organization where organization_id = p_organization_id
    union all
    select o.organization_id
    from subtree s
    join admin.organization o on o.parent_organization_id = s.organization_id
  )
  select count(distinct uo.auth_user_id) into v_user_count
  from admin.user_organization uo
  where uo.organization_id in (select organization_id from subtree)
    and uo.status = true;

  select count(*) into v_app_count
  from admin.organization_application oa
  where oa.organization_id = p_organization_id and oa.status = true;

  v_ancestor_inactive :=
    v_org.parent_organization_id is not null
    and not admin.fn_is_organization_effectively_active(v_org.parent_organization_id);

  return jsonb_build_object(
    'organization_id', v_org.organization_id,
    'organization_code', v_org.organization_code,
    'organization_name', v_org.organization_name,
    'current_status', v_org.status,
    'effectively_active', admin.fn_is_organization_effectively_active(p_organization_id),
    'ancestor_inactive', v_ancestor_inactive,
    'descendant_count', v_descendant_count,
    'affected_user_count', v_user_count,
    'active_application_count', v_app_count
  );
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_preview_organization_deletion(p_organization_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_org admin.organization%rowtype;
  v_provider bigint;
  v_org_ids bigint[];
  v_role_ids bigint[];
  v_descendant_count integer;
  v_login_count integer;
  v_employee_count integer;
  v_role_count integer;
  v_app_assignment_count integer;
  v_location_count integer;
begin
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may preview or perform a permanent organization deletion.';
  end if;

  select * into v_org from admin.organization where organization_id = p_organization_id;
  if not found then
    raise exception 'Organization % was not found.', p_organization_id;
  end if;

  v_provider := admin.fn_provider_organization_id();
  if p_organization_id = v_provider then
    raise exception 'Druthion Platform Operations cannot be deleted.';
  end if;

  with recursive subtree as (
    select organization_id from admin.organization where organization_id = p_organization_id
    union all
    select o.organization_id from subtree s join admin.organization o on o.parent_organization_id = s.organization_id
  )
  select array_agg(organization_id) into v_org_ids from subtree;

  select array_agg(role_id) into v_role_ids from admin.role where organization_id = any(v_org_ids);

  select count(*) - 1 into v_descendant_count from unnest(v_org_ids) x;
  select count(distinct uo.auth_user_id) into v_login_count from admin.user_organization uo where uo.organization_id = any(v_org_ids);
  select count(*) into v_employee_count from wfo.wfo_employee where organization_id = any(v_org_ids);
  select coalesce(array_length(v_role_ids, 1), 0) into v_role_count;
  select count(*) into v_app_assignment_count from admin.organization_application where organization_id = any(v_org_ids);
  select count(*) into v_location_count from admin.organization_location where organization_id = any(v_org_ids);

  return jsonb_build_object(
    'organization_id', v_org.organization_id,
    'organization_code', v_org.organization_code,
    'organization_name', v_org.organization_name,
    'descendant_count', v_descendant_count,
    'login_count', v_login_count,
    'employee_count', v_employee_count,
    'organization_owned_role_count', v_role_count,
    'application_assignment_count', v_app_assignment_count,
    'location_count', v_location_count,
    'already_deletion_pending', v_org.deletion_pending
  );
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_delete_organization_cascade(p_organization_id bigint, p_confirmation text, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller_active_org bigint;
  v_provider bigint;
  v_org admin.organization%rowtype;
  v_org_ids bigint[];
  v_role_ids bigint[];
  v_auth_user_ids uuid[];
  v_counts jsonb := '{}'::jsonb;
  v_rc integer;
  v_manifest_id bigint;
begin
  if auth.uid() is null or not admin.fn_auth_account_usable(auth.uid()) then
    raise exception 'No active account was found for the current session.';
  end if;
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may permanently delete an organization.';
  end if;
  v_provider := admin.fn_provider_organization_id();
  select active_organization_id into v_caller_active_org
  from admin.user_context where auth_user_id = auth.uid();
  if v_provider is null or v_caller_active_org is distinct from v_provider then
    raise exception 'Return to Druthion Platform Operations before performing a permanent deletion.';
  end if;
  if p_confirmation is distinct from 'DELETE' then
    raise exception 'Type DELETE exactly to confirm this permanent deletion.';
  end if;
  if p_reason is null or btrim(p_reason) = '' then
    raise exception 'A deletion reason is required.';
  end if;
  select * into v_org from admin.organization where organization_id = p_organization_id;
  if not found then
    raise exception 'Organization % was not found.', p_organization_id;
  end if;
  if p_organization_id = v_provider then
    raise exception 'Druthion Platform Operations cannot be deleted.';
  end if;
  if v_org.deletion_pending then
    raise exception 'Organization % is already being deleted.', p_organization_id;
  end if;
  with recursive subtree as (
    select organization_id from admin.organization where organization_id = p_organization_id
    union all
    select o.organization_id from subtree s join admin.organization o on o.parent_organization_id = s.organization_id
  )
  select array_agg(organization_id) into v_org_ids from subtree;
  update admin.organization set deletion_pending = true where organization_id = any(v_org_ids);
  select array_agg(role_id) into v_role_ids from admin.role where organization_id = any(v_org_ids);
  -- The Auth identities this deletion can orphan: everyone with a membership or an employee record in the subtree who holds NOTHING outside it and is not the System Administrator.
  select array_agg(distinct x.auth_user_id) into v_auth_user_ids
  from (select uo.auth_user_id from admin.user_organization uo where uo.organization_id = any(v_org_ids)
        union select e.auth_user_id from wfo.wfo_employee e where e.organization_id = any(v_org_ids) and e.auth_user_id is not null) x
  where not exists (select 1 from admin.user_organization u2 where u2.auth_user_id = x.auth_user_id and u2.organization_id <> all(v_org_ids))
    and not exists (select 1 from admin.user_role r2 where r2.auth_user_id = x.auth_user_id and r2.organization_id <> all(v_org_ids))
    and not exists (select 1 from wfo.wfo_employee e2 where e2.auth_user_id = x.auth_user_id and e2.organization_id <> all(v_org_ids))
    and not admin.fn_user_holds_admin_role(x.auth_user_id);
  v_counts := v_counts || jsonb_build_object(
    'app_audit_event', (select count(*) from app_audit.event where organization_id = any(v_org_ids)),
    'app_audit_access_change_audit', (select count(*) from app_audit.access_change_audit where organization_id = any(v_org_ids)),
    'app_audit_impersonation_audit', (select count(*) from app_audit.impersonation_audit where organization_id = any(v_org_ids)),
    'app_audit_user_login_session', (select count(*) from app_audit.user_login_session where organization_id = any(v_org_ids) or auth_user_id = any(v_auth_user_ids)),
    'admin_access_change_audit', (select count(*) from admin.access_change_audit where organization_id = any(v_org_ids))
  );
  delete from app_audit.event where organization_id = any(v_org_ids);
  delete from app_audit.access_change_audit where organization_id = any(v_org_ids);
  delete from app_audit.impersonation_audit where organization_id = any(v_org_ids);
  delete from app_audit.user_login_session where organization_id = any(v_org_ids) or auth_user_id = any(v_auth_user_ids);
  delete from admin.access_change_audit where organization_id = any(v_org_ids);
  delete from admin.organization_status_audit where organization_id = any(v_org_ids);
  delete from admin.organization_role_publication_backfill_log where organization_id = any(v_org_ids);
  update app_audit.password_admin_audit set target_auth_user_id = null where target_auth_user_id = any(v_auth_user_ids);
  update app_audit.password_admin_audit set actor_auth_user_id = null where actor_auth_user_id = any(v_auth_user_ids);
  update app_audit.installation_state set completed_by_auth_user_id = null where completed_by_auth_user_id = any(v_auth_user_ids);
  delete from wfo.wfo_employee_address        where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_certification  where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_compensation   where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_contact        where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_document       where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_manager_history where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_personal       where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_project        where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_skill          where organization_id = any(v_org_ids);
  delete from wfo.wfo_leave_request           where organization_id = any(v_org_ids);
  delete from wfo.wfo_onboarding_item         where organization_id = any(v_org_ids);
  delete from wfo.wfo_task                    where organization_id = any(v_org_ids);
  delete from wfo.wfo_timesheet               where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_job_history    where organization_id = any(v_org_ids);
  select count(*) into v_rc from wfo.wfo_employee where organization_id = any(v_org_ids);
  v_counts := v_counts || jsonb_build_object('wfo_employee', v_rc);
  update wfo.wfo_employee set department_id = null where organization_id = any(v_org_ids);
  update wfo.wfo_department set manager_employee_id = null where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee where organization_id = any(v_org_ids);
  delete from wfo.wfo_department where organization_id = any(v_org_ids);
  delete from wfo.wfo_job_pay_band where organization_id = any(v_org_ids);
  delete from wfo.wfo_job where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_number_counter where organization_id = any(v_org_ids);
  delete from wfo.wfo_project where organization_id = any(v_org_ids);
  delete from wfo.wfo_skill where organization_id = any(v_org_ids);
  delete from wfo.wfo_knowledge_article where organization_id = any(v_org_ids);
  delete from wfo.wfo_requirement where organization_id = any(v_org_ids);
  select count(*) into v_rc from mfin.ap_invoice where organization_id = any(v_org_ids);
  v_counts := v_counts || jsonb_build_object('mfin_ap_invoice', v_rc);
  select count(*) into v_rc from mfin.ar_invoice where organization_id = any(v_org_ids);
  v_counts := v_counts || jsonb_build_object('mfin_ar_invoice', v_rc);
  delete from mfin.payment_allocation pa using mfin.payment p
    where pa.payment_id = p.id and p.organization_id = any(v_org_ids);
  delete from mfin.receipt_allocation ra using mfin.receipt r
    where ra.receipt_id = r.id and r.organization_id = any(v_org_ids);
  delete from mfin.ap_credit_note_line l using mfin.ap_credit_note n
    where l.ap_credit_note_id = n.id and n.organization_id = any(v_org_ids);
  delete from mfin.ar_credit_note_line l using mfin.ar_credit_note n
    where l.ar_credit_note_id = n.id and n.organization_id = any(v_org_ids);
  delete from mfin.ap_invoice_line l using mfin.ap_invoice i
    where l.ap_invoice_id = i.id and i.organization_id = any(v_org_ids);
  delete from mfin.ar_invoice_line l using mfin.ar_invoice i
    where l.ar_invoice_id = i.id and i.organization_id = any(v_org_ids);
  delete from mfin.journal_entry_line l using mfin.journal_entry j
    where l.journal_entry_id = j.id and j.organization_id = any(v_org_ids);
  delete from mfin.ap_credit_note where organization_id = any(v_org_ids);
  delete from mfin.ar_credit_note where organization_id = any(v_org_ids);
  delete from mfin.payment where organization_id = any(v_org_ids);
  delete from mfin.receipt where organization_id = any(v_org_ids);
  delete from mfin.ap_invoice where organization_id = any(v_org_ids);
  delete from mfin.ar_invoice where organization_id = any(v_org_ids);
  delete from mfin.period_status_event where organization_id = any(v_org_ids);
  delete from mfin.account_period_balance where organization_id = any(v_org_ids);
  delete from mfin.journal_entry where organization_id = any(v_org_ids);
  delete from mfin.project_vendor pv using mfin.project pr
    where pv.project_id = pr.id and pr.organization_id = any(v_org_ids);
  delete from mfin.service_item si using mfin.chart_of_accounts c
    where si.chart_of_accounts_id = c.id and c.organization_id = any(v_org_ids);
  delete from mfin.import_row ir using mfin.import_job ij
    where ir.import_job_id = ij.id and ij.organization_id = any(v_org_ids);
  delete from mfin.import_job where organization_id = any(v_org_ids);
  execute 'alter table mfin.document_sequence disable trigger trg_mfin_guard_document_sequence';
  delete from mfin.document_sequence where organization_id = any(v_org_ids);
  execute 'alter table mfin.document_sequence enable trigger trg_mfin_guard_document_sequence';
  delete from mfin.customer where organization_id = any(v_org_ids);
  delete from mfin.vendor where organization_id = any(v_org_ids);
  delete from mfin.project where organization_id = any(v_org_ids);
  delete from mfin.posting_batch where organization_id = any(v_org_ids);
  delete from mfin.account a using mfin.chart_of_accounts c
    where a.chart_of_accounts_id = c.id and c.organization_id = any(v_org_ids);
  execute 'alter table mfin.accounting_period disable trigger trg_mfin_guard_accounting_period';
  delete from mfin.accounting_period ap using mfin.fiscal_year fy, mfin.fiscal_calendar fc
    where ap.fiscal_year_id = fy.id and fy.fiscal_calendar_id = fc.id and fc.organization_id = any(v_org_ids);
  execute 'alter table mfin.accounting_period enable trigger trg_mfin_guard_accounting_period';
  delete from mfin.accounting_book where organization_id = any(v_org_ids);
  delete from mfin.chart_of_accounts where organization_id = any(v_org_ids);
  delete from mfin.fiscal_year fy using mfin.fiscal_calendar fc
    where fy.fiscal_calendar_id = fc.id and fc.organization_id = any(v_org_ids);
  delete from mfin.fiscal_calendar where organization_id = any(v_org_ids);
  delete from mfin.legal_entity_currency lc using mfin.legal_entity le
    where lc.legal_entity_id = le.id and le.organization_id = any(v_org_ids);
  delete from mfin.payment_term where organization_id = any(v_org_ids);
  delete from mfin.tax_rate tr using mfin.tax_category tc, mfin.tax_regime treg
    where tr.tax_category_id = tc.id and tc.tax_regime_id = treg.id and treg.organization_id = any(v_org_ids);
  delete from mfin.tax_category tc using mfin.tax_regime treg
    where tc.tax_regime_id = treg.id and treg.organization_id = any(v_org_ids);
  delete from mfin.tax_jurisdiction tj using mfin.tax_regime treg
    where tj.tax_regime_id = treg.id and treg.organization_id = any(v_org_ids);
  delete from mfin.tax_regime where organization_id = any(v_org_ids);
  delete from mfin.legal_entity where organization_id = any(v_org_ids);
  delete from admin.role_interface_privilege where role_id = any(v_role_ids);
  delete from admin.role_application where role_id = any(v_role_ids);
  delete from admin.organization_role where organization_id = any(v_org_ids) or role_id = any(v_role_ids);
  delete from admin.user_role where organization_id = any(v_org_ids);
  select coalesce(array_length(v_role_ids, 1), 0) into v_rc;
  v_counts := v_counts || jsonb_build_object('organization_owned_roles', v_rc);
  delete from admin.role where role_id = any(v_role_ids);
  delete from admin.organization_application where organization_id = any(v_org_ids);
  delete from admin.organization_location where organization_id = any(v_org_ids);
  delete from admin.organization_theme_settings where organization_id = any(v_org_ids);
  delete from admin.themes where organization_id = any(v_org_ids);
  delete from admin.document_link dl using admin.document d
    where dl.document_id = d.id and d.organization_id = any(v_org_ids);
  delete from admin.document where organization_id = any(v_org_ids);
  delete from admin.document_folder where organization_id = any(v_org_ids);
  delete from admin.code_value where organization_id = any(v_org_ids);
  delete from admin.organization_owner_designation where organization_id = any(v_org_ids);
  delete from admin.user_creation_request_assignment where organization_id = any(v_org_ids);
  delete from admin.user_creation_request_status_history ucrsh using admin.user_creation_request ucr
    where ucrsh.user_creation_request_id = ucr.user_creation_request_id and ucr.requested_organization_id = any(v_org_ids);
  delete from admin.user_creation_request where requested_organization_id = any(v_org_ids);
  select coalesce(array_length(v_auth_user_ids, 1), 0) into v_rc;
  v_counts := v_counts || jsonb_build_object('login', v_rc);
  delete from admin.user_activation_event where auth_user_id = any(v_auth_user_ids);
  delete from admin.user_invitation where auth_user_id = any(v_auth_user_ids);
  update admin.user_invitation set created_by_auth_user_id = null where created_by_auth_user_id = any(v_auth_user_ids);
  delete from admin.user_context where auth_user_id = any(v_auth_user_ids);
  update admin.user_context set active_organization_id = null, active_application_id = null where active_organization_id = any(v_org_ids);
  delete from admin.user_organization where organization_id = any(v_org_ids);
  update admin.organization set created_by_auth_user_id = null where created_by_auth_user_id = any(v_auth_user_ids);
  update admin.organization set updated_by_auth_user_id = null where updated_by_auth_user_id = any(v_auth_user_ids);
  update admin.organization_theme_settings set updated_by_auth_user_id = null where updated_by_auth_user_id = any(v_auth_user_ids);
  update admin.role set created_by_auth_user_id = null where created_by_auth_user_id = any(v_auth_user_ids);
  update admin.role set updated_by_auth_user_id = null where updated_by_auth_user_id = any(v_auth_user_ids);
  update admin.role_interface_privilege set created_by_auth_user_id = null where created_by_auth_user_id = any(v_auth_user_ids);
  update admin.role_interface_privilege set updated_by_auth_user_id = null where updated_by_auth_user_id = any(v_auth_user_ids);
  update admin.themes set created_by_auth_user_id = null where created_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_department set created_by_auth_user_id = null where created_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_department set updated_by_auth_user_id = null where updated_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_job set created_by_auth_user_id = null where created_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_job set updated_by_auth_user_id = null where updated_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_project set created_by_auth_user_id = null where created_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_project set updated_by_auth_user_id = null where updated_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_skill set created_by_auth_user_id = null where created_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_skill set updated_by_auth_user_id = null where updated_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_knowledge_article set created_by_auth_user_id = null where created_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_knowledge_article set updated_by_auth_user_id = null where updated_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_requirement set created_by_auth_user_id = null where created_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_requirement set updated_by_auth_user_id = null where updated_by_auth_user_id = any(v_auth_user_ids);
  delete from admin.organization
  where organization_id = any(v_org_ids)
    and organization_id <> p_organization_id;
  delete from admin.organization where organization_id = p_organization_id;
  if v_auth_user_ids is not null then
    select array_agg(au) into v_auth_user_ids
    from unnest(v_auth_user_ids) as au
    where not exists (select 1 from admin.user_organization where auth_user_id = au)
      and not exists (select 1 from admin.user_role where auth_user_id = au)
      and not exists (select 1 from wfo.wfo_employee where auth_user_id = au)
      and not admin.fn_user_holds_admin_role(au);
  end if;
  insert into admin.organization_deletion_manifest
    (organization_id, organization_code, organization_name, parent_organization_id,
     actor_auth_user_id, reason, descendant_organization_ids, deletion_counts, auth_cleanup_status)
  values
    (v_org.organization_id, v_org.organization_code, v_org.organization_name, v_org.parent_organization_id,
     auth.uid(), p_reason, v_org_ids, v_counts, '[]'::jsonb)
  returning organization_deletion_manifest_id into v_manifest_id;
  return jsonb_build_object(
    'organization_id', v_org.organization_id,
    'organization_code', v_org.organization_code,
    'organization_name', v_org.organization_name,
    'manifest_id', v_manifest_id,
    'descendant_organization_ids', v_org_ids,
    'auth_user_ids_to_delete', coalesce(v_auth_user_ids, '{}'::uuid[]),
    'counts', v_counts
  );
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_set_organization_owner_designation(p_organization_id bigint, p_auth_user_id uuid, p_status boolean)
 RETURNS admin.organization_owner_designation
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_result admin.organization_owner_designation;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  if not admin.fn_auth_account_usable(auth.uid()) then raise exception 'No active account was found for the caller.'; end if;
  if p_organization_id is null or p_auth_user_id is null then raise exception 'Organization and user are required.'; end if;
  if not (
    admin.fn_is_confirmed_administrator()
    or admin.fn_can_manage_user_organization(p_organization_id, case when p_status then 'CREATE' else 'UPDATE' end)
  ) then
    raise exception 'You do not have permission to manage organization owner designations.';
  end if;
  if not exists (
    select 1 from admin.user_organization m
    where m.auth_user_id = p_auth_user_id and m.organization_id = p_organization_id and m.status
  ) then
    raise exception 'The designated owner must have an active membership in the organization.';
  end if;
  if not p_status then
    perform 1 from admin.organization_owner_designation
    where organization_id = p_organization_id and status
    for update;
    if (select count(*) from admin.organization_owner_designation
        where organization_id = p_organization_id and status) <= 1 then
      raise exception 'Refusing to remove the last active organization owner. Designate a replacement first.';
    end if;
  end if;
  insert into admin.organization_owner_designation (
    organization_id, auth_user_id, status, designated_by_auth_user_id, designated_at, removed_by_auth_user_id, removed_at, updated_at
  ) values (
    p_organization_id, p_auth_user_id, p_status, auth.uid(), now(),
    case when p_status then null else auth.uid() end,
    case when p_status then null else now() end,
    now()
  )
  on conflict (organization_id, auth_user_id) do update
  set status = excluded.status,
      designated_by_auth_user_id = case when excluded.status then auth.uid() else organization_owner_designation.designated_by_auth_user_id end,
      designated_at = case when excluded.status then now() else organization_owner_designation.designated_at end,
      removed_by_auth_user_id = case when excluded.status then null else auth.uid() end,
      removed_at = case when excluded.status then null else now() end,
      updated_at = now()
  returning * into v_result;
  return v_result;
end
$function$;

drop function admin.fn_root_organization_owner_contacts();
CREATE OR REPLACE FUNCTION admin.fn_root_organization_owner_contacts()
 RETURNS TABLE(organization_id bigint, organization_name text, organization_code text, auth_user_id uuid, display_name text, email text, designated_at timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'wfo', 'auth', 'pg_temp'
AS $function$
  select d.organization_id, o.organization_name, o.organization_code,
         d.auth_user_id, coalesce(nullif(btrim(e.preferred_name), ''), btrim(e.first_name || ' ' || e.last_name), 'Owner') as display_name, coalesce(e.work_email, au.email::text) as email, d.designated_at
  from admin.organization_owner_designation d
  join auth.users au on au.id = d.auth_user_id and au.deleted_at is null
  left join wfo.wfo_employee e on e.auth_user_id = d.auth_user_id and e.organization_id = d.organization_id
  join admin.organization o on o.organization_id = d.organization_id and o.status = true
  where d.status = true
    and admin.fn_is_confirmed_administrator()
  order by d.organization_id, display_name, d.auth_user_id;
$function$;

do $post$
begin
  if exists (select 1 from pg_proc p where p.pronamespace = 'admin'::regnamespace and p.proname in ('fn_create_descendant_organization','fn_provider_create_organization','fn_set_organization_status','fn_protect_organization_hierarchy',
       'fn_organization_status_impact','fn_preview_organization_deletion','fn_delete_organization_cascade','fn_root_organization_owner_contacts') and p.prosrc ~ 'app_user|fn_legacy_user_id_for|fn_caller_user_id')
     or pg_get_functiondef('admin.fn_set_organization_owner_designation(bigint,uuid,boolean)'::regprocedure) ~ 'app_user|fn_caller_user_id' then
    raise exception '20261007160000 post-condition failed: a rewritten organization function still references the legacy identity.';
  end if;
end $post$;
revoke all on function admin.fn_set_organization_owner_designation(bigint, uuid, boolean), admin.fn_root_organization_owner_contacts() from public, anon;
grant execute on function admin.fn_set_organization_owner_designation(bigint, uuid, boolean), admin.fn_root_organization_owner_contacts() to authenticated;
commit;
notify pgrst, 'reload schema';
