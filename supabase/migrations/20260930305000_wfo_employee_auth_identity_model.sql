-- EMPLOYEE IDENTITY MODEL: the Auth UUID is the employee's login identity; the legacy `app_user_id` is read-only compatibility and nothing new writes it.
--
-- DEPENDS ON 20260930230000 .. 304500 (RBAC engine, active organization, password-change guard, employee provisioning and
-- the WFO-scoped login authorization + role-materialization helpers). Sorts BEFORE 310000 / 320000.
-- NOT APPLIED to any database. Do not apply until Backend Phase 1 has been rehearsed on a scratch copy (docs/LEGACY-PROFILE-TABLE-AUDIT.md gives the order).
-- ROLLBACK: supabase/rollbacks/20260930305000_wfo_employee_auth_identity_model_rollback.sql
--
-- ============================================================================================
-- THE MODEL
-- ============================================================================================
--   wfo.wfo_employee
--     employee_id   uuid PRIMARY KEY   the employee RECORD's own key. Never equal to auth.users.id.
--     auth_user_id  uuid NULL -> auth.users(id)   login, session, RBAC and universal identity. NULL is valid: an employee without a login.
--     app_user_id   bigint NULL -> the legacy profile table (admin.app_user, or admin.app_user_old where it was renamed)
--                   TRANSITIONAL COMPATIBILITY ONLY. Existing values stay. Nothing new sets it (trg_wfo_employee_app_user_id_readonly refuses).
--   Two cases, one record: (1) an employee created WITHOUT a login has employee_id and auth_user_id = NULL; (2) the SAME record later receives the
--   login (Add Login sets auth_user_id and nothing else) -- no second employee is ever created for it.
--
-- ============================================================================================
-- WHAT THIS FILE DOES (each numbered part below)
-- ============================================================================================
--   A  auth_user_id column + foreign key + the PARTIAL UNIQUE index (organization_id, auth_user_id) where auth_user_id is not null: one Auth UUID links to at
--      most one employee per organization; employees with a NULL auth_user_id stay allowed. Every step is "if absent" (230000 already made them).
--   B  wfo.fn_backfill_employee_auth_user_id(dry_run): links existing employees through  app_user_id -> legacy profile.user_id -> profile.auth_user_id ->
--      auth.users.id, ONLY when the mapping is trustworthy; every other row is REPORTED with its reason and never guessed. Dry-run by default.
--   C  wfo.fn_is_own_employee_record: the one self-service predicate (auth.uid() = wfo_employee.auth_user_id, in the ACTIVE organization, not terminated).
--   D  RLS: the eight legacy self-service policies are REWRITTEN IN PLACE with ALTER POLICY (there is never a moment without protection; nothing is dropped):
--      Auth UUID + active organization + interface privilege. Missing self-access (personal, certifications, own documents) is ADDED as new permissive policies.
--   E  STORAGE: "employee manages own profile photo" / "employee manages own documents" rewritten in place the same way, and restricted to `authenticated`.
--   F  FUNCTIONS. Rewritten to Auth UUID only: wfo.fn_update_my_profile_photo, wfo.fn_current_employee_id (re-asserted), wfo.fn_create_employee_record (stops writing
--      app_user_id), wfo.fn_provision_employee (Add Login sets auth_user_id only; conversion mode removed), admin.fn_provision_app_user_from_request (the employee link
--      sets auth_user_id only). RETIRED to refusing stubs (SQLSTATE 0A000, no reference to any employee or profile table): wfo.fn_hire_employee,
--      wfo.fn_link_employee_login, wfo.fn_eligible_app_users_for_employee, wfo.fn_request_employee_login. Every function this file touches is md5-guarded.
--   G  wfo.wfo_employee.app_user_id is made READ-ONLY by a trigger: a new row must have it NULL, an existing value cannot change. (Values stay; the column stays.)
--   H  the backfill runs once, for real, and reports.
--   I  POST-CONDITIONS: no wfo / storage policy names a legacy identity; no function in admin / wfo / mfin / public / app_audit INSERTs or UPDATEs
--      wfo_employee.app_user_id; the four retired functions touch no employee table; the unique index, the foreign key and the trigger exist.
--
-- NOT DONE HERE, ON PURPOSE (each is listed in docs/LEGACY-PROFILE-TABLE-AUDIT.md with the stage that removes it)
--   * app_user_id is NOT dropped, renamed or cleared, and its foreign key stays. * No table, column or policy is dropped; no CASCADE anywhere.
--   * admin.fn_delete_organization_cascade, admin.fn_provisioning_diagnostics, admin.fn_record_activity_ping / _login_event / _logout_event and
--     admin.fn_submit_user_creation_request are documented TRANSITIONAL dependencies: they still read legacy ids for other tables; they are not changed.
--   * admin.fn_sync_employee_auth_user_id (the trigger on the legacy profile table that copies a profile's Auth link onto its employee) is a legacy -> Auth
--     bridge and stays; it writes auth_user_id only.
--   * role grants and memberships still dual-write admin.user_role.user_id / user_organization.user_id (NOT NULL columns) through admin.fn_create_login_profile;
--     the Auth UUID is authoritative and nothing reads the legacy value to authorize.

begin;

-- ============================================================================================
-- PART 0: PREFLIGHT
-- ============================================================================================
do $$
declare v_dupes integer; v_def text;
begin
  if coalesce(to_regclass('admin.app_user'), to_regclass('admin.app_user_old')) is null then
    raise exception '20260930305000: neither admin.app_user nor admin.app_user_old exists.';
  end if;
  if to_regclass('admin.app_user') is null then
    raise exception '20260930305000 follows 230000 .. 300000, which need the legacy profile table under its ORIGINAL name. admin.app_user_old exists but admin.app_user does not: apply 20260930225000_legacy_profile_table_name_reconciliation.sql first (docs/LEGACY-PROFILE-TABLE-AUDIT.md).';
  end if;
  if to_regprocedure('admin.fn_caller_organization_id()') is null or to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null then
    raise exception '20260930305000 requires 20260930230000 (RBAC engine, active organization).';
  end if;
  if to_regprocedure('admin.fn_session_must_change_password()') is null then
    raise exception '20260930305000 requires 20260930280000_server_enforced_password_change_guard.sql to be applied first.';
  end if;
  if to_regprocedure('wfo.fn_assert_login_provenance(uuid,text)') is null
     or to_regprocedure('wfo.fn_write_employee_profile(bigint,uuid,jsonb)') is null
     or to_regprocedure('wfo.fn_can_provision_employee_login(uuid,bigint)') is null
     or to_regprocedure('wfo.fn_materialize_employee_role(uuid,bigint,bigint)') is null
     or to_regprocedure('wfo.fn_employee_access_within_caller_authority(uuid,bigint)') is null then
    raise exception '20260930305000 requires 20260930270000, 20260930300000, 20260930303000 and 20260930304500 to be applied first.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee' and column_name = 'app_user_id') then
    raise exception '20260930305000: wfo.wfo_employee.app_user_id does not exist; there is nothing to make read-only.';
  end if;
  if to_regclass('storage.objects') is null then
    raise exception '20260930305000: storage.objects does not exist.';
  end if;
  -- an existing index with the migration's name must already be the right one
  select pg_get_indexdef(i.indexrelid) into v_def from pg_index i join pg_class c on c.oid = i.indexrelid where c.relname = 'wfo_employee_auth_user_id_key' and i.indrelid = 'wfo.wfo_employee'::regclass;
  if v_def is not null and (v_def !~ '\(organization_id, auth_user_id\)' or v_def !~ 'WHERE \(auth_user_id IS NOT NULL\)' or v_def !~ 'UNIQUE') then
    raise exception '20260930305000: an index named wfo_employee_auth_user_id_key exists with a different definition (%). Reconcile it by hand.', v_def;
  end if;
  if exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee' and column_name = 'auth_user_id') then
    select count(*) into v_dupes from (select organization_id, auth_user_id from wfo.wfo_employee where auth_user_id is not null group by organization_id, auth_user_id having count(*) > 1) d;
    if v_dupes > 0 then
      raise exception '20260930305000: % (organization, auth_user_id) pair(s) already link to more than one employee. Resolve them first: SELECT organization_id, auth_user_id, array_agg(employee_id) FROM wfo.wfo_employee WHERE auth_user_id IS NOT NULL GROUP BY 1, 2 HAVING count(*) > 1;', v_dupes;
    end if;
  end if;
end $$;

-- Every function this file replaces: refuse if somebody changed it since the version this file was written against.
do $$
declare v_md5 text;
begin
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_create_employee_record(bigint,uuid,bigint,jsonb)');
  if v_md5 is null then raise exception '20260930305000: wfo.fn_create_employee_record(bigint,uuid,bigint,jsonb) does not exist.'; end if;
  if v_md5 <> 'a1ca0b952f1d563d2069915aff1ef16d' and v_md5 <> 'b33b92f333dc83b4a78e6fe6c6785f18' then
    raise exception '20260930305000: wfo.fn_create_employee_record has been changed (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_provision_employee(jsonb)');
  if v_md5 is null then raise exception '20260930305000: wfo.fn_provision_employee(jsonb) does not exist.'; end if;
  if v_md5 <> 'c0f73eef2cb385de850ab2bd5b9c6d4e'
     and v_md5 <> '7700db00fef18c5dae87b1a976e5c4b1'
     and v_md5 <> '5b0cf9b5354831b5970c8c14aaf5b493'
     and v_md5 <> '1955c3209c35671a0dcb05b9a7f9845e' then
    raise exception '20260930305000: wfo.fn_provision_employee has been changed (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('admin.fn_provision_app_user_from_request(bigint,uuid)');
  if v_md5 is null then raise exception '20260930305000: admin.fn_provision_app_user_from_request(bigint,uuid) does not exist.'; end if;
  if v_md5 <> '9fd5f155370af2663c35e45dfdef439b' and v_md5 <> 'a9855d2509584abdeae7eaf0131ddf19' then
    raise exception '20260930305000: admin.fn_provision_app_user_from_request has been changed (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_update_my_profile_photo(text,timestamptz)');
  if v_md5 is null then raise exception '20260930305000: wfo.fn_update_my_profile_photo(text,timestamptz) does not exist.'; end if;
  if v_md5 <> '7cc8a4e27e5e5b69b203652d11966500' and v_md5 <> '5b35e76044d9695df86c6b8d316d8efd' then
    raise exception '20260930305000: wfo.fn_update_my_profile_photo has been changed (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_current_employee_id()');
  if v_md5 is null then raise exception '20260930305000: wfo.fn_current_employee_id() does not exist.'; end if;
  if v_md5 <> '22f0918a8d8eff185ee7731a542aa23a' and v_md5 <> '22f0918a8d8eff185ee7731a542aa23a' then
    raise exception '20260930305000: wfo.fn_current_employee_id has been changed (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_hire_employee(jsonb)');
  if v_md5 is null then raise exception '20260930305000: wfo.fn_hire_employee(jsonb) does not exist.'; end if;
  if v_md5 <> '1616cdc3443de4c1f76ff465f0aff62f' and v_md5 <> '9a92a555e6af82b6290fab78d2e8086e' then
    raise exception '20260930305000: wfo.fn_hire_employee has been changed (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_link_employee_login(uuid,bigint)');
  if v_md5 is null then raise exception '20260930305000: wfo.fn_link_employee_login(uuid,bigint) does not exist.'; end if;
  if v_md5 <> '78499a12a84532f532db9ab7f0e1adc8' and v_md5 <> '5027f1a877f02c5941c3e6da3c942c30' then
    raise exception '20260930305000: wfo.fn_link_employee_login has been changed (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_eligible_app_users_for_employee(text)');
  if v_md5 is null then raise exception '20260930305000: wfo.fn_eligible_app_users_for_employee(text) does not exist.'; end if;
  if v_md5 <> '747c555fa60a210344088d24cc4c56d0' and v_md5 <> '22e6a359c19bb199ec7d987ddf030975' then
    raise exception '20260930305000: wfo.fn_eligible_app_users_for_employee has been changed (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_request_employee_login(uuid,bigint,bigint)');
  if v_md5 is null then raise exception '20260930305000: wfo.fn_request_employee_login(uuid,bigint,bigint) does not exist.'; end if;
  if v_md5 <> '0ebe8b0aa3fa33358a63b7d85ca7f293' and v_md5 <> 'c877f8a20c6a1e5260e0d8de5b220dd2' then
    raise exception '20260930305000: wfo.fn_request_employee_login has been changed (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
end $$;

-- ============================================================================================
-- PART A: auth_user_id -- column, foreign key, partial unique index (all "if absent")
-- ============================================================================================
alter table wfo.wfo_employee add column if not exists auth_user_id uuid;
do $$
begin
  if not exists (
    select 1 from pg_constraint c
    where c.conrelid = 'wfo.wfo_employee'::regclass and c.contype = 'f' and c.confrelid = 'auth.users'::regclass
      and (select a.attname from pg_attribute a where a.attrelid = c.conrelid and a.attnum = c.conkey[1]) = 'auth_user_id'
  ) then
    alter table wfo.wfo_employee add constraint wfo_employee_auth_user_id_fkey foreign key (auth_user_id) references auth.users (id);
  end if;
end $$;
-- ONE Auth UUID -> at most ONE employee PER ORGANIZATION (a person may be an employee of two organizations). Employees without a login (NULL) are unconstrained.
create unique index if not exists wfo_employee_auth_user_id_key on wfo.wfo_employee (organization_id, auth_user_id) where auth_user_id is not null;
comment on column wfo.wfo_employee.auth_user_id is
  'auth.users.id -- the employee''s login, session and RBAC identity. NULL is valid: an employee without a login. The SAME employee record receives it later (Add Login); no second record is created.';
comment on column wfo.wfo_employee.app_user_id is
  'LEGACY, READ-ONLY (migration 20260930305000): the numeric profile id from before the Auth UUID. Existing values are kept for compatibility; nothing new sets or reads it to decide anything. Retirement: docs/LEGACY-PROFILE-TABLE-AUDIT.md.';

-- ============================================================================================
-- PART B: THE BACKFILL -- app_user_id -> legacy profile -> its auth_user_id -> auth.users.id, only when TRUSTWORTHY
-- ============================================================================================
-- A row is linked ONLY when every one of these holds; otherwise it is REPORTED, never guessed:
--   the profile row exists; it has an auth_user_id; that Auth user exists and is not deleted; exactly ONE profile row carries that auth_user_id (the legacy
--   table does not enforce it); the profile's e-mail equals the Auth user's e-mail; and no OTHER employee of the organization already holds (or would receive
--   through the same mapping) that Auth UUID. An employee that already has an auth_user_id is never overwritten: it is 'already_linked' when it agrees with the
--   legacy mapping and 'needs_review' when it does not. Employees with app_user_id NULL are employees without a login: not part of the report.
create or replace function wfo.fn_backfill_employee_auth_user_id(p_dry_run boolean default true)
returns table (employee_id uuid, organization_id bigint, app_user_id bigint, auth_user_id uuid, outcome text, reason text)
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_rel regclass := coalesce(to_regclass('admin.app_user'), to_regclass('admin.app_user_old'));
  v_cand text;
  v_ok text := $c$ c.current_auth is null and c.pid is not null and c.legacy_auth is not null and c.uid is not null and c.auth_deleted is null
                   and c.legacy_rows = 1 and coalesce(lower(c.legacy_email) = lower(c.auth_email), false) and not c.auth_conflict $c$;
begin
  if v_rel is null then
    raise exception 'The legacy profile table (admin.app_user / admin.app_user_old) does not exist.';
  end if;
  -- ⚠️ the legacy table is read for its Auth LINK only, and its name is resolved at run time (it may have been renamed).
  v_cand := format($q$
    select e.employee_id, e.organization_id, e.app_user_id, e.auth_user_id as current_auth, p.user_id as pid, p.auth_user_id as legacy_auth, p.email as legacy_email,
           (select count(*) from %1$s p2 where p2.auth_user_id = p.auth_user_id) as legacy_rows,
           u.id as uid, u.email as auth_email, u.deleted_at as auth_deleted,
           ( exists (select 1 from wfo.wfo_employee o where o.organization_id = e.organization_id and o.auth_user_id = p.auth_user_id and o.employee_id <> e.employee_id)
             or exists (select 1 from wfo.wfo_employee o2 join %1$s p3 on p3.user_id = o2.app_user_id
                        where o2.organization_id = e.organization_id and o2.employee_id <> e.employee_id and o2.auth_user_id is null and p3.auth_user_id = p.auth_user_id) ) as auth_conflict
    from wfo.wfo_employee e
    left join %1$s p on p.user_id = e.app_user_id
    left join auth.users u on u.id = p.auth_user_id
    where e.app_user_id is not null $q$, v_rel);

  return query execute
    'with c as (' || v_cand || ') select c.employee_id, c.organization_id, c.app_user_id, coalesce(c.current_auth, c.legacy_auth), '
    || $q$ case when c.current_auth is not null and c.legacy_auth is not distinct from c.current_auth then 'already_linked'
                when c.current_auth is not null then 'needs_review'
                when $q$ || v_ok || $q$ then case when $1 then 'would_backfill' else 'backfilled' end
                else 'not_migrated' end,
           case when c.current_auth is not null and c.legacy_auth is not distinct from c.current_auth then 'matches_the_legacy_mapping'
                when c.current_auth is not null then 'auth_user_id_differs_from_the_legacy_mapping'
                when c.pid is null then 'legacy_profile_missing'
                when c.legacy_auth is null then 'legacy_profile_has_no_auth_user_id'
                when c.uid is null or c.auth_deleted is not null then 'auth_user_missing_or_deleted'
                when c.legacy_rows > 1 then 'ambiguous_legacy_mapping'
                when not coalesce(lower(c.legacy_email) = lower(c.auth_email), false) then 'legacy_email_differs_from_auth_email'
                when c.auth_conflict then 'auth_user_already_linked_to_another_employee_in_this_organization'
                else 'trusted_legacy_mapping' end
       from c order by c.organization_id, c.employee_id $q$
    using p_dry_run;

  if not p_dry_run then
    execute 'with c as (' || v_cand || ') update wfo.wfo_employee e set auth_user_id = c.legacy_auth from c where e.employee_id = c.employee_id and ' || v_ok;
  end if;
end;
$function$;

-- ============================================================================================
-- PART C: THE ONE SELF-SERVICE PREDICATE
-- ============================================================================================
-- "this row belongs to MY employee record": the signed-in Auth UUID equals wfo_employee.auth_user_id, in the ACTIVE organization, not terminated. A
-- SECURITY DEFINER function so a policy on a child table can read wfo_employee without recursing through wfo_employee's own policies.
create or replace function wfo.fn_is_own_employee_record(p_organization_id bigint, p_employee_id uuid)
returns boolean
language sql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
  select p_organization_id is not null
     and p_organization_id = admin.fn_caller_organization_id()
     and exists (
       select 1 from wfo.wfo_employee e
       where e.organization_id = p_organization_id and e.employee_id = p_employee_id
         and e.auth_user_id = auth.uid() and e.employment_status <> 'terminated')
$function$;

-- ============================================================================================
-- PART D: ROW-LEVEL SECURITY -- rewritten IN PLACE (ALTER POLICY): no DROP, no window without protection
-- ============================================================================================
-- Each existing policy is ALTERed; a policy that does not exist yet is CREATEd (permissive, authenticated only). USING / WITH CHECK are given only where the
-- command allows them. All of them also pass through the two standing RESTRICTIVE policies (password-change guard, active organization).
create function pg_temp.upsert_policy(p_table text, p_name text, p_cmd text, p_using text, p_check text) returns text language plpgsql as $$
begin
  if exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = p_table and policyname = p_name) then
    execute format('alter policy %I on wfo.%I to authenticated%s%s', p_name, p_table,
      case when p_using is not null then ' using (' || p_using || ')' else '' end, case when p_check is not null then ' with check (' || p_check || ')' else '' end);
    return 'altered';
  end if;
  execute format('create policy %I on wfo.%I as permissive for %s to authenticated%s%s', p_name, p_table, p_cmd,
    case when p_using is not null then ' using (' || p_using || ')' else '' end, case when p_check is not null then ' with check (' || p_check || ')' else '' end);
  return 'created';
end $$;

do $$
declare
  own text := 'wfo.fn_is_own_employee_record(organization_id, employee_id)';
  r text;
begin
  -- the employee's OWN row
  r := pg_temp.upsert_policy('wfo_employee', 'wfo_employee_profile_select', 'select',
    'auth_user_id = auth.uid() and organization_id = (select admin.fn_caller_organization_id()) and employment_status <> ''terminated'' and admin.fn_has_interface_privilege_in_org(organization_id, array[''WFO_MY_PROFILE'']::text[], ''READ'')', null);
  -- contacts and addresses: read
  r := pg_temp.upsert_policy('wfo_employee_contact', 'wfo_employee_contact_self_select', 'select', own || ' and admin.fn_has_interface_privilege_in_org(organization_id, array[''WFO_MY_CONTACT'']::text[], ''READ'')', null);
  r := pg_temp.upsert_policy('wfo_employee_address', 'wfo_employee_address_self_select', 'select', own || ' and admin.fn_has_interface_privilege_in_org(organization_id, array[''WFO_MY_CONTACT'']::text[], ''READ'')', null);
  -- personal information: read (the self arm 130000 dropped)
  r := pg_temp.upsert_policy('wfo_employee_personal', 'wfo_employee_personal_self_select', 'select', own || ' and admin.fn_has_interface_privilege_in_org(organization_id, array[''WFO_MY_PERSONAL'']::text[], ''READ'')', null);
  -- skills: read, add unverified, change unverified -- and never verify
  r := pg_temp.upsert_policy('wfo_employee_skill', 'wfo_employee_skill_self_select', 'select', own || ' and admin.fn_has_interface_privilege_in_org(organization_id, array[''WFO_MY_SKILL'']::text[], ''READ'')', null);
  r := pg_temp.upsert_policy('wfo_employee_skill', 'wfo_employee_skill_self_insert', 'insert', null, 'is_verified = false and ' || own || ' and admin.fn_has_interface_privilege_in_org(organization_id, array[''WFO_MY_SKILL'']::text[], ''CREATE'')');
  r := pg_temp.upsert_policy('wfo_employee_skill', 'wfo_employee_skill_self_update', 'update', own || ' and is_verified = false and admin.fn_has_interface_privilege_in_org(organization_id, array[''WFO_MY_SKILL'']::text[], ''UPDATE'')',
    'is_verified = false and ' || own || ' and admin.fn_has_interface_privilege_in_org(organization_id, array[''WFO_MY_SKILL'']::text[], ''UPDATE'')');
  -- certifications: the same shape (the self arms 130000 dropped)
  r := pg_temp.upsert_policy('wfo_employee_certification', 'wfo_employee_certification_self_select', 'select', own || ' and admin.fn_has_interface_privilege_in_org(organization_id, array[''WFO_MY_CERTIFICATION'']::text[], ''READ'')', null);
  r := pg_temp.upsert_policy('wfo_employee_certification', 'wfo_employee_certification_self_insert', 'insert', null, 'is_verified = false and ' || own || ' and admin.fn_has_interface_privilege_in_org(organization_id, array[''WFO_MY_CERTIFICATION'']::text[], ''CREATE'')');
  r := pg_temp.upsert_policy('wfo_employee_certification', 'wfo_employee_certification_self_update', 'update', own || ' and is_verified = false and admin.fn_has_interface_privilege_in_org(organization_id, array[''WFO_MY_CERTIFICATION'']::text[], ''UPDATE'')',
    'is_verified = false and ' || own || ' and admin.fn_has_interface_privilege_in_org(organization_id, array[''WFO_MY_CERTIFICATION'']::text[], ''UPDATE'')');
  -- documents (resume metadata): read, add, change -- own rows only
  r := pg_temp.upsert_policy('wfo_employee_document', 'wfo_employee_document_self_select', 'select', own || ' and admin.fn_has_interface_privilege_in_org(organization_id, array[''WFO_MY_RESUME'']::text[], ''READ'')', null);
  r := pg_temp.upsert_policy('wfo_employee_document', 'wfo_employee_document_self_insert', 'insert', null, own || ' and admin.fn_has_interface_privilege_in_org(organization_id, array[''WFO_MY_RESUME'']::text[], ''CREATE'')');
  r := pg_temp.upsert_policy('wfo_employee_document', 'wfo_employee_document_self_update', 'update', own || ' and admin.fn_has_interface_privilege_in_org(organization_id, array[''WFO_MY_RESUME'']::text[], ''UPDATE'')',
    own || ' and admin.fn_has_interface_privilege_in_org(organization_id, array[''WFO_MY_RESUME'']::text[], ''UPDATE'')');
end $$;

-- ============================================================================================
-- PART E: STORAGE POLICIES -- rewritten in place; a folder is the caller's own employee_id, resolved from the Auth UUID in the ACTIVE organization
-- ============================================================================================
-- ALTER POLICY, never DROP: there is no instant in which the buckets are unprotected. `to authenticated` (the legacy policies were `public`). If this session may
-- not alter policies on storage.objects (it is owned by supabase_storage_admin) the migration STOPS -- it does not skip the storage layer and carry on.
do $$
begin
  execute $p$alter policy "employee manages own profile photo" on storage.objects to authenticated
    using (bucket_id = 'employee-profile-images' and (storage.foldername(name))[1] = (select wfo.fn_current_employee_id())::text)
    with check (bucket_id = 'employee-profile-images' and (storage.foldername(name))[1] = (select wfo.fn_current_employee_id())::text)$p$;
  execute $p$alter policy "employee manages own documents" on storage.objects to authenticated
    using (bucket_id = 'employee-documents' and (storage.foldername(name))[1] = (select wfo.fn_current_employee_id())::text)
    with check (bucket_id = 'employee-documents' and (storage.foldername(name))[1] = (select wfo.fn_current_employee_id())::text)$p$;
exception when insufficient_privilege then
  raise exception '20260930305000: this session may not alter policies on storage.objects. Run PART E from an account that owns it (supabase_storage_admin); the legacy storage policies were NOT changed and this migration is rolled back.';
end $$;

-- ============================================================================================
-- PART F: FUNCTIONS
-- ============================================================================================
-- wfo.fn_current_employee_id
create or replace function wfo.fn_current_employee_id()
returns uuid
language sql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
  select e.employee_id
  from wfo.wfo_employee e
  where e.auth_user_id = auth.uid()
    and e.organization_id = admin.fn_caller_organization_id()
    and e.employment_status <> 'terminated'
  order by e.created_at desc
  limit 1;
$function$;

-- wfo.fn_update_my_profile_photo
create or replace function wfo.fn_update_my_profile_photo(p_path text, p_updated_at timestamptz default now())
returns void
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_updated integer;
begin
  -- 305000: the caller is resolved from the SESSION (auth.uid()) and the employee from wfo_employee.auth_user_id in the ACTIVE organization -- no legacy id.
  if auth.uid() is null then
    raise exception 'Authentication is required.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;

  update wfo.wfo_employee
  set profile_image_path = p_path,
      profile_image_updated_at = p_updated_at
  where auth_user_id = auth.uid()
    and organization_id = admin.fn_caller_organization_id()
    and employment_status <> 'terminated';

  get diagnostics v_updated = row_count;
  if v_updated = 0 then
    raise exception 'No employee record is linked to the current session.';
  end if;
end;
$function$;

-- wfo.fn_create_employee_record
create or replace function wfo.fn_create_employee_record(
  p_organization_id bigint,
  p_auth_user_id uuid,
  p_app_user_id bigint,
  p_employee jsonb
)
returns uuid
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_id     uuid;
  v_state  text;
  v_type   text := coalesce(nullif(btrim(p_employee ->> 'employment_type'), ''), 'employee');
  v_status text := coalesce(nullif(btrim(p_employee ->> 'employment_status'), ''), 'active');
begin
  if p_organization_id is null or p_employee is null then
    raise exception 'An organization and employee details are required.' using errcode = '23514';
  end if;
  if coalesce(btrim(p_employee ->> 'first_name'), '') = '' or coalesce(btrim(p_employee ->> 'last_name'), '') = '' then
    raise exception 'First name and last name are required.' using errcode = '23514';
  end if;
  if coalesce(btrim(p_employee ->> 'work_email'), '') = '' then
    raise exception 'Work email is required.' using errcode = '23514';
  end if;
  if coalesce(btrim(p_employee ->> 'hire_date'), '') = '' then
    raise exception 'Hire date is required.' using errcode = '23514';
  end if;
  if nullif(btrim(coalesce(p_employee ->> 'work_location', '')), '') is not null then
    raise exception 'Work location text is retired: assign a work location record (work_location_id) instead.' using errcode = '23514';
  end if;
  if v_type not in ('employee', 'contractor', 'intern') then
    raise exception 'Unsupported employee type.' using errcode = '23514';
  end if;
  if v_status not in ('prospective', 'active', 'on_leave', 'on_notice', 'suspended') then
    raise exception 'Unsupported employment status for a new employee.' using errcode = '23514';
  end if;

  if p_auth_user_id is not null then
    select e.employee_id, e.employment_status into v_id, v_state
    from wfo.wfo_employee e
    where e.organization_id = p_organization_id and e.auth_user_id = p_auth_user_id
    order by (e.employment_status = 'terminated'), e.created_at desc
    limit 1;
    if v_id is not null then
      if v_state = 'terminated' then
        raise exception 'A terminated employee record already exists for this login in this organization.' using errcode = '23505';
      end if;
      return v_id;
    end if;
  end if;

  -- 305000: wfo_employee.app_user_id is READ-ONLY LEGACY. `p_app_user_id` stays in the signature so no caller breaks, but it is IGNORED: the employee is keyed
  -- by the Auth UUID alone, and a new row always has app_user_id = NULL (trg_wfo_employee_app_user_id_readonly refuses anything else).
  insert into wfo.wfo_employee (
    organization_id, auth_user_id, first_name, middle_name, last_name, preferred_name,
    work_email, work_phone, title, department_id, job_id, manager_employee_id,
    employment_type, employment_status, hire_date, work_location_id
  ) values (
    p_organization_id, p_auth_user_id,
    btrim(p_employee ->> 'first_name'), nullif(btrim(coalesce(p_employee ->> 'middle_name', '')), ''),
    btrim(p_employee ->> 'last_name'), nullif(btrim(coalesce(p_employee ->> 'preferred_name', '')), ''),
    btrim(p_employee ->> 'work_email'), nullif(btrim(coalesce(p_employee ->> 'work_phone', '')), ''),
    nullif(btrim(coalesce(p_employee ->> 'title', '')), ''),
    nullif(p_employee ->> 'department_id', '')::uuid, nullif(p_employee ->> 'job_id', '')::uuid,
    nullif(p_employee ->> 'manager_employee_id', '')::uuid,
    v_type, v_status, (p_employee ->> 'hire_date')::date,
    nullif(btrim(coalesce(p_employee ->> 'work_location_id', '')), '')::uuid
  ) returning employee_id into v_id;

  return v_id;
end;
$function$;

-- wfo.fn_provision_employee
create or replace function wfo.fn_provision_employee(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_caller   uuid := auth.uid();
  v_org      bigint := admin.fn_caller_organization_id();
  v_emp_json jsonb := p_payload -> 'employee';
  v_mode     text := coalesce(nullif(btrim(p_payload -> 'login' ->> 'mode'), ''), 'none');
  v_auth     uuid := nullif(p_payload -> 'login' ->> 'auth_user_id', '')::uuid;
  v_login    text := lower(btrim(coalesce(p_payload -> 'login' ->> 'login_email', '')));
  v_access   jsonb := coalesce(p_payload -> 'access', '[]'::jsonb);
  v_entry    record;
  v_profile  bigint;
  v_emp      uuid;
  v_emp_no   text;
  v_assign   jsonb;
  v_rows     integer;
  v_granted  integer := 0;
  v_actor    bigint;
  v_display  text;
  v_req      text := nullif(btrim(p_payload -> 'login' ->> 'request_id'), '');
  v_emp_id   uuid := nullif(p_payload ->> 'employee_id', '')::uuid;
  v_found    record;
  v_client   uuid := nullif(p_payload ->> 'client_request_id', '')::uuid;
  v_replay   record;
begin
  if v_caller is null or v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  -- 305000: CONVERSION IS RETIRED. There is no way to turn an existing login into an employee through the database any more: a person is created as an
  -- employee and a login together (mode 'new'), or given a login later (mode 'add'); an employee with no login is mode 'none'.
  if v_mode = 'existing' then
    raise exception 'Converting an existing login is retired. Use New Employee (with a login) or Add Login for an existing employee.' using errcode = '0A000';
  end if;
  if v_mode not in ('none', 'new', 'add') then
    raise exception 'Unsupported login mode.' using errcode = '23514';
  end if;
  if not wfo.fn_can_provision_employee(v_mode <> 'none') then
    raise exception 'Not authorized to create an employee%.', case when v_mode <> 'none' then ' with an application login' else '' end
      using errcode = '42501';
  end if;
  -- IDEMPOTENCY (300000): the browser sends one client_request_id per submission attempt. A REPLAY of a request that already created an
  -- employee returns that employee ('none') or is refused ('new': the Edge Function has just minted an account and deletes it) -- never a duplicate.
  if v_client is not null and v_mode <> 'add' then
    select e.employee_id, e.employee_number, e.auth_user_id into v_replay
    from wfo.wfo_employee e where e.organization_id = v_org and e.creation_request_id = v_client;
    if found then
      if v_mode = 'none' then
        return jsonb_build_object('employee_id', v_replay.employee_id, 'employee_number', v_replay.employee_number,
          'login_mode', case when v_replay.auth_user_id is null then 'none' else 'new' end,
          'auth_user_id', v_replay.auth_user_id, 'roles_granted', 0, 'replayed', true);
      end if;
      raise exception 'This request was already processed.' using errcode = '23505';
    end if;
  end if;
  if v_mode = 'add' and v_emp_id is null then
    raise exception 'An employee is required.' using errcode = '23514';
  end if;
  if v_mode <> 'add' and v_emp_json is null then
    raise exception 'Employee details are required.' using errcode = '23514';
  end if;
  if v_mode = 'none' and jsonb_array_length(v_access) > 0 then
    raise exception 'Application roles require an application login.' using errcode = '23514';
  end if;
  if v_mode <> 'none' and v_auth is null then
    raise exception 'A login identity is required.' using errcode = '23514';
  end if;
  v_actor := admin.fn_legacy_user_id_for(v_caller);

  -- ── ORGANIZATION ISOLATION, checked BEFORE anything is written ──
  for v_entry in
    select distinct (e ->> 'application_id')::bigint as application_id, (e ->> 'role_id')::bigint as role_id
    from jsonb_array_elements(v_access) e
  loop
    if v_entry.application_id is null or v_entry.role_id is null then
      raise exception 'Every access entry needs an application and a role.' using errcode = '23514';
    end if;
    if not admin.fn_effective_organization_application(v_org, v_entry.application_id) then
      raise exception 'Application % is not provisioned to this organization.', v_entry.application_id using errcode = '42501';
    end if;
    if not exists (
      select 1 from admin.role r
      join admin.role_application ra on ra.role_id = r.role_id and ra.application_id = v_entry.application_id and ra.status = true
      where r.role_id = v_entry.role_id and r.status = true and r.role_code <> 'ADMIN'
        and (r.organization_id = v_org or (r.organization_id is null and r.org_assignable))
    ) then
      raise exception 'Role % cannot be assigned for application % in this organization.', v_entry.role_id, v_entry.application_id using errcode = '42501';
    end if;
    if not exists (select 1 from admin.organization_role oro where oro.organization_id = v_org and oro.role_id = v_entry.role_id and oro.status = true) then
      raise exception 'Role % is not enabled for this organization.', v_entry.role_id using errcode = '42501';
    end if;
    if not admin.fn_role_within_caller_authority(v_entry.role_id, v_org) then
      raise exception 'Role % is beyond your own authority and cannot be granted.', v_entry.role_id using errcode = '42501';
    end if;
  end loop;

  -- ── LOGIN ──
  if v_mode = 'new' then
    if v_login = '' then
      raise exception 'A login email is required.' using errcode = '23514';
    end if;
    -- PROVENANCE (270000): only an Auth user the provision-employee Edge Function minted for THIS call, for THIS caller,
    -- moments ago and still unlinked. A crafted call cannot adopt an arbitrary existing Auth user.
    perform wfo.fn_assert_login_provenance(v_auth, v_req);
    if exists (select 1 from admin.app_user au where au.auth_user_id = v_auth) then
      raise exception 'That login identity is already linked to an app user.' using errcode = '23505';
    end if;
    v_display := coalesce(nullif(btrim(coalesce(v_emp_json ->> 'preferred_name', '')), ''), btrim(coalesce(v_emp_json ->> 'first_name', '') || ' ' || coalesce(v_emp_json ->> 'last_name', '')));
    v_profile := admin.fn_create_login_profile(
      v_auth, v_org, v_login, v_emp_json ->> 'work_email', v_emp_json ->> 'work_email',
      v_display, v_emp_json ->> 'first_name', v_emp_json ->> 'last_name', v_emp_json ->> 'work_phone', 'ACTIVE'
    );
  elsif v_mode = 'add' then
    -- Add Login: the employee record is PRESERVED (locked, never duplicated) and the freshly minted identity is linked to
    -- it. The employee must belong to the caller's ACTIVE organization, have no login yet and not be terminated.
    if v_login = '' then
      raise exception 'A login email is required.' using errcode = '23514';
    end if;
    select e.employee_id, e.auth_user_id, e.app_user_id, e.employment_status, e.first_name, e.last_name, e.preferred_name, e.work_email, e.work_phone
      into v_found
    from wfo.wfo_employee e
    where e.employee_id = v_emp_id and e.organization_id = v_org
    for update;
    if not found then
      raise exception 'Employee not found in this organization.' using errcode = 'P0002';
    end if;
    if v_found.auth_user_id is not null or v_found.app_user_id is not null then
      raise exception 'That employee already has a login.' using errcode = '23505';
    end if;
    if v_found.employment_status = 'terminated' then
      raise exception 'A terminated employee cannot be given a login.' using errcode = '23514';
    end if;
    perform wfo.fn_assert_login_provenance(v_auth, v_req);
    if exists (select 1 from admin.app_user au where au.auth_user_id = v_auth) then
      raise exception 'That login identity is already linked to an app user.' using errcode = '23505';
    end if;
    v_display := coalesce(nullif(btrim(coalesce(v_found.preferred_name, '')), ''), btrim(v_found.first_name || ' ' || v_found.last_name));
    v_profile := admin.fn_create_login_profile(
      v_auth, v_org, v_login, v_found.work_email, v_found.work_email,
      v_display, v_found.first_name, v_found.last_name, v_found.work_phone, 'ACTIVE'
    );
  end if;

  -- ── EMPLOYEE ──
  if v_mode = 'add' then
    -- 305000: ONLY the Auth UUID is written. The employee keeps its own employee_id; app_user_id is read-only legacy and is never set here.
    update wfo.wfo_employee set auth_user_id = v_auth where employee_id = v_emp_id and organization_id = v_org;
    v_emp := v_emp_id;
  else
    v_emp := wfo.fn_create_employee_record(v_org, case when v_mode = 'none' then null else v_auth end, null::bigint, v_emp_json);   -- 305000: no legacy id
    -- 300000: personal information, contacts and addresses, in the SAME transaction (a refusal rolls the employee back with them)
    perform wfo.fn_write_employee_profile(v_org, v_emp, p_payload);
    if v_client is not null then
      update wfo.wfo_employee set creation_request_id = v_client where employee_id = v_emp and organization_id = v_org;
    end if;
  end if;
  select e.employee_number into v_emp_no from wfo.wfo_employee e where e.employee_id = v_emp;

  -- ── ROLES, through the one materialization routine; every requested role must actually exist afterwards ──
  for v_entry in
    select distinct (e ->> 'application_id')::bigint as application_id, (e ->> 'role_id')::bigint as role_id
    from jsonb_array_elements(v_access) e order by 1, 2
  loop
    v_assign := wfo.fn_materialize_employee_role(v_auth, v_org, v_entry.role_id);
    v_rows := coalesce((v_assign ->> 'rows_created')::integer, 0);
    if v_rows > 0 then
      insert into admin.access_change_audit
        (action, actor_user_id, target_user_id, actor_auth_user_id, target_auth_user_id, organization_id, role_id,
         previous_role_ids, resulting_role_ids, rows_created)
      values ('ASSIGN', v_actor, v_profile, v_caller, v_auth, v_org, v_entry.role_id, '{}', array[v_entry.role_id], v_rows);
    end if;
    if not exists (select 1 from admin.user_role ur where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.role_id = v_entry.role_id and ur.status = true) then
      raise exception 'Role % could not be granted for application %.', v_entry.role_id, v_entry.application_id;
    end if;
    v_granted := v_granted + 1;
  end loop;

  -- ── THE CREATOR'S PASSWORD IS ALREADY SET (270000) -- so its WFO-scoped authority is decided HERE, in the transaction ──
  -- Keep the 303000 authorization boundary: employee provisioning is checked inside this organization against WFO authority.
  -- Do not route this through the Administration Hub credential-reset gate; a WFO administrator does not need Hub APP_USERS access.
  if v_mode in ('new', 'add') then
    if not wfo.fn_can_provision_employee_login(v_auth, v_org) then
      raise exception 'You cannot create this login: its access would equal or exceed your own, or you may not manage users in this organization.' using errcode = '42501';
    end if;
    insert into admin.user_activation_event (app_user_id, event_type, metadata)
    values (v_profile, 'PASSWORD_SET_BY_ADMIN', jsonb_build_object(
      'actor_user_id', v_actor, 'actor_auth_user_id', v_caller, 'must_change_password', true, 'via', 'provision-employee', 'request_id', v_req));
  end if;

  return jsonb_build_object(
    'employee_id', v_emp,
    'employee_number', v_emp_no,
    'login_mode', v_mode,
    'auth_user_id', case when v_mode = 'none' then null else v_auth end,
    'roles_granted', v_granted
  );
end;
$function$;

-- admin.fn_provision_app_user_from_request
create or replace function admin.fn_provision_app_user_from_request(p_request_id bigint, p_auth_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_caller   uuid := auth.uid();
  v_actor    bigint;
  v_row      admin.user_creation_request;
  v_login    text;
  v_user     bigint;
  v_org      record;
  v_assign   jsonb;
  v_rows     integer;
  v_roles    integer := 0;
  v_linked   boolean := false;
begin
  if v_caller is null then
    raise exception 'Authentication is required.';
  end if;
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may provision an App User from a request.' using errcode = '42501';
  end if;
  if p_request_id is null or p_auth_user_id is null then
    raise exception 'A request and a login identity are required.' using errcode = '23514';
  end if;
  v_actor := admin.fn_legacy_user_id_for(v_caller);

  select * into v_row from admin.user_creation_request where user_creation_request_id = p_request_id for update;
  if not found then
    raise exception 'User creation request % was not found.', p_request_id;
  end if;
  if v_row.status <> 'Approved' then
    raise exception 'Only an Approved request can be provisioned (this one is %).', v_row.status;
  end if;

  v_login := lower(coalesce(nullif(btrim(v_row.work_email), ''), v_row.personal_email));
  if exists (select 1 from admin.app_user au where au.auth_user_id = p_auth_user_id) then
    raise exception 'That login identity is already linked to an app user.' using errcode = '23505';
  end if;

  -- 1 + 2: profile WITH its Auth UUID, and the ACTIVE PRIMARY membership -- one helper, one place. The helper
  --        also proves the Auth user exists, is active, and carries THIS request's login email.
  v_user := admin.fn_create_login_profile(
    p_auth_user_id, v_row.requested_organization_id, v_login, v_row.personal_email, v_row.work_email,
    v_row.display_name, v_row.first_name, v_row.last_name, v_row.phone, 'PENDING_ACTIVATION'
  );

  -- 3: roles. The request's assignments (organization + role pairs); a request without assignment rows falls
  --    back to its single requested role. Further organizations need a (non-primary) membership first.
  for v_org in
    select x.organization_id, x.role_id from (
      select s.organization_id, s.role_id from admin.user_creation_request_assignment s
       where s.user_creation_request_id = p_request_id and s.status = true
      union
      select v_row.requested_organization_id, v_row.requested_role_id where v_row.requested_role_id is not null
    ) x order by (x.organization_id <> v_row.requested_organization_id), x.organization_id, x.role_id
  loop
    if v_org.organization_id <> v_row.requested_organization_id then
      insert into admin.user_organization as uo (user_id, auth_user_id, organization_id, is_primary, status)
      values (v_user, p_auth_user_id, v_org.organization_id, false, true)
      on conflict (user_id, organization_id) do update set status = true
      where uo.status is distinct from true;
    end if;
    v_assign := admin.fn_assign_access(array[v_user], array[v_org.organization_id], v_org.role_id);
    v_rows := coalesce((v_assign ->> 'rows_created')::integer, 0);
    if v_rows > 0 then
      insert into admin.access_change_audit
        (action, actor_user_id, target_user_id, actor_auth_user_id, target_auth_user_id, organization_id, role_id,
         previous_role_ids, resulting_role_ids, rows_created)
      values ('ASSIGN', v_actor, v_user, v_caller, p_auth_user_id, v_org.organization_id, v_org.role_id, '{}', array[v_org.role_id], v_rows);
    end if;
    if not exists (select 1 from admin.user_role ur where ur.auth_user_id = p_auth_user_id and ur.organization_id = v_org.organization_id and ur.role_id = v_org.role_id and ur.status = true) then
      raise exception 'A requested role could not be granted.';
    end if;
    v_roles := v_roles + 1;
  end loop;

  -- 4: the requesting employee is LINKED, and a failure to link is a failure of the whole provisioning (the old
  --    code skipped silently when the employee was already linked or in another organization).
  if v_row.requesting_employee_id is not null then
    -- 305000: the link is the AUTH UUID only. wfo_employee.app_user_id is read-only legacy and is no longer written by request provisioning.
    update wfo.wfo_employee
       set auth_user_id = p_auth_user_id
     where employee_id = v_row.requesting_employee_id
       and organization_id = v_row.requested_organization_id
       and app_user_id is null
       and auth_user_id is null;
    if not found then
      raise exception 'The requesting employee was not found, belongs to a different organization, or already has a linked login.';
    end if;
    v_linked := true;
  end if;

  -- 5: only now is the request Provisioned.
  update admin.user_creation_request
     set status = 'Provisioned', provisioned_by_user_id = v_actor, provisioned_by_auth_user_id = v_caller,
         provisioned_at = now(), created_app_user_id = v_user
   where user_creation_request_id = p_request_id;

  return jsonb_build_object(
    'app_user_id', v_user,
    'email', v_login,
    'organization_id', v_row.requested_organization_id,
    'roles_granted', v_roles,
    'employee_linked', v_linked
  );
end;
$function$;

-- RETIRED: refusing stubs. They keep their names and signatures so a stale caller gets a clear message instead of a 404, and they read and write NOTHING.
-- wfo.fn_hire_employee
create or replace function wfo.fn_hire_employee(p_payload jsonb)
returns uuid
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
begin
  raise exception 'wfo.fn_hire_employee is retired: a person is created as an employee together with a login (New Employee), or given a login later (Add Login). Nothing links, converts or requests a login by numeric id.' using errcode = '0A000';
end;
$function$;

-- wfo.fn_link_employee_login
create or replace function wfo.fn_link_employee_login(p_employee_id uuid, p_user_id bigint)
returns void
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
begin
  raise exception 'wfo.fn_link_employee_login is retired: a person is created as an employee together with a login (New Employee), or given a login later (Add Login). Nothing links, converts or requests a login by numeric id.' using errcode = '0A000';
end;
$function$;

-- wfo.fn_eligible_app_users_for_employee
create or replace function wfo.fn_eligible_app_users_for_employee(p_search text default null)
returns table (user_id bigint, email text, display_name text)
language plpgsql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
begin
  raise exception 'wfo.fn_eligible_app_users_for_employee is retired: a person is created as an employee together with a login (New Employee), or given a login later (Add Login). Nothing links, converts or requests a login by numeric id.' using errcode = '0A000';
end;
$function$;

-- wfo.fn_request_employee_login
create or replace function wfo.fn_request_employee_login(p_employee_id uuid, p_application_id bigint, p_role_id bigint)
returns bigint
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
begin
  raise exception 'wfo.fn_request_employee_login is retired: a person is created as an employee together with a login (New Employee), or given a login later (Add Login). Nothing links, converts or requests a login by numeric id.' using errcode = '0A000';
end;
$function$;

-- ============================================================================================
-- PART G: app_user_id IS READ-ONLY
-- ============================================================================================
create or replace function wfo.fn_wfo_employee_app_user_id_readonly()
returns trigger
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
begin
  if tg_op = 'INSERT' then
    if new.app_user_id is not null then
      raise exception 'wfo_employee.app_user_id is a read-only legacy column: a new employee is identified by auth_user_id (or has no login). It cannot be set.' using errcode = '23514';
    end if;
  elsif new.app_user_id is distinct from old.app_user_id then
    raise exception 'wfo_employee.app_user_id is a read-only legacy column and cannot be changed.' using errcode = '23514';
  end if;
  return new;
end;
$function$;
-- A maintenance migration that retires the column disables or drops this trigger explicitly; nothing else can get past it.
drop trigger if exists trg_wfo_employee_app_user_id_readonly on wfo.wfo_employee;
create trigger trg_wfo_employee_app_user_id_readonly
before insert or update of app_user_id on wfo.wfo_employee
for each row execute function wfo.fn_wfo_employee_app_user_id_readonly();

-- ============================================================================================
-- PART H: EXPLICIT REVOKE / GRANT
-- ============================================================================================
revoke all on function wfo.fn_backfill_employee_auth_user_id(boolean)                from public, anon, authenticated, service_role;
revoke all on function wfo.fn_is_own_employee_record(bigint, uuid)                   from public, anon, authenticated, service_role;
revoke all on function wfo.fn_wfo_employee_app_user_id_readonly()                    from public, anon, authenticated, service_role;
revoke all on function wfo.fn_create_employee_record(bigint, uuid, bigint, jsonb)    from public, anon, authenticated, service_role;
revoke all on function wfo.fn_materialize_employee_role(uuid, bigint, bigint)       from public, anon, authenticated, service_role;
revoke all on function wfo.fn_employee_access_within_caller_authority(uuid, bigint) from public, anon, authenticated, service_role;
revoke all on function wfo.fn_current_employee_id()                                  from public, anon, authenticated, service_role;
revoke all on function wfo.fn_update_my_profile_photo(text, timestamptz)             from public, anon, authenticated, service_role;
revoke all on function wfo.fn_provision_employee(jsonb)                              from public, anon, authenticated, service_role;
revoke all on function admin.fn_provision_app_user_from_request(bigint, uuid)        from public, anon, authenticated, service_role;
revoke all on function wfo.fn_hire_employee(jsonb)                                   from public, anon, authenticated, service_role;
revoke all on function wfo.fn_link_employee_login(uuid, bigint)                      from public, anon, authenticated, service_role;
revoke all on function wfo.fn_eligible_app_users_for_employee(text)                  from public, anon, authenticated, service_role;
revoke all on function wfo.fn_request_employee_login(uuid, bigint, bigint)           from public, anon, authenticated, service_role;
grant execute on function wfo.fn_backfill_employee_auth_user_id(boolean)             to postgres;
grant execute on function wfo.fn_wfo_employee_app_user_id_readonly()                 to postgres;
grant execute on function wfo.fn_create_employee_record(bigint, uuid, bigint, jsonb) to postgres;
grant execute on function wfo.fn_materialize_employee_role(uuid, bigint, bigint)    to postgres;
grant execute on function wfo.fn_employee_access_within_caller_authority(uuid, bigint) to postgres;
-- the request role evaluates policies and storage rules, and calls these
grant execute on function wfo.fn_is_own_employee_record(bigint, uuid)                to authenticated, postgres;
grant execute on function wfo.fn_current_employee_id()                               to authenticated, postgres;
grant execute on function wfo.fn_update_my_profile_photo(text, timestamptz)          to authenticated, postgres;
grant execute on function wfo.fn_provision_employee(jsonb)                           to authenticated, postgres;
grant execute on function admin.fn_provision_app_user_from_request(bigint, uuid)     to authenticated, postgres;
-- the retired stubs stay callable by a signed-in caller only, to say so
grant execute on function wfo.fn_hire_employee(jsonb)                                to authenticated, postgres;
grant execute on function wfo.fn_link_employee_login(uuid, bigint)                   to authenticated, postgres;
grant execute on function wfo.fn_eligible_app_users_for_employee(text)               to authenticated, postgres;
grant execute on function wfo.fn_request_employee_login(uuid, bigint, bigint)        to authenticated, postgres;

-- ============================================================================================
-- PART I: THE BACKFILL, RUN ONCE FOR REAL, AND REPORTED
-- ============================================================================================
do $$
declare r record; v_counts jsonb := '{}'::jsonb; v_key text;
begin
  for r in select * from wfo.fn_backfill_employee_auth_user_id(false) loop
    v_key := r.outcome || ':' || r.reason;
    v_counts := jsonb_set(v_counts, array[v_key], to_jsonb(coalesce((v_counts ->> v_key)::integer, 0) + 1));
    if r.outcome in ('not_migrated', 'needs_review') then
      raise notice '20260930305000: employee % (organization %) NOT linked: %.', r.employee_id, r.organization_id, r.reason;
    end if;
  end loop;
  raise notice '20260930305000: employee Auth UUID backfill outcomes = %', v_counts;
end $$;

-- ============================================================================================
-- PART J: POST-CONDITIONS -- rolled back with the transaction if any is false
-- ============================================================================================
do $$
declare v_bad text; v_fn text; v_role text;
begin
  -- 1. no wfo or storage policy still names a legacy identity
  select string_agg(schemaname || '.' || tablename || ':' || policyname, ', ') into v_bad from pg_policies
   where (schemaname = 'wfo' or (schemaname = 'storage' and tablename = 'objects'))
     and (coalesce(qual, '') || ' ' || coalesce(with_check, '')) ~ 'app_user_id|fn_caller_user_id|fn_is_active_app_user';
  if v_bad is not null then
    raise exception 'Post-condition failed: legacy identity still in policy: %', v_bad;
  end if;
  -- 2. NO function in any application schema writes wfo_employee.app_user_id (INSERT column list, or a SET clause)
  select string_agg(n.nspname || '.' || p.proname, ', ') into v_bad
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname in ('admin', 'wfo', 'mfin', 'public', 'app_audit') and p.prokind in ('f', 'p')
    and ( p.prosrc ~* 'insert\s+into\s+(wfo\.)?wfo_employee\s*\([^)]*\mapp_user_id\M'
          or exists (select 1 from regexp_matches(p.prosrc, 'update\s+(?:wfo\.)?wfo_employee\s+(?:as\s+\w+\s+)?set\s+(.*?)(?:\swhere\s|\sfrom\s|\sreturning\s|;)', 'gi') m where m[1] ~* '\mapp_user_id\s*=') );
  if v_bad is not null then
    raise exception 'Post-condition failed: a function still writes wfo_employee.app_user_id: %', v_bad;
  end if;
  -- 3. the four retired functions read and write no employee or profile table, and are not open to anon / public / service_role
  foreach v_fn in array array['wfo.fn_hire_employee(jsonb)', 'wfo.fn_link_employee_login(uuid,bigint)', 'wfo.fn_eligible_app_users_for_employee(text)', 'wfo.fn_request_employee_login(uuid,bigint,bigint)'] loop
    if (select prosrc from pg_proc where oid = v_fn::regprocedure) ~* 'wfo_employee|app_user' or position('0A000' in (select prosrc from pg_proc where oid = v_fn::regprocedure)) = 0 and position('is retired' in (select prosrc from pg_proc where oid = v_fn::regprocedure)) = 0 then
      raise exception 'Post-condition failed: % is not a refusing stub.', v_fn;
    end if;
    foreach v_role in array array['public', 'anon', 'service_role'] loop
      if has_function_privilege(v_role, v_fn::regprocedure, 'EXECUTE') then
        raise exception 'Post-condition failed: % can EXECUTE the retired function %.', v_role, v_fn;
      end if;
    end loop;
  end loop;
  -- 4. the identity model's constraints and guard exist
  if not exists (select 1 from pg_indexes where schemaname = 'wfo' and tablename = 'wfo_employee' and indexname = 'wfo_employee_auth_user_id_key' and indexdef ~ 'UNIQUE' and indexdef ~ 'auth_user_id IS NOT NULL') then
    raise exception 'Post-condition failed: the partial unique index on (organization_id, auth_user_id) is missing.';
  end if;
  if not exists (select 1 from pg_constraint c where c.conrelid = 'wfo.wfo_employee'::regclass and c.contype = 'f' and c.confrelid = 'auth.users'::regclass) then
    raise exception 'Post-condition failed: wfo_employee.auth_user_id has no foreign key to auth.users.';
  end if;
  if not exists (select 1 from pg_trigger t where t.tgrelid = 'wfo.wfo_employee'::regclass and t.tgname = 'trg_wfo_employee_app_user_id_readonly' and not t.tgisinternal and t.tgenabled = 'O') then
    raise exception 'Post-condition failed: the app_user_id read-only trigger is missing or disabled.';
  end if;
  -- 5. app_user_id and its foreign key are intact (this migration keeps them)
  if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee' and column_name = 'app_user_id')
     or not exists (select 1 from pg_constraint c where c.conrelid = 'wfo.wfo_employee'::regclass and c.contype = 'f' and c.confrelid <> 'auth.users'::regclass
                    and (select a.attname from pg_attribute a where a.attrelid = c.conrelid and a.attnum = c.conkey[1]) = 'app_user_id') then
    raise exception 'Post-condition failed: wfo_employee.app_user_id or its foreign key is missing (this migration must leave them intact).';
  end if;
  -- 6. the storage policies are Auth-UUID keyed and for authenticated only
  if exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname in ('employee manages own profile photo', 'employee manages own documents')
             and (roles <> array['authenticated']::name[] or (coalesce(qual, '') || coalesce(with_check, '')) !~ 'fn_current_employee_id')) then
    raise exception 'Post-condition failed: a storage policy was not rewritten.';
  end if;
  -- 7. 305000 must preserve 303000's WFO-only login authorization boundary and must not route role grants through the Hub-only entry point.
  if exists (select 1 from pg_proc p where p.oid = to_regprocedure('wfo.fn_provision_employee(jsonb)') and p.prosrc like '%fn_can_reset_user_credentials%')
     or not exists (select 1 from pg_proc p where p.oid = to_regprocedure('wfo.fn_provision_employee(jsonb)') and p.prosrc like '%fn_can_provision_employee_login(v_auth, v_org)%')
     or exists (select 1 from pg_proc p where p.oid = to_regprocedure('wfo.fn_provision_employee(jsonb)') and p.prosrc like '%admin.fn_assign_access%')
     or not exists (select 1 from pg_proc p where p.oid = to_regprocedure('wfo.fn_provision_employee(jsonb)') and p.prosrc like '%wfo.fn_materialize_employee_role(v_auth, v_org, v_entry.role_id)%') then
    raise exception 'Post-condition failed: wfo.fn_provision_employee lost its WFO-scoped authorization or role materialization path.';
  end if;
  if to_regprocedure('wfo.fn_materialize_employee_role(uuid,bigint,bigint)') is null
     or has_function_privilege('authenticated', 'wfo.fn_materialize_employee_role(uuid,bigint,bigint)', 'EXECUTE')
     or has_function_privilege('anon', 'wfo.fn_materialize_employee_role(uuid,bigint,bigint)', 'EXECUTE')
     or has_function_privilege('service_role', 'wfo.fn_materialize_employee_role(uuid,bigint,bigint)', 'EXECUTE') then
    raise exception 'Post-condition failed: the internal WFO role materializer is missing or externally executable.';
  end if;
  if exists (select 1 from pg_proc p where p.oid = to_regprocedure('wfo.fn_grant_employee_role(uuid,bigint,bigint)') and (p.prosrc like '%admin.fn_assign_access%' or p.prosrc like '%admin.fn_can_reset_user_credentials%'))
     or not exists (select 1 from pg_proc p where p.oid = to_regprocedure('wfo.fn_grant_employee_role(uuid,bigint,bigint)') and p.prosrc like '%wfo.fn_materialize_employee_role(v_auth, v_org, p_role_id)%' and p.prosrc like '%wfo.fn_employee_access_within_caller_authority(v_auth, v_org)%') then
    raise exception 'Post-condition failed: wfo.fn_grant_employee_role lost its WFO-scoped authorization path.';
  end if;
  if has_function_privilege('authenticated', 'wfo.fn_employee_access_within_caller_authority(uuid,bigint)', 'EXECUTE')
     or has_function_privilege('anon', 'wfo.fn_employee_access_within_caller_authority(uuid,bigint)', 'EXECUTE')
     or has_function_privilege('service_role', 'wfo.fn_employee_access_within_caller_authority(uuid,bigint)', 'EXECUTE') then
    raise exception 'Post-condition failed: the WFO dominance helper is externally executable.';
  end if;
end $$;

commit;
