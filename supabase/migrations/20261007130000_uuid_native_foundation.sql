-- Druthion One -- STAGE 4a of the admin.app_user decommissioning: the UUID-native FOUNDATION (docs/APP-USER-DECOMMISSION-PLAN.md).
--
-- WHAT CHANGES (additive or in-place; nothing is dropped here -- the legacy helpers and numeric columns go in the later cleanup migrations):
--   1. Auth-only session predicates: admin.fn_session_account_usable() (replaces fn_is_active_app_user / mfin.fn_mfin_is_active_app_user in policies);
--      admin.fn_auth_user_is_active(uuid) and admin.fn_user_holds_admin_role(uuid) KEEP their names and callers but no longer read app_user.
--      UUID overloads of the membership / role-assignment validity predicates; admin.fn_display_name_for(uuid, bigint) (employee name, never app_user).
--   2. user_role / user_organization / user_context no longer REQUIRE the legacy numeric user_id (nullable; every writer in this cutover writes only auth_user_id);
--      user_context's primary key becomes auth_user_id; "one active primary membership" is enforced by auth_user_id; the identity-pair trigger and the
--      app_user-based primary-organization consistency trigger are dropped (their invariants are the NOT NULL + foreign keys + unique indexes of Stage 1).
--   3. The 27 RLS policies that tested app_user / fn_caller_user_id now test auth.uid() and auth_user_id.
--   4. The 16 actor-stamping / guard trigger functions write the UUID twin columns (created_by_auth_user_id, ...) from auth.uid().
--   5. The two access views are rebuilt on auth_user_id and the employee record.
-- Reversible: supabase/rollbacks/20261007130000_uuid_native_foundation_rollback.sql (restores every replaced body and policy exactly).
begin;

do $preflight$
begin
  if to_regprocedure('admin.fn_auth_account_usable(uuid)') is null or to_regprocedure('admin.fn_global_admin_principal(uuid)') is null then
    raise exception '20261007130000 requires migration 20261007120000. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee_document' and column_name = 'submitted_by_auth_user_id') then
    raise exception '20261007130000 requires the UUID twin columns of migration 20261007100000. Nothing was changed.';
  end if;
end $preflight$;

-- ═══ 1. predicates ═══
create or replace function admin.fn_session_account_usable()
returns boolean language sql stable security definer set search_path = admin, auth, pg_temp as $$ select admin.fn_auth_account_usable(auth.uid()) $$;
revoke all on function admin.fn_session_account_usable() from public, anon;
grant execute on function admin.fn_session_account_usable() to authenticated;

create or replace function admin.fn_auth_user_is_active(p_auth_user_id uuid)
returns boolean language sql stable security definer set search_path = admin, auth, pg_temp as $$ select admin.fn_auth_account_usable(p_auth_user_id) $$;

create or replace function admin.fn_user_holds_admin_role(p_auth_user_id uuid)
returns boolean language sql stable security definer set search_path = admin, auth, pg_temp as $$ select admin.fn_global_admin_principal(p_auth_user_id) $$;

-- The display name an Auth identity goes by: the employee record of the given organization, else any employee record, else the global administrator's platform name.
create or replace function admin.fn_display_name_for(p_auth_user_id uuid, p_organization_id bigint default null)
returns text language sql stable security definer set search_path = admin, wfo, auth, pg_temp as $$
  select coalesce(
    (select coalesce(nullif(btrim(e.preferred_name), ''), btrim(e.first_name || ' ' || e.last_name))
       from wfo.wfo_employee e where e.auth_user_id = p_auth_user_id
       order by (e.organization_id is not distinct from p_organization_id) desc, e.created_at limit 1),
    case when admin.fn_global_admin_principal(p_auth_user_id) then 'System Administrator' end)
$$;
revoke all on function admin.fn_display_name_for(uuid, bigint) from public, anon, authenticated;

create or replace function admin.fn_is_valid_user_organization(p_auth_user_id uuid, p_organization_id bigint)
returns boolean language sql stable security definer set search_path = admin, auth, pg_temp as $$
  select p_auth_user_id is not null and p_organization_id is not null
     and admin.fn_auth_account_usable(p_auth_user_id)
     and exists (select 1 from admin.organization o where o.organization_id = p_organization_id and o.status = true)
$$;
revoke all on function admin.fn_is_valid_user_organization(uuid, bigint) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION admin.fn_is_valid_user_role_assignment(p_auth_user_id uuid, p_role_id bigint, p_organization_id bigint, p_application_id bigint, p_module_id bigint, p_interface_id bigint)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$

    SELECT
        p_auth_user_id    IS NOT NULL
        AND p_role_id         IS NOT NULL
        AND p_organization_id IS NOT NULL
        AND p_application_id  IS NOT NULL
        AND p_module_id       IS NOT NULL
        AND p_interface_id    IS NOT NULL

        -- -------------------------------------------------------------
        -- User must be active.
        -- -------------------------------------------------------------

        AND admin.fn_auth_account_usable(p_auth_user_id)

        -- -------------------------------------------------------------
        -- Role must be active.
        -- -------------------------------------------------------------

        AND EXISTS (
            SELECT 1
            FROM admin.role r
            WHERE r.role_id = p_role_id
              AND r.status = true
        )

        -- -------------------------------------------------------------
        -- Interface must actually belong to supplied
        -- application + module.
        -- -------------------------------------------------------------

        AND EXISTS (
            SELECT 1

            FROM admin.application_interface ai

            JOIN admin.application_module am
              ON am.module_id = ai.module_id
             AND am.application_id = ai.application_id
             AND am.status = true

            JOIN admin.application a
              ON a.application_id = ai.application_id
             AND a.status = true

            WHERE ai.interface_id = p_interface_id
              AND ai.module_id = p_module_id
              AND ai.application_id = p_application_id
              AND ai.status = true
        )

        AND (

            -- =========================================================
            -- GLOBAL ADMIN ANCHOR EXCEPTION
            --
            -- ADMIN is represented by one physical user_role row.
            -- It must be anchored to DRUTHION_PLATFORM.
            --
            -- ⚠️ AND, AS OF 20260926160000, TO THE ROOT APPLICATION.
            --    The two conditions at the end of this branch are the only
            --    change this migration makes to the function. Without them
            --    the anchor says nothing about which application or
            --    interface the row names, so
            --        Platform Root / DRUTHION_PLATFORM / MFIN / MFIN_* / ADMIN
            --    is a VALID assignment, and arm 1 of
            --    fn_effective_interface_privileges would then make that MFIN
            --    privilege effective. Found in security review.
            -- =========================================================

            (
                EXISTS (
                    SELECT 1
                    FROM admin.role r
                    WHERE r.role_id = p_role_id
                      AND r.role_code = 'ADMIN'
                      AND r.organization_id IS NULL
                      AND r.status = true
                )

                AND EXISTS (
                    SELECT 1
                    FROM admin.organization o
                    WHERE o.organization_id = p_organization_id
                      AND o.organization_id = admin.fn_provider_organization_id()
                      AND o.parent_organization_id IS NULL
                      AND o.status = true
                )

                -- ⚠️ ADDED BY 20260926160000 -- the application must be ROOT.
                AND EXISTS (
                    SELECT 1
                    FROM admin.application a
                    WHERE a.application_id = p_application_id
                      AND a.application_code = 'ROOT'
                      AND a.status = true
                )

                -- ⚠️ ADDED BY 20260926160000 -- and the interface must belong to it.
                --    Checked independently of p_application_id rather than trusting the
                --    pair: the shape check above already ties interface to application,
                --    but this branch is the security boundary and should not depend on
                --    a predicate several conditions away staying true.
                AND EXISTS (
                    SELECT 1
                    FROM admin.application_interface ai
                    JOIN admin.application a
                      ON a.application_id = ai.application_id
                     AND a.application_code = 'ROOT'
                     AND a.status = true
                    WHERE ai.interface_id = p_interface_id
                      AND ai.status = true
                )
            )

            OR

            -- =========================================================
            -- ORDINARY ORGANIZATION-SCOPED ASSIGNMENT
            --
            -- ⚠️ NOT TOUCHED BY 20260926160000. Every condition below is the
            --    live text, verbatim. Note that the user_organization
            --    membership check lives HERE, inside this branch -- it is not
            --    a shared precondition, so the ADMIN anchor above does not
            --    require membership. An earlier draft of this migration
            --    hoisted it and would have changed live behaviour.
            -- =========================================================

            (

                -- User must explicitly belong to organization.
                EXISTS (
                    SELECT 1
                    FROM admin.user_organization uo
                    WHERE uo.auth_user_id = p_auth_user_id
                      AND uo.organization_id = p_organization_id
                      AND uo.status = true
                )

                -- Role must be enabled for organization.
                AND EXISTS (
                    SELECT 1
                    FROM admin.organization_role oro
                    WHERE oro.organization_id = p_organization_id
                      AND oro.role_id = p_role_id
                      AND oro.status = true
                )

                -- Application must be provisioned.
                AND EXISTS (
                    SELECT 1
                    FROM admin.organization_application oa
                    WHERE oa.organization_id = p_organization_id
                      AND oa.application_id = p_application_id
                      AND oa.status = true
                )

                -- Role must be authorized for application.
                AND EXISTS (
                    SELECT 1
                    FROM admin.role_application ra
                    WHERE ra.role_id = p_role_id
                      AND ra.application_id = p_application_id
                      AND ra.status = true
                )

                -- Role must actually contain this interface.
                AND EXISTS (
                    SELECT 1
                    FROM admin.role_interface_privilege rip
                    WHERE rip.role_id = p_role_id
                      AND rip.interface_id = p_interface_id
                      AND rip.status = true
                      AND rip.effect = 'ALLOW'
                )

                -- Ordinary org assignments may NEVER use ADMIN.
                AND NOT EXISTS (
                    SELECT 1
                    FROM admin.role r
                    WHERE r.role_id = p_role_id
                      AND r.role_code = 'ADMIN'
                )
            )
        );

$function$;
revoke all on function admin.fn_is_valid_user_role_assignment(uuid, bigint, bigint, bigint, bigint, bigint) from public, anon, authenticated;

-- ═══ 2. structure: UUID-only writers ═══
alter table admin.user_context drop constraint user_context_pkey;
alter table admin.user_context add constraint user_context_pkey primary key using index user_context_auth_user_id_key;
alter table admin.user_role         alter column user_id drop not null;
alter table admin.user_organization alter column user_id drop not null;
alter table admin.user_context      alter column user_id drop not null;
create unique index if not exists uq_user_organization_active_primary_auth on admin.user_organization (auth_user_id) where status = true and is_primary = true;
drop trigger if exists trg_assert_identity_pair on admin.user_role;
drop trigger if exists trg_assert_identity_pair on admin.user_organization;
drop trigger if exists trg_assert_identity_pair on admin.user_context;
drop trigger if exists trg_validate_user_organization_primary on admin.user_organization;

CREATE OR REPLACE FUNCTION admin.fn_validate_user_role_assignment()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
BEGIN

    IF NEW.status = true
       AND NOT admin.fn_is_valid_user_role_assignment(
           NEW.auth_user_id,
           NEW.role_id,
           NEW.organization_id,
           NEW.application_id,
           NEW.module_id,
           NEW.interface_id
       )
    THEN

        RAISE EXCEPTION
            'Invalid user role assignment.'
        USING DETAIL =
            jsonb_build_object(
                'auth_user_id', NEW.auth_user_id,
                'role_id', NEW.role_id,
                'organization_id', NEW.organization_id,
                'application_id', NEW.application_id,
                'module_id', NEW.module_id,
                'interface_id', NEW.interface_id
            )::text;

    END IF;

    RETURN NEW;

END;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_protect_user_organization()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$

BEGIN

    -- ---------------------------------------------------------------
    -- Active memberships require active user + active organization.
    -- ---------------------------------------------------------------

    IF NEW.status = true
       AND NOT admin.fn_is_valid_user_organization(
           NEW.auth_user_id,
           NEW.organization_id
       )
    THEN
        RAISE EXCEPTION
            'Cannot create an active membership for user % and organization %.',
            NEW.auth_user_id,
            NEW.organization_id;
    END IF;


    -- ---------------------------------------------------------------
    -- Customer administrators cannot move a membership between
    -- users or organizations.
    --
    -- Delete/deactivate old membership + create another explicitly.
    -- ---------------------------------------------------------------

    IF TG_OP = 'UPDATE'
       AND (
           NEW.auth_user_id IS DISTINCT FROM OLD.auth_user_id
           OR NEW.organization_id IS DISTINCT FROM OLD.organization_id
       )
       AND NOT admin.fn_is_confirmed_administrator()
    THEN
        RAISE EXCEPTION
            'Only a Platform Administrator may change membership ownership.';
    END IF;


    -- ---------------------------------------------------------------
    -- Audit fields
    -- ---------------------------------------------------------------

    IF TG_OP = 'INSERT' THEN

        IF NEW.assigned_by IS NULL THEN
            NEW.assigned_by := auth.uid();
        END IF;

        IF NEW.created_by IS NULL THEN
            NEW.created_by := auth.uid();
        END IF;

    ELSE

        NEW.updated_by := auth.uid();
        NEW.updated_at := now();

    END IF;


    RETURN NEW;

END;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_cleanup_membership_access()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$

DECLARE
    v_auth_user_id uuid;
    v_organization_id bigint;
BEGIN

    IF TG_OP = 'DELETE' THEN

        v_auth_user_id := OLD.auth_user_id;
        v_organization_id := OLD.organization_id;

    ELSE

        v_auth_user_id := NEW.auth_user_id;
        v_organization_id := NEW.organization_id;

    END IF;


    IF TG_OP = 'DELETE'
       OR (
           OLD.status = true
           AND NEW.status = false
       )
    THEN

        DELETE FROM admin.user_role ur
        WHERE ur.auth_user_id = v_auth_user_id
          AND ur.organization_id = v_organization_id;

    END IF;


    RETURN CASE
        WHEN TG_OP = 'DELETE' THEN OLD
        ELSE NEW
    END;

END;
$function$;

drop trigger if exists trg_validate_user_role_assignment on admin.user_role;
create trigger trg_validate_user_role_assignment before insert or update of auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status
  on admin.user_role for each row execute function admin.fn_validate_user_role_assignment();

-- ═══ 3. actor-stamping and guard trigger functions on the UUID twins ═══
CREATE OR REPLACE FUNCTION wfo.fn_wfo_department_stamp_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_user_id uuid;
begin
  v_user_id := auth.uid();

  if tg_op = 'INSERT' then
    new.created_by_auth_user_id := v_user_id;
    new.created_at := now();
  else
    if new.department_id is distinct from old.department_id then
      raise exception 'wfo_department.department_id is immutable.' using errcode = '23514';
    end if;
    if new.organization_id is distinct from old.organization_id then
      raise exception 'wfo_department.organization_id is immutable: a department cannot move between organizations.'
        using errcode = '23514';
    end if;
    new.created_by_auth_user_id := old.created_by_auth_user_id;
    new.created_at := old.created_at;
  end if;

  new.updated_by_auth_user_id := v_user_id;
  new.updated_at := now();
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_employee_certification_stamp_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
begin
  if tg_op = 'INSERT' then
    new.created_by_auth_user_id := auth.uid();
    new.updated_by_auth_user_id := auth.uid();
  else
    new.updated_by_auth_user_id := auth.uid();
    new.created_by_auth_user_id := old.created_by_auth_user_id;
  end if;
  new.updated_at := now();
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_employee_document_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare v_client boolean := current_user in ('authenticated', 'anon');
begin
  if tg_op = 'DELETE' then
    if old.document_type_id is not null and old.review_status <> 'SUBMITTED' then
      raise exception 'Reviewed evidence is never deleted; it is superseded by a new version.' using errcode = '42501';
    end if;
    return old;
  end if;

  if tg_op = 'INSERT' then
    if new.document_type_id is null then return new; end if;  -- resume row: legacy behaviour
    if v_client and (new.reviewed_by_auth_user_id is not null or new.reviewed_at is not null or new.rejection_reason is not null
                     or coalesce(new.review_status, 'SUBMITTED') <> 'SUBMITTED') then
      raise exception 'New evidence must start as SUBMITTED.' using errcode = '42501';
    end if;
    new.review_status := 'SUBMITTED';
    new.reviewed_by_auth_user_id := null; new.reviewed_at := null; new.rejection_reason := null;
    new.submitted_by_auth_user_id := auth.uid();
    new.version_number := wfo.fn_wfo_next_evidence_version(new.organization_id, new.employee_id, new.document_type_id);
    if not wfo.fn_wfo_storage_object_exists('employee-documents', new.storage_path) then
      raise exception 'Upload the file before registering its evidence row.' using errcode = '23503';
    end if;
    return new;
  end if;

  -- UPDATE. Identity of the row never changes, for either kind (closes the legacy self_update gap
  -- whose WITH CHECK does not re-assert own-row ownership).
  if (new.employee_id, new.organization_id, new.document_type, new.document_type_id)
     is distinct from (old.employee_id, old.organization_id, old.document_type, old.document_type_id) then
    raise exception 'Document owner and type are immutable.' using errcode = '42501';
  end if;
  if new.document_type_id is null then return new; end if;  -- resume row: file may be replaced in place

  if (new.storage_path, new.file_name, new.mime_type, new.file_size, new.version_number, new.issuing_country_code,
      new.expires_on, new.submitted_by_auth_user_id, new.uploaded_at)
     is distinct from
     (old.storage_path, old.file_name, old.mime_type, old.file_size, old.version_number, old.issuing_country_code,
      old.expires_on, old.submitted_by_auth_user_id, old.uploaded_at) then
    raise exception 'Evidence content is immutable; submit a new version instead.' using errcode = '42501';
  end if;
  if v_client and (new.review_status, new.reviewed_by_auth_user_id, new.reviewed_at, new.rejection_reason)
        is distinct from (old.review_status, old.reviewed_by_auth_user_id, old.reviewed_at, old.rejection_reason) then
    raise exception 'Review fields change only through wfo.fn_review_employee_document.' using errcode = '42501';
  end if;
  return new;
end $function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_employee_document_stamp_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
begin
  if tg_op = 'INSERT' then
    new.created_by_auth_user_id := auth.uid();
    new.updated_by_auth_user_id := auth.uid();
  else
    new.updated_by_auth_user_id := auth.uid();
    new.created_by_auth_user_id := old.created_by_auth_user_id;
  end if;
  new.updated_at := now();
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_employee_job_history_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_user_id uuid := auth.uid();
begin
  if tg_op = 'INSERT' then
    new.created_by_auth_user_id := v_user_id;
    new.created_at := now();
  else
    if new.employee_job_history_id is distinct from old.employee_job_history_id
       or new.employee_id is distinct from old.employee_id
       or new.organization_id is distinct from old.organization_id then
      raise exception 'wfo_employee_job_history: the row id, employee and organization are immutable.'
        using errcode = '23514';
    end if;
    new.created_by_auth_user_id := old.created_by_auth_user_id;
    new.created_at := old.created_at;
  end if;
  new.updated_by_auth_user_id := v_user_id;
  new.updated_at := now();

  -- Checked here, not only by the CHECK constraint: constraints run AFTER this trigger, and
  -- daterange() below would otherwise fail with a less useful message.
  if new.effective_to is not null and new.effective_to < new.effective_from then
    raise exception 'wfo_employee_job_history_period: effective_to (%) is before effective_from (%).',
      new.effective_to, new.effective_from using errcode = '23514';
  end if;

  -- Serialize every period change for this employee, then refuse any overlap.
  perform pg_advisory_xact_lock(hashtextextended('wfo.wfo_employee_job_history:' || new.employee_id::text, 0));
  if exists (
    select 1 from wfo.wfo_employee_job_history h
    where h.employee_id = new.employee_id
      and h.employee_job_history_id <> new.employee_job_history_id
      and daterange(h.effective_from, h.effective_to, '[]') && daterange(new.effective_from, new.effective_to, '[]')
  ) then
    raise exception 'Job history for employee % would overlap an existing period (% .. %).',
      new.employee_id, new.effective_from, coalesce(new.effective_to::text, 'open')
      using errcode = '23P01';
  end if;
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_employee_manager_history_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_user_id uuid := auth.uid();
begin
  if tg_op = 'INSERT' then
    new.created_by_auth_user_id := v_user_id;
    new.created_at := now();
  else
    if new.employee_manager_history_id is distinct from old.employee_manager_history_id
       or new.employee_id is distinct from old.employee_id
       or new.organization_id is distinct from old.organization_id then
      raise exception 'wfo_employee_manager_history: the row id, employee and organization are immutable.'
        using errcode = '23514';
    end if;
    new.created_by_auth_user_id := old.created_by_auth_user_id;
    new.created_at := old.created_at;
  end if;
  new.updated_by_auth_user_id := v_user_id;
  new.updated_at := now();

  -- Checked here, not only by the CHECK constraint: constraints run AFTER this trigger, and
  -- daterange() below would otherwise fail with a less useful message.
  if new.effective_to is not null and new.effective_to < new.effective_from then
    raise exception 'wfo_employee_manager_history_period: effective_to (%) is before effective_from (%).',
      new.effective_to, new.effective_from using errcode = '23514';
  end if;

  -- Serialize every period change for this employee, then refuse any overlap.
  perform pg_advisory_xact_lock(hashtextextended('wfo.wfo_employee_manager_history:' || new.employee_id::text, 0));
  if exists (
    select 1 from wfo.wfo_employee_manager_history h
    where h.employee_id = new.employee_id
      and h.employee_manager_history_id <> new.employee_manager_history_id
      and daterange(h.effective_from, h.effective_to, '[]') && daterange(new.effective_from, new.effective_to, '[]')
  ) then
    raise exception 'Manager history for employee % would overlap an existing period (% .. %).',
      new.employee_id, new.effective_from, coalesce(new.effective_to::text, 'open')
      using errcode = '23P01';
  end if;
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_employee_personal_stamp_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_user_id uuid := auth.uid();
  v_col     text;
begin
  if tg_op = 'INSERT' then
    new.created_by_auth_user_id := v_user_id;
    new.created_at := now();
  else
    if new.organization_id is distinct from old.organization_id then
      raise exception '%.organization_id is immutable.', tg_table_name using errcode = '23514';
    end if;
    foreach v_col in array coalesce(tg_argv, '{}'::text[]) loop
      if (to_jsonb(new) ->> v_col) is distinct from (to_jsonb(old) ->> v_col) then
        raise exception '%.% is immutable.', tg_table_name, v_col using errcode = '23514';
      end if;
    end loop;
    new.created_by_auth_user_id := old.created_by_auth_user_id;
    new.created_at := old.created_at;
  end if;
  new.updated_by_auth_user_id := v_user_id;
  new.updated_at := now();
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_employee_project_stamp_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_user_id uuid := auth.uid();
begin
  if tg_op = 'INSERT' then
    new.created_by_auth_user_id := v_user_id;
    new.created_at := now();
  else
    if new.employee_project_id is distinct from old.employee_project_id
       or new.organization_id is distinct from old.organization_id
       or new.employee_id is distinct from old.employee_id
       or new.project_id is distinct from old.project_id then
      raise exception 'wfo_employee_project: the row id, organization, employee and project are immutable.' using errcode = '23514';
    end if;
    new.created_by_auth_user_id := old.created_by_auth_user_id;
    new.created_at := old.created_at;
  end if;
  new.updated_by_auth_user_id := v_user_id;
  new.updated_at := now();
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_employee_stamp_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_user_id uuid;
begin
  -- The platform's canonical caller resolver -- not a re-implementation of it.
  -- could diverge from what every policy in this file already trusts.
  v_user_id := auth.uid();

  if tg_op = 'INSERT' then
    new.created_by_auth_user_id := v_user_id;
    new.created_at := now();
  else
    if new.employee_id is distinct from old.employee_id then
      raise exception 'wfo_employee.employee_id is immutable.' using errcode = '23514';
    end if;
    if new.organization_id is distinct from old.organization_id then
      raise exception 'wfo_employee.organization_id is immutable: an employee record cannot move between organizations.'
        using errcode = '23514';
    end if;
    new.created_by_auth_user_id := old.created_by_auth_user_id;
    new.created_at := old.created_at;
  end if;

  new.updated_by_auth_user_id := v_user_id;
  new.updated_at := now();
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_job_stamp_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_user_id uuid;
begin
  v_user_id := auth.uid();

  if tg_op = 'INSERT' then
    new.created_by_auth_user_id := v_user_id;
    new.created_at := now();
  else
    if new.job_id is distinct from old.job_id then
      raise exception 'wfo_job.job_id is immutable.' using errcode = '23514';
    end if;
    if new.organization_id is distinct from old.organization_id then
      raise exception 'wfo_job.organization_id is immutable: a job cannot move between organizations.'
        using errcode = '23514';
    end if;
    new.created_by_auth_user_id := old.created_by_auth_user_id;
    new.created_at := old.created_at;
  end if;

  new.updated_by_auth_user_id := v_user_id;
  new.updated_at := now();
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_operations_stamp_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_user_id uuid := auth.uid();
  v_col     text;
begin
  if tg_op = 'INSERT' then
    new.created_by_auth_user_id := v_user_id;
    new.created_at := now();
  else
    if new.organization_id is distinct from old.organization_id then
      raise exception '%.organization_id is immutable.', tg_table_name using errcode = '23514';
    end if;
    foreach v_col in array tg_argv loop
      if (to_jsonb(new) ->> v_col) is distinct from (to_jsonb(old) ->> v_col) then
        raise exception '%.% is immutable.', tg_table_name, v_col using errcode = '23514';
      end if;
    end loop;
    new.created_by_auth_user_id := old.created_by_auth_user_id;
    new.created_at := old.created_at;
  end if;
  new.updated_by_auth_user_id := v_user_id;
  new.updated_at := now();
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_skill_stamp_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_user_id uuid := auth.uid();
  v_col     text;
begin
  if tg_op = 'INSERT' then
    new.created_by_auth_user_id := v_user_id;
    new.created_at := now();
  else
    if new.organization_id is distinct from old.organization_id then
      raise exception '%.organization_id is immutable.', tg_table_name using errcode = '23514';
    end if;
    foreach v_col in array tg_argv loop
      if (to_jsonb(new) ->> v_col) is distinct from (to_jsonb(old) ->> v_col) then
        raise exception '%.% is immutable.', tg_table_name, v_col using errcode = '23514';
      end if;
    end loop;
    new.created_by_auth_user_id := old.created_by_auth_user_id;
    new.created_at := old.created_at;
  end if;
  new.updated_by_auth_user_id := v_user_id;
  new.updated_at := now();
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_timesheet_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
begin
  if tg_op = 'INSERT' then
    if new.status <> 'draft' then raise exception 'Timesheets are created as draft.' using errcode = '23514'; end if;
    new.total_hours := 0; new.revision_number := 1;
    new.submitted_at := null; new.submitted_by_auth_user_id := null; new.decided_at := null; new.decided_by_auth_user_id := null; new.rejection_reason := null;
    return new;
  end if;
  if new.week_start is distinct from old.week_start then raise exception 'wfo_timesheet.week_start is immutable.' using errcode = '23514'; end if;

  -- The weekly total is never client-supplied. Frozen rows keep theirs (legacy rows may carry hours without entries).
  if old.status in ('submitted','approved') then new.total_hours := old.total_hours;
  else select coalesce(sum(hours), 0) into new.total_hours from wfo.wfo_timesheet_entry where timesheet_id = new.timesheet_id;
  end if;

  if new.status = old.status then
    if old.status in ('submitted','approved') then
      if new.note is distinct from old.note or new.submitted_at is distinct from old.submitted_at or new.submitted_by_auth_user_id is distinct from old.submitted_by_auth_user_id
         or new.decided_at is distinct from old.decided_at or new.decided_by_auth_user_id is distinct from old.decided_by_auth_user_id
         or new.rejection_reason is distinct from old.rejection_reason or new.revision_number is distinct from old.revision_number then
        raise exception 'A % timesheet is locked.', old.status using errcode = '55000';
      end if;
    else  -- draft / rejected: only the note and the computed total may move
      new.submitted_at := old.submitted_at; new.submitted_by_auth_user_id := old.submitted_by_auth_user_id; new.decided_at := old.decided_at;
      new.decided_by_auth_user_id := old.decided_by_auth_user_id; new.rejection_reason := old.rejection_reason; new.revision_number := old.revision_number;
    end if;
    return new;
  end if;

  if (old.status, new.status) not in (('draft','submitted'), ('submitted','approved'), ('submitted','rejected'), ('rejected','draft')) then
    raise exception 'Invalid timesheet status change % -> %.', old.status, new.status using errcode = '23514';
  end if;
  new.revision_number := old.revision_number; new.submitted_at := old.submitted_at; new.submitted_by_auth_user_id := old.submitted_by_auth_user_id;
  new.decided_at := old.decided_at; new.decided_by_auth_user_id := old.decided_by_auth_user_id;
  if new.status = 'submitted' then
    if not exists (select 1 from wfo.wfo_timesheet_entry where timesheet_id = new.timesheet_id) then
      raise exception 'An empty timesheet cannot be submitted.' using errcode = '23514';
    end if;
    new.submitted_at := now(); new.submitted_by_auth_user_id := auth.uid();
    new.decided_at := null; new.decided_by_auth_user_id := null; new.rejection_reason := null;
  elsif new.status in ('approved','rejected') then
    if auth.uid() is not null and exists (select 1 from wfo.wfo_employee e where e.employee_id = new.employee_id and e.auth_user_id = auth.uid()) then
      raise exception 'You cannot review your own timesheet.' using errcode = '42501';
    end if;
    if new.status = 'rejected' then
      new.rejection_reason := nullif(btrim(coalesce(new.rejection_reason, '')), '');
      if new.rejection_reason is null then raise exception 'A rejection needs a reason.' using errcode = '23514'; end if;
    else new.rejection_reason := null; end if;
    new.decided_at := now(); new.decided_by_auth_user_id := auth.uid();
  else  -- rejected -> draft
    new.revision_number := old.revision_number + 1;
  end if;
  return new;
end $function$
;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_timesheet_record_history()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare v_event text;
begin
  if tg_op = 'INSERT' then v_event := 'created';
  elsif new.status is distinct from old.status then
    v_event := case new.status when 'submitted' then 'submitted' when 'approved' then 'approved' when 'rejected' then 'rejected' else 'reopened' end;
  else return null; end if;
  insert into wfo.wfo_timesheet_history (organization_id, timesheet_id, employee_id, event_type, from_status, to_status,
    total_hours, revision_number, reason, actor_auth_user_id)
  values (new.organization_id, new.timesheet_id, new.employee_id, v_event, case when tg_op = 'UPDATE' then old.status end, new.status,
    new.total_hours, new.revision_number, case when new.status = 'rejected' then new.rejection_reason end,
    auth.uid());
  return null;
end $function$
;

CREATE OR REPLACE FUNCTION admin.fn_stamp_org_theme_settings_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
    v_user_id uuid;
begin
    v_user_id := auth.uid();

    new.updated_by_auth_user_id := v_user_id;
    new.updated_at := now();

    return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION admin.fn_stamp_theme_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
    v_user_id uuid;
begin
    v_user_id := auth.uid();

    if tg_op = 'INSERT' then
        new.created_by_auth_user_id := v_user_id;
    end if;

    new.updated_at := now();

    return new;
end;
$function$
;

-- ═══ 4. RLS policies ═══
alter policy application_interface_select on admin.application_interface
  using (admin.fn_session_account_usable());
alter policy application_module_select on admin.application_module
  using (admin.fn_session_account_usable());
alter policy application_select on admin.application
  using (admin.fn_session_account_usable());
alter policy city_select on admin.city
  using (admin.fn_session_account_usable());
alter policy country_select on admin.country
  using (admin.fn_session_account_usable());
alter policy mfin_code_list_select on admin.code_list
  using (( SELECT admin.fn_session_account_usable() AS fn_session_account_usable));
alter policy mfin_code_value_select on admin.code_value
  using ((((organization_id IS NULL) AND ( SELECT admin.fn_session_account_usable() AS fn_session_account_usable)) OR (organization_id = ANY (( SELECT mfin.fn_mfin_privileged_orgs(ARRAY['MFIN_ADM_CODELIST'::text, 'MFIN_MI_PAYMENT'::text, 'MFIN_MO_PAYMENT'::text], 'READ'::text) AS fn_mfin_privileged_orgs)::bigint[]))));
alter policy privilege_select on admin.privilege
  using (admin.fn_session_account_usable());
alter policy role_application_select on admin.role_application
  using (admin.fn_session_account_usable());
alter policy state_select on admin.state
  using (admin.fn_session_account_usable());
alter policy user_context_select on admin.user_context
  using ((auth_user_id = auth.uid()));
alter policy user_creation_request_select on admin.user_creation_request
  using ((admin.fn_is_confirmed_administrator() OR (requested_by_auth_user_id = auth.uid()) OR (manager_auth_user_id = auth.uid())));
alter policy user_organization_select on admin.user_organization
  using (((auth_user_id = auth.uid()) OR admin.fn_is_confirmed_administrator_in_org(organization_id) OR (admin.fn_can_access_organization(organization_id) AND admin.fn_has_interface_privilege_in_org_or_ancestor(organization_id, ARRAY['APP_USERS'::text, 'USER_ROLES'::text, 'ACCESS_CONTROL'::text], 'READ'::text))));
alter policy user_role_select on admin.user_role
  using (((auth_user_id = auth.uid()) OR admin.fn_is_confirmed_administrator_in_org(organization_id) OR (admin.fn_can_access_organization(organization_id) AND admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['USER_ROLES'::text, 'ACCESS_ASSIGNMENTS'::text, 'ACCESS_USER_ASSIGNMENTS'::text, 'ROLE_INTERFACES'::text, 'ACCESS_ROLE_PERMISSIONS'::text], 'READ'::text))));
alter policy user_login_session_select on app_audit.user_login_session
  using ((admin.fn_is_confirmed_administrator() OR (auth_user_id = auth.uid())));
alter policy mfin_currency_select on mfin.currency
  using (admin.fn_session_account_usable());
alter policy wfo_employee_address_self_select on wfo.wfo_employee_address
  using ((admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_CONTACT'::text], 'READ'::text) AND (EXISTS ( SELECT 1
   FROM wfo.wfo_employee e
  WHERE ((e.organization_id = wfo_employee_address.organization_id) AND (e.employee_id = wfo_employee_address.employee_id) AND (e.auth_user_id = auth.uid()))))));
alter policy wfo_employee_contact_self_select on wfo.wfo_employee_contact
  using ((admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_CONTACT'::text], 'READ'::text) AND (EXISTS ( SELECT 1
   FROM wfo.wfo_employee e
  WHERE ((e.organization_id = wfo_employee_contact.organization_id) AND (e.employee_id = wfo_employee_contact.employee_id) AND (e.auth_user_id = auth.uid()))))));
alter policy wfo_employee_document_evidence_scope on wfo.wfo_employee_document
  with check (((document_type_id IS NULL) OR (admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_TASK'::text], 'CREATE'::text) AND (EXISTS ( SELECT 1
   FROM wfo.wfo_employee e
  WHERE ((e.organization_id = wfo_employee_document.organization_id) AND (e.employee_id = wfo_employee_document.employee_id) AND (e.auth_user_id = auth.uid())))))));
alter policy wfo_employee_document_evidence_self_select on wfo.wfo_employee_document
  using (((document_type_id IS NOT NULL) AND (organization_id = ( SELECT admin.fn_caller_organization_id() AS fn_caller_organization_id)) AND admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_TASK'::text], 'READ'::text) AND (EXISTS ( SELECT 1
   FROM wfo.wfo_employee e
  WHERE ((e.organization_id = wfo_employee_document.organization_id) AND (e.employee_id = wfo_employee_document.employee_id) AND (e.auth_user_id = auth.uid()))))));
alter policy wfo_employee_document_self_insert on wfo.wfo_employee_document
  with check ((admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_RESUME'::text], 'CREATE'::text) AND (EXISTS ( SELECT 1
   FROM wfo.wfo_employee e
  WHERE ((e.organization_id = wfo_employee_document.organization_id) AND (e.employee_id = wfo_employee_document.employee_id) AND (e.auth_user_id = auth.uid()))))));
alter policy wfo_employee_document_self_update on wfo.wfo_employee_document
  using ((admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_RESUME'::text], 'UPDATE'::text) AND (EXISTS ( SELECT 1
   FROM wfo.wfo_employee e
  WHERE ((e.organization_id = wfo_employee_document.organization_id) AND (e.employee_id = wfo_employee_document.employee_id) AND (e.auth_user_id = auth.uid()))))))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_RESUME'::text], 'UPDATE'::text));
alter policy wfo_employee_document_task_insert on wfo.wfo_employee_document
  with check (((document_type_id IS NOT NULL) AND admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_TASK'::text], 'CREATE'::text) AND (EXISTS ( SELECT 1
   FROM wfo.wfo_employee e
  WHERE ((e.organization_id = wfo_employee_document.organization_id) AND (e.employee_id = wfo_employee_document.employee_id) AND (e.auth_user_id = auth.uid()))))));
alter policy wfo_employee_profile_select on wfo.wfo_employee
  using (((auth_user_id = auth.uid()) AND admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_PROFILE'::text], 'READ'::text)));
alter policy wfo_employee_skill_self_insert on wfo.wfo_employee_skill
  with check (((is_verified = false) AND admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_SKILL'::text], 'CREATE'::text) AND (EXISTS ( SELECT 1
   FROM wfo.wfo_employee e
  WHERE ((e.organization_id = wfo_employee_skill.organization_id) AND (e.employee_id = wfo_employee_skill.employee_id) AND (e.auth_user_id = auth.uid()))))));
alter policy wfo_employee_skill_self_select on wfo.wfo_employee_skill
  using ((admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_SKILL'::text], 'READ'::text) AND (EXISTS ( SELECT 1
   FROM wfo.wfo_employee e
  WHERE ((e.organization_id = wfo_employee_skill.organization_id) AND (e.employee_id = wfo_employee_skill.employee_id) AND (e.auth_user_id = auth.uid()))))));
alter policy wfo_employee_skill_self_update on wfo.wfo_employee_skill
  using ((admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_SKILL'::text], 'UPDATE'::text) AND (EXISTS ( SELECT 1
   FROM wfo.wfo_employee e
  WHERE ((e.organization_id = wfo_employee_skill.organization_id) AND (e.employee_id = wfo_employee_skill.employee_id) AND (e.auth_user_id = auth.uid()))))))
  with check (((is_verified = false) AND admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_MY_SKILL'::text], 'UPDATE'::text)));

-- ═══ 5. views on auth_user_id and the employee record ═══
drop view if exists admin.v_organization_user_access;
create view admin.v_organization_user_access as
select o.organization_id, o.organization_code, o.organization_name,
       ur.auth_user_id, e.employee_id, e.employee_number,
       coalesce(nullif(btrim(e.preferred_name), ''), btrim(e.first_name || ' ' || e.last_name)) as display_name,
       (admin.fn_auth_account_usable(ur.auth_user_id) and coalesce(admin.fn_employee_status_permits_access(e.employment_status), admin.fn_global_admin_principal(ur.auth_user_id))) as user_status,
       r.role_id, r.role_code, r.role_name, a.application_id, a.application_code, a.application_name,
       ur.status as access_active, ur.assigned_at, ur.deactivated_at
from admin.organization o
join admin.user_role ur on ur.organization_id = o.organization_id
join admin.role r on r.role_id = ur.role_id
join admin.application a on a.application_id = ur.application_id
left join wfo.wfo_employee e on e.auth_user_id = ur.auth_user_id and e.organization_id = ur.organization_id;
drop view if exists admin.v_user_effective_access;
create view admin.v_user_effective_access as
select ur.auth_user_id, e.employee_id, e.employee_number,
       coalesce(nullif(btrim(e.preferred_name), ''), btrim(e.first_name || ' ' || e.last_name)) as display_name,
       e.work_email as email, ur.organization_id, o.organization_name,
       a.application_id, a.application_code, a.application_name, r.role_id, r.role_code, r.role_name,
       ai.interface_id, ai.interface_code, ai.interface_name, p.privilege_code, ur.status as assignment_status
from admin.user_role ur
join admin.organization o on o.organization_id = ur.organization_id
join admin.application a on a.application_id = ur.application_id
join admin.role r on r.role_id = ur.role_id
join admin.role_interface_privilege rip on rip.role_id = ur.role_id and rip.interface_id = ur.interface_id and rip.status = true and rip.effect::text = 'ALLOW'
join admin.application_interface ai on ai.interface_id = rip.interface_id
join admin.privilege p on p.privilege_id = rip.privilege_id and p.status = true
left join wfo.wfo_employee e on e.auth_user_id = ur.auth_user_id and e.organization_id = ur.organization_id;
revoke all on admin.v_organization_user_access, admin.v_user_effective_access from public, anon, authenticated;
grant select on admin.v_organization_user_access, admin.v_user_effective_access to service_role;

do $post$
declare v_left text;
begin
  select string_agg(p.polname, ', ') into v_left from pg_policy p join pg_class c on c.oid = p.polrelid join pg_namespace n on n.oid = c.relnamespace
   where n.nspname in ('admin','wfo','mfin','app_audit') and c.relname <> 'app_user'
     and coalesce(pg_get_expr(p.polqual, p.polrelid), '') || coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '') ~ 'app_user|fn_caller_user_id|fn_legacy_user_id_for|fn_is_active_app_user';
  if v_left is not null then raise exception '20261007130000 post-condition failed: policies still reference the legacy identity: %', v_left; end if;
  if pg_get_functiondef('admin.fn_auth_user_is_active(uuid)'::regprocedure) ~ 'app_user' or pg_get_functiondef('admin.fn_user_holds_admin_role(uuid)'::regprocedure) ~ 'app_user' then
    raise exception '20261007130000 post-condition failed: a predicate still reads app_user.';
  end if;
  if exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name in ('user_role','user_organization','user_context') and column_name = 'user_id' and is_nullable = 'NO') then
    raise exception '20261007130000 post-condition failed: user_id is still NOT NULL.';
  end if;
end $post$;

commit;
notify pgrst, 'reload schema';
