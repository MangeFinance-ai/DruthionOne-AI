-- BACKFILL: every existing Organization / Workforce administrator gets ONE Workforce employee record, keyed by the Auth UUID.
--
-- DEPENDS ON 20260930230000 (Auth UUID identity), 250000/260000 (wfo.fn_create_employee_record), 280000 (the password-change guard function), 305000 (the employee identity model)
-- and, if it is to be applied to a database where `admin.app_user` was renamed to `admin.app_user_old`, on 20260930225000 (the proposed Stage 0).
-- NOT APPLIED to any database. Do not apply until Backend Phase 1 has been rehearsed on a scratch copy; this file is part of that rehearsal, after 300000.
-- ROLLBACK: supabase/rollbacks/20260930310000_backfill_organization_administrator_employees_rollback.sql
--
-- ============================================================================================
-- WHY THIS EXISTS
-- ============================================================================================
--   The identity contract is `auth.users.id -> wfo.wfo_employee.auth_user_id`, and an organization's administrator is an employee of it. Every
--   organization created through the onboarding wizard from now on gets that employee in the same transaction (250000). Administrators created
--   BEFORE that -- the platform's own System Administrator, and any Organization Administrator made by an older path -- have none: they are
--   signed in, they hold roles, and the Workforce Employees list does not show them. On the live DruthionOne database on 2026-09-26 that is exactly
--   one person who qualifies (the System Administrator, whose primary organization is DRUTHI-ROOT) and five administrator memberships that do not.
--   This migration is the controlled way to create those records: not a Table Editor insert, not a one-off script.
--
-- ============================================================================================
-- WHO IS ELIGIBLE -- all of these, for one (login, organization) pair
-- ============================================================================================
--   1. holds an ACTIVE role in that organization whose code is an administrator code: ORG_ADMIN, DTS_CORE_ADMIN (the Administration Hub's
--      administrator), WFO_ADMIN, HRADMIN, or -- for the platform's own administrator -- ADMIN / PLATFORM_ADMINISTRATOR;
--   2. that organization is the login's PRIMARY organization (an ACTIVE membership). A platform administrator who is also a member of a second
--      organization is not an employee of that second one;
--   3. the organization is effectively active AND Workforce is effectively provisioned to it (admin.fn_effective_organization_application, the
--      same provisioning rule the RBAC engine uses, ancestor ceiling included);
--   4. the Auth account is active (admin.fn_auth_user_is_active);
--   5. the account is not marked as a non-employee. NO MARKER EXISTS YET in the schema (docs/WFO-PERSON-CREATION-PATHS.md section 4 proposes one), so
--      this reads a conservative convention from `auth.users.raw_app_meta_data`: `non_employee = true`, or `account_kind` in ('service','system',
--      'technical'). Nothing carries it today; set it BEFORE applying if a technical account would otherwise qualify;
--   6. there is no employee for that login in that organization already (any status), and no UNLINKED employee record that could be the same person
--      (same legacy profile id, or the same work / login e-mail). Those are REPORTED (needs_review) and never touched or duplicated.
--   Not eligible, and reported with the reason: no administrator role, not the primary organization, Workforce not provisioned, organization or account
--   inactive, marked non-employee. Users with no administrator role -- MFIN-only administrators, ordinary members -- are not considered at all.
--
-- ============================================================================================
-- WHAT IT DOES
-- ============================================================================================
--   * Creates ONE employee per eligible pair through wfo.fn_create_employee_record -- the same single insertion point every provisioning workflow uses
--     (it is idempotent per (organization, Auth UUID), and the number comes from the existing trigger: `EMP-######`, never supplied here).
--   * Links `wfo_employee.auth_user_id = auth.users.id`. It does NOT write `wfo_employee.app_user_id`: from migration 305000 that column is read-only legacy
--     compatibility, and no new backend path writes it. The new employee has `app_user_id = NULL`.
--   * Preserves every existing employee record: nothing is updated, relinked or merged.
--   * Writes NOTHING else: no role, membership, grant, login or Auth change.
--
-- FIELDS -- derived where they exist, defaulted only where the table REQUIRES a value, and every source is recorded
--   first_name / last_name   the legacy profile row, else the display name split at the first space, else (first name only) the login e-mail's local part;
--                            a last name that cannot be derived is stored as '(not recorded)' and the row is flagged needs_review
--   work_email               the profile's work e-mail, else the LOGIN e-mail (a fallback, recorded as such)
--   work_phone               the profile's phone, else empty
--   title                    from the role (System Administrator / Organization Administrator / HR Administrator) -- recorded as `role:<code>`
--   hire_date                REQUIRED by fn_create_employee_record and NOT KNOWN: the date the account was activated, else created (the profile row, then
--                            the Auth account), else the migration date (flagged). It is a proxy for "when they started administering", not an HR fact.
--   employment_type/status   'employee' / 'active' (recorded as defaults)
--   NOT derived, left empty: preferred name, middle name, department, job, manager, work location, personal / contact / address data, compensation.
--   Every decision is written to wfo.wfo_employee_backfill_log.derived, one key per field, so "what could not be derived" is a query, not a memory.
--
-- ============================================================================================
-- OBJECTS
-- ============================================================================================
--   wfo.wfo_employee_backfill_log            one row per employee THIS migration created: which fields were derived from what, whether a human should
--                                            review it, and the marker the rollback uses to remove exactly those rows and no others. Row security ON, no
--                                            permissive policy: only the database owner reads or writes it. Carries the two standing restrictive policies.
--   wfo.fn_backfill_organization_administrators(p_dry_run boolean default true)
--                                            postgres-only. DRY-RUN BY DEFAULT: returns what it WOULD do, writes nothing. The migration calls it with
--                                            false once. Re-runnable at any time (an organization provisioned with Workforce later): idempotent.
--   Run the dry run before applying: `select * from wfo.fn_backfill_organization_administrators();` -- or supabase/audits/org_admin_employee_backfill_preview.sql.
--
-- ⚠️ READS THE LEGACY PROFILE TABLE (admin.app_user) FOR DATA ONLY -- names, e-mail, phone, activation date. Never for identity or authorization: the
--    identity is the Auth UUID, the roles are read by Auth UUID, the employee is keyed by Auth UUID. That single read is listed in the retirement plan
--    (docs/LEGACY-PROFILE-TABLE-AUDIT.md, Stage 3) and moves to `auth.users` metadata plus the employee record itself when the table is retired.

begin;

-- ============================================================================================
-- PART 0: PREFLIGHT
-- ============================================================================================
do $$
begin
  if to_regclass('admin.app_user') is null then
    if to_regclass('admin.app_user_old') is not null then
      raise exception '20260930310000: admin.app_user does not exist but admin.app_user_old does. Apply 20260930225000_legacy_profile_table_name_reconciliation.sql first (see docs/LEGACY-PROFILE-TABLE-AUDIT.md).';
    end if;
    raise exception '20260930310000: the legacy profile table admin.app_user does not exist.';
  end if;
  if to_regprocedure('admin.fn_effective_organization_application(bigint,bigint)') is null
     or to_regprocedure('admin.fn_is_organization_effectively_active(bigint)') is null
     or to_regprocedure('admin.fn_auth_user_is_active(uuid)') is null
     or to_regprocedure('admin.fn_legacy_user_id_for(uuid)') is null then
    raise exception '20260930310000 requires 20260930230000_auth_uuid_identity_core.sql to be applied first.';
  end if;
  if to_regprocedure('wfo.fn_create_employee_record(bigint,uuid,bigint,jsonb)') is null then
    raise exception '20260930310000 requires 20260930250000 / 260000 (wfo.fn_create_employee_record) to be applied first.';
  end if;
  if to_regprocedure('admin.fn_session_must_change_password()') is null then
    raise exception '20260930310000 requires 20260930280000_server_enforced_password_change_guard.sql to be applied first.';
  end if;
  if to_regprocedure('admin.fn_caller_organization_id()') is null then
    raise exception '20260930310000 requires admin.fn_caller_organization_id() (230000).';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee' and column_name = 'auth_user_id')
     or not exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'user_role' and column_name = 'auth_user_id')
     or not exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'user_organization' and column_name = 'auth_user_id') then
    raise exception '20260930310000 requires the Auth UUID columns added by 20260930230000.';
  end if;
  if not exists (select 1 from admin.application a where a.application_code = 'WFO') then
    raise exception '20260930310000: the Workforce application (WFO) is not registered.';
  end if;
end $$;

-- ============================================================================================
-- PART A: THE LOG TABLE (row security on, no permissive policy, owner-only)
-- ============================================================================================
create table if not exists wfo.wfo_employee_backfill_log (
  employee_id     uuid        primary key,
  organization_id bigint      not null,
  auth_user_id    uuid        not null,
  roles           text[]      not null,
  derived         jsonb       not null,
  needs_review    boolean     not null,
  migration       text        not null default '20260930310000',
  backfilled_at   timestamptz not null default now(),
  constraint wfo_employee_backfill_log_org_auth_key unique (organization_id, auth_user_id)
);
comment on table wfo.wfo_employee_backfill_log is
  'One row per employee created by migration 20260930310000 (administrator backfill): the fields derived and their sources, whether a human should review it, and the rollback marker. No foreign key on purpose: deleting the employee later must not be blocked by, or erase, this record.';

alter table wfo.wfo_employee_backfill_log enable row level security;
revoke all on table wfo.wfo_employee_backfill_log from public, anon, authenticated, service_role;

-- The two standing policies every RLS-enabled wfo table carries (docs/DATABASE.md, "Standing policies a NEW table must carry").
drop policy if exists must_change_password_guard on wfo.wfo_employee_backfill_log;
create policy must_change_password_guard on wfo.wfo_employee_backfill_log as restrictive for all to authenticated
  using ((select admin.fn_session_must_change_password()) is not true)
  with check ((select admin.fn_session_must_change_password()) is not true);
drop policy if exists active_organization_only on wfo.wfo_employee_backfill_log;
create policy active_organization_only on wfo.wfo_employee_backfill_log as restrictive for all to authenticated
  using (organization_id is null or organization_id = (select admin.fn_caller_organization_id()))
  with check (organization_id is null or organization_id = (select admin.fn_caller_organization_id()));

-- ============================================================================================
-- PART B: THE BACKFILL FUNCTION
-- ============================================================================================
create or replace function wfo.fn_backfill_organization_administrators(p_dry_run boolean default true)
returns table (
  auth_user_id    uuid,
  organization_id bigint,
  outcome         text,     -- created | would_create | has_employee | needs_review | excluded
  reason          text,     -- machine-readable
  needs_review    boolean,
  employee_id     uuid,
  employee_number text,
  derived         jsonb     -- field -> source, and the roles that made the login an administrator
)
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  c            record;
  v_wfo        bigint;
  v_prof       record;
  v_emp        record;
  v_login      text;
  v_created_at timestamptz;
  v_first      text; v_last text; v_work text; v_phone text; v_title text; v_hire date; v_hire_raw date; v_derived jsonb;
  v_src        jsonb;
  v_flag       boolean;
  v_disp       text;
  v_new        uuid;
  v_num        text;
  v_out_reason text;
  v_out        text;
  v_meta       jsonb;
begin
  select a.application_id into v_wfo from admin.application a where a.application_code = 'WFO';
  if v_wfo is null then
    raise exception 'The Workforce application (WFO) is not registered.';
  end if;

  for c in
    select ur.auth_user_id as auid, ur.organization_id as org, array_agg(distinct r.role_code::text order by r.role_code::text) as roles
    from admin.user_role ur
    join admin.role r on r.role_id = ur.role_id and r.status = true
    where ur.status = true and ur.auth_user_id is not null and ur.organization_id is not null
      and r.role_code in ('ORG_ADMIN', 'DTS_CORE_ADMIN', 'WFO_ADMIN', 'HRADMIN', 'ADMIN', 'PLATFORM_ADMINISTRATOR')
    group by ur.auth_user_id, ur.organization_id
    order by ur.organization_id, ur.auth_user_id
  loop
    auth_user_id := c.auid; organization_id := c.org; employee_id := null; employee_number := null;
    needs_review := false; derived := jsonb_build_object('roles', to_jsonb(c.roles));
    v_out := null; v_out_reason := null;

    select u.email::text, u.created_at, coalesce(u.raw_app_meta_data, '{}'::jsonb)
      into v_login, v_created_at, v_meta
    from auth.users u where u.id = c.auid;

    -- ── EXCLUSIONS, in a fixed order, each with its own reason ──
    if v_login is null then
      v_out := 'excluded'; v_out_reason := 'no_auth_user';
    elsif not admin.fn_auth_user_is_active(c.auid) then
      v_out := 'excluded'; v_out_reason := 'account_not_active';
    elsif (v_meta ->> 'non_employee') = 'true' or (v_meta ->> 'account_kind') in ('service', 'system', 'technical') then
      v_out := 'excluded'; v_out_reason := 'marked_non_employee';
    elsif not exists (select 1 from admin.user_organization uo where uo.auth_user_id = c.auid and uo.organization_id = c.org and uo.status = true) then
      v_out := 'excluded'; v_out_reason := 'not_an_active_member';
    elsif not exists (select 1 from admin.user_organization uo where uo.auth_user_id = c.auid and uo.organization_id = c.org and uo.status = true and uo.is_primary = true) then
      v_out := 'excluded'; v_out_reason := 'not_primary_organization';
    elsif not admin.fn_is_organization_effectively_active(c.org) then
      v_out := 'excluded'; v_out_reason := 'organization_not_active';
    elsif not admin.fn_effective_organization_application(c.org, v_wfo) then
      v_out := 'excluded'; v_out_reason := 'workforce_not_provisioned';
    end if;

    if v_out is not null then
      outcome := v_out; reason := v_out_reason;
      return next;
      continue;
    end if;

    -- ── ALREADY AN EMPLOYEE? (any status) ──
    select e.employee_id as id, e.employee_number as num, e.employment_status as st into v_emp
    from wfo.wfo_employee e
    where e.organization_id = c.org and e.auth_user_id = c.auid
    order by (e.employment_status = 'terminated'), e.created_at desc
    limit 1;
    if found then
      employee_id := v_emp.id; employee_number := v_emp.num;
      if v_emp.st = 'terminated' then
        outcome := 'needs_review'; reason := 'terminated_employee_record_exists'; needs_review := true;
      else
        outcome := 'has_employee'; reason := 'employee_record_exists';
      end if;
      return next;
      continue;
    end if;

    -- ── THE LEGACY PROFILE ROW: read for DATA only (names, e-mail, phone, dates) ──
    select au.user_id as uid, nullif(btrim(au.first_name), '') as first_name, nullif(btrim(au.last_name), '') as last_name,
           nullif(btrim(au.display_name), '') as display_name, nullif(btrim(au.work_email), '') as work_email,
           nullif(btrim(au.invitation_email), '') as invitation_email, nullif(btrim(au.email), '') as email,
           nullif(btrim(au.phone), '') as phone, au.activated_at, au.created_at
      into v_prof
    from admin.app_user au
    where au.auth_user_id = c.auid
    limit 1;

    -- ── A RECORD THAT MIGHT BE THE SAME PERSON, NOT LINKED TO THIS LOGIN: report it, never duplicate it, never touch it ──
    if exists (
      select 1 from wfo.wfo_employee e
      where e.organization_id = c.org
        and (e.auth_user_id is null or e.auth_user_id <> c.auid)
        and ((v_prof.uid is not null and e.app_user_id = v_prof.uid)
             or (e.work_email is not null and lower(e.work_email) in (lower(v_login), nullif(lower(coalesce(v_prof.work_email, '')), ''), nullif(lower(coalesce(v_prof.email, '')), ''))))
    ) then
      outcome := 'needs_review'; reason := 'possible_existing_employee_not_linked_to_this_login'; needs_review := true;
      return next;
      continue;
    end if;

    -- ── DERIVE, recording every source ──
    v_src := '{}'::jsonb; v_flag := false;
    v_first := v_prof.first_name; v_last := v_prof.last_name;
    if v_first is not null then v_src := v_src || jsonb_build_object('first_name', 'legacy_profile.first_name'); end if;
    if v_last  is not null then v_src := v_src || jsonb_build_object('last_name',  'legacy_profile.last_name');  end if;
    v_disp := v_prof.display_name;
    if v_first is null and v_disp is not null then
      v_first := split_part(v_disp, ' ', 1);
      v_src := v_src || jsonb_build_object('first_name', 'legacy_profile.display_name');
      if v_last is null and btrim(substr(v_disp, length(v_first) + 1)) <> '' then
        v_last := btrim(substr(v_disp, length(v_first) + 1));
        v_src := v_src || jsonb_build_object('last_name', 'legacy_profile.display_name');
      end if;
    end if;
    if v_first is null or v_first = '' then
      v_first := initcap(regexp_replace(split_part(v_login, '@', 1), '[^A-Za-z0-9]+', ' ', 'g'));
      v_src := v_src || jsonb_build_object('first_name', 'DEFAULT:login_email_local_part');
      v_flag := true;
    end if;
    if v_last is null or v_last = '' then
      v_last := '(not recorded)';
      v_src := v_src || jsonb_build_object('last_name', 'DEFAULT:not_recorded');
      v_flag := true;
    end if;

    v_work := v_prof.work_email;
    if v_work is not null then v_src := v_src || jsonb_build_object('work_email', 'legacy_profile.work_email');
    else v_work := v_login; v_src := v_src || jsonb_build_object('work_email', 'FALLBACK:login_email'); end if;

    v_phone := v_prof.phone;
    v_src := v_src || jsonb_build_object('work_phone', case when v_phone is not null then 'legacy_profile.phone' else 'NOT_DERIVABLE:left_empty' end);

    v_title := case
      when c.roles && array['ADMIN', 'PLATFORM_ADMINISTRATOR'] then 'System Administrator'
      when c.roles && array['ORG_ADMIN', 'DTS_CORE_ADMIN']     then 'Organization Administrator'
      else 'HR Administrator' end;
    v_src := v_src || jsonb_build_object('title', 'role:' || (case
      when c.roles && array['ADMIN', 'PLATFORM_ADMINISTRATOR'] then 'ADMIN/PLATFORM_ADMINISTRATOR'
      when c.roles && array['ORG_ADMIN', 'DTS_CORE_ADMIN']     then 'ORG_ADMIN/DTS_CORE_ADMIN'
      else 'WFO_ADMIN/HRADMIN' end));

    v_hire_raw := coalesce(v_prof.activated_at::date, v_prof.created_at::date, v_created_at::date);
    v_src := v_src || jsonb_build_object('hire_date', case
      when v_prof.activated_at is not null then 'PROXY:legacy_profile.activated_at'
      when v_prof.created_at   is not null then 'PROXY:legacy_profile.created_at'
      when v_created_at        is not null then 'PROXY:auth.users.created_at'
      else 'DEFAULT:migration_date' end);
    if v_hire_raw is null then
      v_hire := current_date; v_flag := true;
    else
      v_hire := least(current_date, v_hire_raw);          -- never a date in the future
    end if;
    v_src := v_src || jsonb_build_object('employment_type', 'DEFAULT:employee', 'employment_status', 'DEFAULT:active',
      'not_derived', jsonb_build_array('preferred_name', 'middle_name', 'department', 'job', 'manager', 'work_location', 'personal', 'contact', 'address', 'compensation'));
    v_derived := derived || v_src;
    derived := v_derived;
    needs_review := v_flag;

    if p_dry_run then
      outcome := 'would_create'; reason := 'eligible_administrator_without_employee';
      return next;
      continue;
    end if;

    -- ── CREATE, through the ONE insertion point (idempotent per organization + Auth UUID; the number comes from the trigger) ──
    v_new := wfo.fn_create_employee_record(
      c.org, c.auid, null::bigint,
      jsonb_build_object('first_name', v_first, 'last_name', v_last, 'work_email', v_work, 'work_phone', v_phone, 'title', v_title,
                         'employment_type', 'employee', 'employment_status', 'active', 'hire_date', v_hire::text));
    select e.employee_number into v_num from wfo.wfo_employee e where e.employee_id = v_new;
    insert into wfo.wfo_employee_backfill_log (employee_id, organization_id, auth_user_id, roles, derived, needs_review)
    values (v_new, c.org, c.auid, c.roles, v_derived, v_flag)
    on conflict on constraint wfo_employee_backfill_log_org_auth_key do nothing;

    employee_id := v_new; employee_number := v_num;
    outcome := 'created'; reason := 'eligible_administrator_without_employee';
    return next;
  end loop;
end;
$function$;

revoke all on function wfo.fn_backfill_organization_administrators(boolean) from public, anon, authenticated, service_role;
grant  execute on function wfo.fn_backfill_organization_administrators(boolean) to postgres;
grant  select, insert, delete on table wfo.wfo_employee_backfill_log to postgres;

-- ============================================================================================
-- PART C: RUN IT ONCE, FOR REAL, AND REPORT
-- ============================================================================================
-- One NOTICE per outcome and one per created employee (organization, number, needs_review, and the SOURCE of each field -- never a name or an address).
do $$
declare
  r record;
  v_counts jsonb := '{}'::jsonb;
  v_failed integer;
begin
  for r in select * from wfo.fn_backfill_organization_administrators(false) loop
    v_counts := jsonb_set(v_counts, array[r.outcome || ':' || r.reason],
                          to_jsonb(coalesce((v_counts ->> (r.outcome || ':' || r.reason))::integer, 0) + 1));
    if r.outcome = 'created' then
      raise notice '20260930310000: created % in organization % (needs_review=%) sources=%', r.employee_number, r.organization_id, r.needs_review, r.derived - 'roles';
    elsif r.outcome = 'needs_review' then
      raise notice '20260930310000: NEEDS REVIEW organization % (%): a human decides; nothing was written.', r.organization_id, r.reason;
    end if;
  end loop;
  raise notice '20260930310000: outcomes = %', v_counts;

  -- Nothing eligible may remain without an employee.
  select count(*) into v_failed from wfo.fn_backfill_organization_administrators(true) x where x.outcome = 'would_create';
  if v_failed > 0 then
    raise exception 'Post-condition failed: % eligible administrator(s) still have no employee record.', v_failed;
  end if;
end $$;

-- ============================================================================================
-- PART D: POST-CONDITIONS
-- ============================================================================================
do $$
declare v_role text;
begin
  foreach v_role in array array['anon', 'authenticated', 'service_role'] loop
    if has_function_privilege(v_role, 'wfo.fn_backfill_organization_administrators(boolean)'::regprocedure, 'EXECUTE') then
      raise exception 'Post-condition failed: role % can EXECUTE wfo.fn_backfill_organization_administrators.', v_role;
    end if;
    if has_table_privilege(v_role, 'wfo.wfo_employee_backfill_log', 'SELECT') then
      raise exception 'Post-condition failed: role % can read wfo.wfo_employee_backfill_log.', v_role;
    end if;
  end loop;
  if not (select relrowsecurity from pg_class where oid = 'wfo.wfo_employee_backfill_log'::regclass) then
    raise exception 'Post-condition failed: row security is off on wfo.wfo_employee_backfill_log.';
  end if;
  if (select count(*) from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_backfill_log'
        and policyname in ('must_change_password_guard', 'active_organization_only') and permissive = 'RESTRICTIVE') <> 2 then
    raise exception 'Post-condition failed: the two standing restrictive policies are not both on wfo.wfo_employee_backfill_log.';
  end if;
  -- No employee was created without the Auth link, and none twice.
  if exists (select 1 from wfo.wfo_employee_backfill_log l join wfo.wfo_employee e on e.employee_id = l.employee_id where e.auth_user_id is distinct from l.auth_user_id) then
    raise exception 'Post-condition failed: a backfilled employee is not linked to its Auth user.';
  end if;
  if exists (select 1 from wfo.wfo_employee e where e.auth_user_id is not null group by e.organization_id, e.auth_user_id having count(*) > 1) then
    raise exception 'Post-condition failed: an Auth user has two employee records in one organization.';
  end if;
end $$;

commit;
