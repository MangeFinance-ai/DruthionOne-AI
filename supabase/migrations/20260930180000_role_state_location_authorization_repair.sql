-- Druthion One -- authorization repair: role creation, state/location creation, System
-- Administrator visibility hardening, and the missing Remove Access routine.
--
-- Root causes found by live inspection of ftvphmlllttgtpmmgzvp (schema: admin; see
-- src/lib/db.ts -- the platform moved off druthion_test and that file is the current map):
--
-- 1. ROLE CREATE FAILS FOR EVERYONE (including System Administrator).
--    admin.role's INSERT RLS policy is satisfied (admin.fn_can_create_role passes), but every
--    frontend create path asks PostgREST for the row back (`.insert(input).select().single()`,
--    i.e. INSERT ... RETURNING). Postgres requires a RETURNING row to also satisfy the table's
--    SELECT policy (documented behaviour: "if row security is enabled ... and the new row would
--    not be visible ... an error is raised"). role_select's USING clause is
--    admin.fn_can_view_role(role_id), which RE-QUERIES admin.role BY THE SAME PRIMARY KEY the
--    INSERT just generated. A statement's snapshot is fixed at statement start, so that
--    self-query cannot see the row its own INSERT is still producing -- EXISTS(...) is empty,
--    fn_can_view_role returns false, and Postgres reports "new row violates row-level security
--    policy for table role" even though the INSERT itself was fully authorized. Reproduced live:
--    the same INSERT succeeds with a plain RETURNING 1, and fails the instant it RETURNs role_id
--    (or any column requiring the row to be re-read). role_update/role_delete are unaffected --
--    the row they check already existed before the statement began.
--
--    Every sibling table with a working CREATE (organization, app_user, application, the mfin.*
--    master-data tables) instead passes the changed ROW'S OWN COLUMNS straight to its check
--    function (e.g. organization_select: admin.fn_can_access_organization(organization_id)) --
--    never a re-query keyed by the row's own primary key. That is the fix applied here: a new,
--    row-based twin of fn_can_view_role backs role_select, so the SELECT-on-RETURNING check
--    evaluates directly against the tuple Postgres already has in hand.
--
-- 2. STATE / COUNTRY / CITY CREATE, UPDATE, DELETE HAVE NO POLICY AT ALL.
--    admin.state, admin.country and admin.city each carry exactly one RLS policy -- a SELECT --
--    and RLS is enabled. With RLS enabled and no permissive policy for a command, Postgres
--    denies it by default. No actor, System Administrator included, can insert/update/delete any
--    of the three. That is the entire cause of "Unable to create state. Please try again."; it
--    is not a privilege-mapping or payload problem. admin.state also has no unique constraint on
--    (country_id, state_code), so a duplicate would currently insert silently rather than surface
--    the "state already exists" message the product needs.
--
-- 3. ORGANIZATION_LOCATION HAS ZERO POLICIES.
--    RLS is enabled, policy count is zero -- every command, including SELECT, is refused for
--    every non-owner. This is the "location creation failures" report; System Administrator's
--    CRUD coverage requirement names this table explicitly.
--
-- 4. admin.fn_remove_access DOES NOT EXIST.
--    RemoveAccessTab / access-operations.service.ts call it; there is no function by that name in
--    any schema, and admin.access_change_audit (its audit target) does not exist either. Access
--    Control -> Remove Access has been a guaranteed 404 for every actor. A designed, reviewed
--    version of both was already sitting in
--    supabase/migrations/20260910110000_access_change_audit_and_removal.sql, written against
--    app_audit.access_change_audit and never applied (its own header says so). That schema was
--    later split into admin/mfin/wfo and app_audit never became a real target; admin already
--    carries the sibling audit tables (impersonation_audit, password_admin_audit), so this
--    migration re-homes the same, already-reviewed design to admin and applies it, unchanged in
--    logic -- including the last-System-Administrator removal guard the task requires and the
--    live fn_assign_access already enforces on the assignment side.
--
-- 5. admin.privilege HAS NO FULL_ACCESS ROW.
--    Only CREATE/READ/UPDATE/DELETE exist. fn_create_role_and_assign and fn_save_role_grants
--    already whitelist 'FULL_ACCESS' as an acceptable privilege_code; granting it to a role is
--    currently impossible because the row it would reference does not exist. System
--    Administrator's own full CRUD does not depend on this row (fn_effective_interface_privileges
--    arm 3 grants Root full CRUD directly), but the privilege must still exist to be assignable to
--    other roles, per the task's explicit instruction to reuse it.
--
-- 6. A NON-ROOT MEMBER OF THE ROOT ORGANIZATION COULD SEE THE ADMIN ROLE.
--    fn_can_view_role's "global role visible via org enablement" arm checks only whether the
--    caller can access an organization the role is enabled for -- it does not exclude role_code
--    'ADMIN'. admin.organization_role has exactly one enablement row for role_id 1, for
--    organization_id 2 (Druthion Platform Operations). Any OTHER user who is ALSO a member of
--    organization 2 (a Platform Administrator on Druthion's own staff, for instance -- not a
--    System Administrator) and holds READ on ROLES would satisfy that arm and see "System
--    Administrator" in role pickers, in direct conflict with "must never see System
--    Administrator". Both fn_can_view_role and its new row-based twin now exclude role_code
--    'ADMIN' from that arm; only admin.fn_is_confirmed_administrator() (the existing, protected
--    ADMIN-anchor check) can satisfy visibility of that one row. This also protects
--    role_interface_privilege_select, which delegates to fn_can_view_role.
--
-- Everything else the task asks to verify was found ALREADY correctly enforced by the live
-- schema and is left untouched: user_role's insert/update/delete policies already exclude
-- role_code = 'ADMIN' for every non-Root actor; fn_assign_access already refuses to create a new
-- ADMIN anchor outside organization_id = admin.fn_provider_organization_id() (Druthion Platform
-- Operations) and already refuses non-Root callers entirely; fn_user_holds_admin_role already
-- requires the anchor to sit specifically in the parentless provider organization. No change is
-- made to any of that logic.
--
-- Schema: admin. Idempotent (CREATE OR REPLACE, DROP POLICY IF EXISTS + CREATE POLICY, CREATE
-- TABLE IF NOT EXISTS, guarded ALTER TABLE ADD CONSTRAINT / INSERT ... WHERE NOT EXISTS).
-- Transactional. Non-destructive: no table, column or existing row is dropped; no existing
-- policy or function is weakened -- role_select/role_interface_privilege_select becomes MORE
-- restrictive (excludes ADMIN from the org-enablement arm), never less.
-- Reversible: supabase/rollbacks/20260930180000_role_state_location_authorization_repair_rollback.sql

begin;

-- ============================================================================
-- PART 1 -- Role visibility: exclude ADMIN from org-enablement visibility, and give
-- role_select a RETURNING-safe, row-based check.
-- ============================================================================

create or replace function admin.fn_can_view_role(p_role_id bigint)
returns boolean
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
    SELECT
        p_role_id IS NOT NULL

        AND EXISTS (

            SELECT 1

            FROM admin.role r

            WHERE r.role_id = p_role_id
              AND r.status = true

              AND (

                  -- Platform Root sees everything.
                  admin.fn_is_confirmed_administrator()

                  OR

                  -- Global/system templates are visible only when they are enabled for an
                  -- organization the caller can access -- EXCEPT the protected System
                  -- Administrator role, which is never reachable through this arm. Only the
                  -- confirmed-administrator arm above may satisfy visibility of that row.
                  (
                      r.organization_id IS NULL
                      AND r.role_code <> 'ADMIN'

                      AND EXISTS (
                          SELECT 1

                          FROM admin.organization_role oro

                          WHERE oro.role_id = r.role_id
                            AND oro.status = true
                            AND admin.fn_can_access_organization(
                                oro.organization_id
                            )
                      )
                  )

                  OR

                  -- Organization-owned role.
                  (
                      r.organization_id IS NOT NULL
                      AND admin.fn_can_access_organization(
                          r.organization_id
                      )
                  )

              )
        );
$function$;

comment on function admin.fn_can_view_role(bigint) is
  'Row visibility for admin.role and (via fn_can_view_role_interface_privilege) admin.role_interface_privilege. role_code = ''ADMIN'' is reachable only through fn_is_confirmed_administrator(); org-enablement never grants visibility of it. Not RETURNING-safe for admin.role''s own INSERT -- see fn_can_view_role_row for that.';

-- Row-based twin: identical semantics, but takes the row's own columns instead of re-querying
-- admin.role by role_id. Used ONLY by role_select, so that INSERT ... RETURNING on admin.role
-- (what every `.insert(input).select()` frontend call issues) evaluates the SELECT-policy check
-- against the tuple already in hand rather than a same-statement self-query that cannot see it.
create or replace function admin.fn_can_view_role_row(
  p_role_id bigint,
  p_role_code text,
  p_organization_id bigint,
  p_status boolean
)
returns boolean
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select
    p_role_id is not null
    and p_status = true
    and (
      admin.fn_is_confirmed_administrator()

      or (
        p_organization_id is null
        and p_role_code <> 'ADMIN'
        and exists (
          select 1
          from admin.organization_role oro
          where oro.role_id = p_role_id
            and oro.status = true
            and admin.fn_can_access_organization(oro.organization_id)
        )
      )

      or (
        p_organization_id is not null
        and admin.fn_can_access_organization(p_organization_id)
      )
    );
$function$;

comment on function admin.fn_can_view_role_row(bigint, text, bigint, boolean) is
  'RETURNING-safe row-based equivalent of fn_can_view_role, for role_select only. Takes role_id/role_code/organization_id/status straight from the row being evaluated so INSERT ... RETURNING on admin.role never depends on a same-statement self-query.';

drop policy if exists role_select on admin.role;
create policy role_select on admin.role
for select
using (admin.fn_can_view_role_row(role_id, role_code, organization_id, status));

-- ============================================================================
-- PART 2 -- FULL_ACCESS privilege row. Referenced by fn_create_role_and_assign and
-- fn_save_role_grants as a valid privilege_code; the row itself is missing.
-- ============================================================================

insert into admin.privilege (privilege_code, privilege_name, privilege_description, status)
select 'FULL_ACCESS', 'Full Access', 'Grants CREATE, READ, UPDATE and DELETE together for the interface.', true
where not exists (select 1 from admin.privilege where privilege_code = 'FULL_ACCESS');

-- ============================================================================
-- PART 3 -- State / Country / City: write policies (currently none exist) and the
-- uniqueness constraint state creation needs to report duplicates correctly.
-- ============================================================================

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'admin.state'::regclass and conname = 'state_country_id_state_code_key'
  ) then
    alter table admin.state
      add constraint state_country_id_state_code_key unique (country_id, state_code);
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'admin.city'::regclass and conname = 'city_state_id_city_code_key'
  ) then
    alter table admin.city
      add constraint city_state_id_city_code_key unique (state_id, city_code);
  end if;
end $$;

-- STATES / COUNTRIES / CITIES are global reference data (no organization_id column), read by
-- Administration and MFIN alike. Any actor holding CREATE/UPDATE/DELETE on the matching
-- interface in ANY organization they hold a role in may write -- fn_has_any_interface_privilege
-- already carries that "any org" semantics and, for System Administrator, resolves true
-- automatically through fn_effective_interface_privileges' Platform Root arm with no grant row
-- required. This mirrors 20260930170000_org_admin_role_grant_gaps.sql's own diagnosis (apply
-- that migration alongside this one -- it grants Organization Admin the STATES/COUNTRIES/CITIES/
-- ROLES/LOCATIONS rows this policy layer checks for).

drop policy if exists state_insert on admin.state;
create policy state_insert on admin.state
for insert
with check (admin.fn_has_any_interface_privilege(array['STATES'], 'CREATE'));

drop policy if exists state_update on admin.state;
create policy state_update on admin.state
for update
using (admin.fn_has_any_interface_privilege(array['STATES'], 'UPDATE'))
with check (admin.fn_has_any_interface_privilege(array['STATES'], 'UPDATE'));

drop policy if exists state_delete on admin.state;
create policy state_delete on admin.state
for delete
using (admin.fn_has_any_interface_privilege(array['STATES'], 'DELETE'));

drop policy if exists country_insert on admin.country;
create policy country_insert on admin.country
for insert
with check (admin.fn_has_any_interface_privilege(array['COUNTRIES'], 'CREATE'));

drop policy if exists country_update on admin.country;
create policy country_update on admin.country
for update
using (admin.fn_has_any_interface_privilege(array['COUNTRIES'], 'UPDATE'))
with check (admin.fn_has_any_interface_privilege(array['COUNTRIES'], 'UPDATE'));

drop policy if exists country_delete on admin.country;
create policy country_delete on admin.country
for delete
using (admin.fn_has_any_interface_privilege(array['COUNTRIES'], 'DELETE'));

drop policy if exists city_insert on admin.city;
create policy city_insert on admin.city
for insert
with check (admin.fn_has_any_interface_privilege(array['CITIES'], 'CREATE'));

drop policy if exists city_update on admin.city;
create policy city_update on admin.city
for update
using (admin.fn_has_any_interface_privilege(array['CITIES'], 'UPDATE'))
with check (admin.fn_has_any_interface_privilege(array['CITIES'], 'UPDATE'));

drop policy if exists city_delete on admin.city;
create policy city_delete on admin.city
for delete
using (admin.fn_has_any_interface_privilege(array['CITIES'], 'DELETE'));

-- ============================================================================
-- PART 4 -- organization_location: zero policies today (every command refused). Org-scoped,
-- same shape as the already-working mfin.legal_entity policies (MFIN_ADM_LOCATION is the
-- interface this table's screen is registered under -- see LOCATION_DESCRIPTOR).
-- ============================================================================

drop policy if exists organization_location_select on admin.organization_location;
create policy organization_location_select on admin.organization_location
for select
using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_LOCATION'], 'READ'));

drop policy if exists organization_location_insert on admin.organization_location;
create policy organization_location_insert on admin.organization_location
for insert
with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_LOCATION'], 'CREATE'));

drop policy if exists organization_location_update on admin.organization_location;
create policy organization_location_update on admin.organization_location
for update
using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_LOCATION'], 'UPDATE'))
with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_LOCATION'], 'UPDATE'));

drop policy if exists organization_location_delete on admin.organization_location;
create policy organization_location_delete on admin.organization_location
for delete
using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_LOCATION'], 'DELETE'));

-- ============================================================================
-- PART 5 -- Remove Access: the audit table and function the frontend already calls, neither of
-- which exist. Re-homed from the reviewed-but-never-applied
-- 20260910110000_access_change_audit_and_removal.sql (app_audit -> admin; logic unchanged,
-- including the last-System-Administrator guard). fn_assign_access is NOT touched here: the live
-- version already differs from that file's (a later, ADMIN-anchor-aware rewrite) and already
-- works, so it is left exactly as deployed.
-- ============================================================================

create table if not exists admin.access_change_audit (
  access_change_audit_id bigint generated always as identity primary key,
  action text not null,
  actor_user_id bigint references admin.app_user (user_id) on delete set null,
  target_user_id bigint references admin.app_user (user_id) on delete set null,
  organization_id bigint not null references admin.organization (organization_id),
  role_id bigint references admin.role (role_id) on delete set null,
  previous_role_ids bigint[] not null default '{}',
  resulting_role_ids bigint[] not null default '{}',
  interface_ids bigint[] not null default '{}',
  rows_created int not null default 0,
  rows_reactivated int not null default 0,
  rows_deactivated int not null default 0,
  rows_unchanged int not null default 0,
  created_at timestamptz not null default now(),
  constraint access_change_audit_action_check check (action in ('ASSIGN', 'REMOVE'))
);

comment on table admin.access_change_audit is
  'Append-only record of role removal (and, once fn_assign_access adopts it, assignment). Written only by fn_remove_access; no direct client writes -- RLS on, no insert policy, so only the SECURITY DEFINER function (which bypasses RLS as owner) can write.';

create index if not exists idx_access_change_audit_target on admin.access_change_audit (target_user_id);
create index if not exists idx_access_change_audit_actor on admin.access_change_audit (actor_user_id);
create index if not exists idx_access_change_audit_org on admin.access_change_audit (organization_id);
create index if not exists idx_access_change_audit_created on admin.access_change_audit (created_at desc);

alter table admin.access_change_audit enable row level security;

drop policy if exists access_change_audit_select on admin.access_change_audit;
create policy access_change_audit_select on admin.access_change_audit
for select
to authenticated
using (
  admin.fn_can_access_organization(organization_id)
  and admin.fn_has_any_interface_privilege(
        array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'READ')
);

create or replace function admin.fn_remove_access(
  p_user_id bigint,
  p_organization_id bigint,
  p_role_id bigint
)
returns jsonb
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_caller_id bigint;
  v_previous_roles bigint[];
  v_resulting_roles bigint[];
  v_interface_ids bigint[];
  v_deactivated int := 0;
  v_audit_id bigint;
  v_is_admin_role boolean;
  v_remaining_admins int;
begin
  if p_user_id is null or p_organization_id is null or p_role_id is null then
    raise exception 'A user, an organization, and a role are all required.';
  end if;

  select user_id into v_caller_id
  from admin.app_user
  where auth_user_id = auth.uid() and status = true;
  if v_caller_id is null then
    raise exception 'No active app user found for the current session.';
  end if;

  -- Organization-scoped authority -- identical predicate to fn_assign_access.
  if not exists (
    select 1
    from admin.user_role ur
    join admin.fn_effective_interface_privileges(v_caller_id, ur.organization_id) fp on true
    join admin.application_interface ai on ai.interface_id = fp.interface_id
    where ur.user_id = v_caller_id and ur.organization_id = p_organization_id and ur.status = true
      and ai.interface_code in ('USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS')
  ) then
    raise exception 'You do not have permission to remove access in organization %.', p_organization_id
      using detail = jsonb_build_object('unauthorized_organization_id', p_organization_id)::text;
  end if;

  -- "Before" state, captured before anything is written.
  select coalesce(array_agg(distinct ur.role_id), '{}') into v_previous_roles
  from admin.user_role ur
  where ur.user_id = p_user_id and ur.organization_id = p_organization_id and ur.status = true;

  if not (p_role_id = any(v_previous_roles)) then
    raise exception 'That user holds no active assignment for this role in this organization.'
      using detail = jsonb_build_object('user_id', p_user_id, 'organization_id', p_organization_id, 'role_id', p_role_id)::text;
  end if;

  -- Lock-out guard: the final active System Administrator must not be removable. There is no
  -- in-app path back from removing the last one; refusing here is cheaper than the operator-only
  -- SQL recovery procedure in supabase/RUNBOOK.md.
  select (r.role_code = 'ADMIN') into v_is_admin_role
  from admin.role r where r.role_id = p_role_id;

  if v_is_admin_role then
    select count(distinct ur.user_id) into v_remaining_admins
    from admin.user_role ur
    join admin.app_user au on au.user_id = ur.user_id and au.status = true
    where ur.organization_id = p_organization_id and ur.role_id = p_role_id and ur.status = true
      and ur.user_id <> p_user_id;

    if v_remaining_admins = 0 then
      raise exception 'Refusing to remove the last System Administrator in organization % -- no one would be able to grant it back.', p_organization_id
        using detail = jsonb_build_object('organization_id', p_organization_id, 'role_id', p_role_id)::text;
    end if;
  end if;

  -- Which interfaces this removal affects -- recorded for the receipt and the audit row.
  select coalesce(array_agg(distinct ur.interface_id), '{}') into v_interface_ids
  from admin.user_role ur
  where ur.user_id = p_user_id and ur.organization_id = p_organization_id
    and ur.role_id = p_role_id and ur.status = true;

  -- The removal itself: every matching row, one statement, one transaction.
  update admin.user_role
  set status = false, updated_at = now()
  where user_id = p_user_id and organization_id = p_organization_id
    and role_id = p_role_id and status = true;
  get diagnostics v_deactivated = row_count;

  -- "After" state.
  select coalesce(array_agg(distinct ur.role_id), '{}') into v_resulting_roles
  from admin.user_role ur
  where ur.user_id = p_user_id and ur.organization_id = p_organization_id and ur.status = true;

  insert into admin.access_change_audit
    (action, actor_user_id, target_user_id, organization_id, role_id,
     previous_role_ids, resulting_role_ids, interface_ids, rows_deactivated)
  values
    ('REMOVE', v_caller_id, p_user_id, p_organization_id, p_role_id,
     v_previous_roles, v_resulting_roles, v_interface_ids, v_deactivated)
  returning access_change_audit_id into v_audit_id;

  return jsonb_build_object(
    'ok', true,
    'action', 'REMOVE',
    'audit_reference', v_audit_id,
    'user_id', p_user_id,
    'organization_id', p_organization_id,
    'role_id', p_role_id,
    'affected_table', 'user_role',
    'rows_deactivated', v_deactivated,
    'previous_role_ids', v_previous_roles,
    'resulting_role_ids', v_resulting_roles,
    'interface_ids', v_interface_ids,
    'completed_at', now()
  );
end;
$$;

revoke all on function admin.fn_remove_access(bigint, bigint, bigint) from public;
grant execute on function admin.fn_remove_access(bigint, bigint, bigint) to authenticated;

-- ============================================================================
-- PART 6 -- Defense in depth. These three views are owned by `postgres` (rolbypassrls = true)
-- and, by default, evaluate the underlying tables' RLS as the OWNER, not the querying role --
-- meaning a future `grant select ... to authenticated` on any of them would silently hand out
-- every organization's role assignments, ADMIN included, bypassing every policy above. Today
-- none of the three are granted to authenticated/anon (verified live), so this closes a latent
-- path rather than a live one. security_invoker makes them evaluate as the calling role instead,
-- so they inherit the exact same protection as the base tables regardless of future grants.
-- ============================================================================

alter view admin.v_organization_user_access set (security_invoker = true);
alter view admin.v_user_effective_access set (security_invoker = true);
alter view admin.v_organization_application_hierarchy set (security_invoker = true);

commit;

notify pgrst, 'reload schema';
