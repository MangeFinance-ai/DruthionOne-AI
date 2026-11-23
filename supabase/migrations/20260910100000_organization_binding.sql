-- Druthion One -- organization binding for app_user (items 2 and 3 of the remaining-changes list).
--
-- WHY THIS IS A BACKEND CHANGE, NOT A UI ONE
-- ------------------------------------------
-- The current app_user_insert policy is:
--     with check (fn_has_any_interface_privilege(array['APP_USERS'], 'CREATE'))
-- There is NO organization predicate in it. Cross-organization user creation is blocked only by
-- the form not offering another organization -- a direct PostgREST insert carrying a different
-- organization_id succeeds today. user_role_insert has the same shape: cross-organization role
-- assignment is enforced inside fn_assign_access, not at the table, so a direct insert into
-- admin.user_role bypasses that check entirely.
--
-- Removing the organization dropdown from the UI therefore changes nothing about security. This
-- migration is what actually closes it.
--
-- THREE MECHANISMS, EACH DOING SOMETHING THE OTHERS CANNOT
--   1. A column DEFAULT resolves the organization server-side when the client omits it.
--      A DEFAULT alone is NOT sufficient: it only fires on omission, so a client that sends an
--      explicit organization_id bypasses it silently.
--   2. A policy `with check` equality rejects an explicitly-supplied foreign organization_id.
--      This is the control. (1) is convenience so the client need not send the column at all.
--   3. A composite foreign key makes "a user_role in a different organization than its user"
--      structurally unrepresentable, rather than something a function has to remember to check.
--
-- Schema: admin. Idempotent. Reversible:
--   supabase/rollbacks/20260910100000_organization_binding_rollback.sql
--
-- NOT APPLIED to any live project by the assistant that wrote it. Apply only to the confirmed
-- admin environment, and read PART 2's preflight notice before you do.

begin;

-- ============================================================================
-- PART 1 -- Caller's organization, resolved server-side from the session.
--
-- Single-valued because of the one-user-one-organization decision: app_user.organization_id is
-- the user's one primary organization. If that decision is ever reversed this function must
-- become a set-returning fn_caller_organization_ids() and every caller revisited -- which is
-- exactly why the decision is worth making explicitly rather than by accident.
--
-- security definer + pinned search_path: an unpinned definer function is a privilege-escalation
-- primitive. stable, not volatile -- it may be used inside a policy predicate.
-- ============================================================================
create or replace function admin.fn_caller_organization_id()
returns bigint
language sql
stable
security definer
set search_path = admin, pg_temp
as $$
  select au.organization_id
  from admin.app_user au
  where au.auth_user_id = auth.uid() and au.status = true
  limit 1;
$$;

comment on function admin.fn_caller_organization_id() is
  'The signed-in app user''s primary organization, resolved from auth.uid(). Never accept an organization id from a request body -- derive it here.';

revoke all on function admin.fn_caller_organization_id() from public;
grant execute on function admin.fn_caller_organization_id() to authenticated;

-- ============================================================================
-- PART 2 -- One app_user, one organization -- enforced structurally.
--
-- ⚠️ PREFLIGHT -- READ BEFORE APPLYING.
-- The composite FK below FAILS if any user_role row points at an organization other than its
-- user's own. At the time this was written that was true: per supabase/RUNBOOK.md, one account
-- held all 38 user_role rows across BOTH organizations. Adopting one-user-one-organization means
-- those cross-organization assignments stop being valid data.
--
-- This migration deliberately does NOT delete them. It raises and rolls back, naming the rows,
-- so the cleanup is a decision someone makes with their eyes open rather than a side effect of
-- running a migration. Run this first to see what you are dealing with:
--
--   select ur.user_role_id, ur.user_id, au.email, au.organization_id as user_org,
--          ur.organization_id as assignment_org, ur.role_id
--   from admin.user_role ur
--   join admin.app_user au on au.user_id = ur.user_id
--   where ur.organization_id <> au.organization_id;
--
-- Then either move the user, or deactivate/delete the foreign-organization assignments, or
-- create the second account this model now requires -- and only then apply this migration.
-- ============================================================================
do $$
declare
  v_orphans int;
begin
  select count(*) into v_orphans
  from admin.user_role ur
  join admin.app_user au on au.user_id = ur.user_id
  where ur.organization_id <> au.organization_id;

  if v_orphans > 0 then
    raise exception
      'Cannot enforce one-user-one-organization: % user_role row(s) belong to an organization other than their user''s. Resolve them first -- see this migration''s PART 2 preflight query. Nothing was changed.',
      v_orphans;
  end if;
end $$;

-- FK target for the composite reference below. (user_id) is already the primary key, so this
-- unique is logically redundant on its own -- it exists solely so the pair can be referenced.
alter table admin.app_user
  drop constraint if exists uq_app_user_user_org;
alter table admin.app_user
  add constraint uq_app_user_user_org unique (user_id, organization_id);

-- Referencing the PAIR is the whole point: a plain user_id FK would still permit a row whose
-- organization_id names a different tenant. This makes that unrepresentable.
alter table admin.user_role
  drop constraint if exists fk_user_role_user_org;
alter table admin.user_role
  add constraint fk_user_role_user_org
  foreign key (user_id, organization_id)
  references admin.app_user (user_id, organization_id)
  on update cascade
  on delete cascade;

comment on constraint fk_user_role_user_org on admin.user_role is
  'One user belongs to one organization: an assignment can never name an organization other than its user''s own. ON UPDATE CASCADE so moving a user between organizations carries their assignments with them.';

-- ============================================================================
-- PART 3 -- Organization is resolved from the session, never from the request.
-- ============================================================================
alter table admin.app_user
  alter column organization_id set default admin.fn_caller_organization_id();

comment on column admin.app_user.organization_id is
  'The user''s one primary organization. Defaults to the creating administrator''s organization; app_user_insert additionally rejects any explicitly-supplied foreign value. The client should omit this column entirely.';

-- INSERT: unchanged privilege check, PLUS the organization must be the caller's own.
-- Written as `is not distinct from` so a null (no active app_user for this session) fails
-- closed rather than comparing null = null and yielding null, which a policy treats as false
-- anyway -- explicit is better than relying on that.
drop policy if exists app_user_insert on admin.app_user;
create policy app_user_insert on admin.app_user for insert to authenticated
with check (
  admin.fn_has_any_interface_privilege(array['APP_USERS'], 'CREATE')
  and organization_id is not distinct from admin.fn_caller_organization_id()
);

-- UPDATE: the USING clause decides which rows may be touched (only ones in the caller's own
-- organization); the WITH CHECK clause decides what they may become (the organization cannot be
-- rewritten to another tenant). Both are needed -- USING alone would let an administrator move
-- one of their own users into somebody else's organization.
drop policy if exists app_user_update on admin.app_user;
create policy app_user_update on admin.app_user for update to authenticated
using (
  admin.fn_has_any_interface_privilege(array['APP_USERS'], 'UPDATE')
  and organization_id is not distinct from admin.fn_caller_organization_id()
)
with check (
  admin.fn_has_any_interface_privilege(array['APP_USERS'], 'UPDATE')
  and organization_id is not distinct from admin.fn_caller_organization_id()
);

drop policy if exists app_user_delete on admin.app_user;
create policy app_user_delete on admin.app_user for delete to authenticated
using (
  admin.fn_has_any_interface_privilege(array['APP_USERS'], 'DELETE')
  and organization_id is not distinct from admin.fn_caller_organization_id()
);

-- user_role write policies get the same organization predicate. The composite FK in PART 2
-- already makes a foreign-organization row impossible, but that FK reports a constraint
-- violation; this reports "no rows" the way every other denial in this schema does, and keeps
-- the rule stated where a reader looks for it.
drop policy if exists user_role_insert on admin.user_role;
create policy user_role_insert on admin.user_role for insert to authenticated
with check (
  admin.fn_has_any_interface_privilege(array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'CREATE')
  and organization_id is not distinct from admin.fn_caller_organization_id()
);

drop policy if exists user_role_update on admin.user_role;
create policy user_role_update on admin.user_role for update to authenticated
using (
  admin.fn_has_any_interface_privilege(array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'UPDATE')
  and organization_id is not distinct from admin.fn_caller_organization_id()
)
with check (
  admin.fn_has_any_interface_privilege(array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'UPDATE')
  and organization_id is not distinct from admin.fn_caller_organization_id()
);

drop policy if exists user_role_delete on admin.user_role;
create policy user_role_delete on admin.user_role for delete to authenticated
using (
  admin.fn_has_any_interface_privilege(array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'DELETE')
  and organization_id is not distinct from admin.fn_caller_organization_id()
);

commit;

notify pgrst, 'reload schema';
