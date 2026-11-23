-- Druthion One -- behaviour suite for migrations 20261006120000 (Administration directory scope), 20261006130000 (wfo.fn_update_employee) and
-- 20261006140000 (role convergence + default personas).
--
-- ⚠️ NOT YET EXECUTED. All three migrations are unapplied and this file is only syntax-checked (pglast). Run it on a scratch copy AFTER all three
--    are applied; never on production. It creates a few rows and ROLLS EVERYTHING BACK.
--    psql "$REH_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/directory_update_roles_20261006_test.sql
-- SESSIONS: pg_temp.as_user() sets request.jwt.claims + `role authenticated`; PostgREST's pre-request hook and the 8 s timeout are NOT reproduced.
-- Live context (admin.user_context) is simulated by writing the row as postgres before switching role.

begin;
create temporary table _t (name text, passed boolean, detail text) on commit drop;
create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void language sql as $$ insert into _t values (p_name, coalesce(p_passed,false), p_detail) $$;
create function pg_temp.as_user(p_uid uuid) returns void language plpgsql as $$
begin perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated')::text, true); set local role authenticated; end $$;

-- ── A. ROOT has no automatic administrator role; DTS_CORE_ADMIN stays a template ──────────────────────────────────────────────────────────
select pg_temp.chk('A.1 ROOT default_admin_role_code is NULL', (select default_admin_role_code is null from admin.application where application_code='ROOT'));
select pg_temp.chk('A.2 DTS_CORE_ADMIN still exists as a global template', exists (select 1 from admin.role where role_code='DTS_CORE_ADMIN' and organization_id is null and status));
select pg_temp.chk('A.3 global ADMIN is untouched (role_id 1, protected, not assignable)', exists (select 1 from admin.role where role_id=1 and role_code='ADMIN' and organization_id is null and is_platform_protected and not org_assignable));

-- ── B. persona matrices ──────────────────────────────────────────────────────────────────────────────────────────────────────────────
select pg_temp.chk('B.1 EMPLOYEE, HRMANAGER, HRADMIN carry role_application WFO', (
  select count(*) = 3 from admin.role r join admin.role_application ra on ra.role_id=r.role_id and ra.status join admin.application a on a.application_id=ra.application_id and a.application_code='WFO'
  where r.role_code in ('EMPLOYEE','HRMANAGER','HRADMIN') and r.organization_id is null));
select pg_temp.chk('B.2 EMPLOYEE can read and update its own profile but cannot touch the employee directory', (
  select bool_and(ok) from (
    select exists (select 1 from admin.role_interface_privilege p join admin.role r on r.role_id=p.role_id and r.role_code='EMPLOYEE' join admin.application_interface ai on ai.interface_id=p.interface_id and ai.interface_code='WFO_MY_PROFILE' join admin.privilege pr on pr.privilege_id=p.privilege_id and pr.privilege_code='UPDATE' where p.status and p.effect='ALLOW') as ok
    union all
    select not exists (select 1 from admin.role_interface_privilege p join admin.role r on r.role_id=p.role_id and r.role_code='EMPLOYEE' join admin.application_interface ai on ai.interface_id=p.interface_id where p.status and ai.interface_code in ('WFO_HR_EMPLOYEE','WFO_HR_EMP_COMPENSATION','WFO_HR_EMP_LOGIN','WFO_HR_DOC_COMPLIANCE')) ) x));
select pg_temp.chk('B.3 HRMANAGER holds no HR employee-directory or document-compliance access', not exists (
  select 1 from admin.role_interface_privilege p join admin.role r on r.role_id=p.role_id and r.role_code='HRMANAGER' join admin.application_interface ai on ai.interface_id=p.interface_id
  where p.status and ai.interface_code in ('WFO_HR_EMPLOYEE','WFO_HR_DOC_COMPLIANCE','WFO_HR_EMP_COMPENSATION')));
select pg_temp.chk('B.4 HRADMIN holds no FULL_ACCESS and no ATS / My-Workspace / Team interface', not exists (
  select 1 from admin.role_interface_privilege p join admin.role r on r.role_id=p.role_id and r.role_code='HRADMIN' join admin.application_interface ai on ai.interface_id=p.interface_id join admin.privilege pr on pr.privilege_id=p.privilege_id
  where p.status and (pr.privilege_code='FULL_ACCESS' or ai.interface_code like 'WFO_ATS_%' or ai.interface_code like 'WFO_MY_%' or ai.interface_code like 'WFO_TEAM_%')));
select pg_temp.chk('B.5 no DEFERred interface is granted to a persona', not exists (
  select 1 from admin.role_interface_privilege p join admin.role r on r.role_id=p.role_id and r.role_code in ('HRMANAGER','HRADMIN') join admin.application_interface ai on ai.interface_id=p.interface_id
  where p.status and ai.interface_code in ('WFO_TEAM_LEAVE','WFO_HR_LEAVE','WFO_CFG_LEAVE_TYPE','WFO_CFG_HOLIDAY','WFO_CFG_CODELIST')));
select pg_temp.chk('B.6 no standard role references an interface outside its own application', not exists (
  select 1 from admin.role r join admin.role_interface_privilege p on p.role_id=r.role_id and p.status join admin.application_interface ai on ai.interface_id=p.interface_id
  where r.role_code not in ('ADMIN','PLATFORM_ADMINISTRATOR') and ai.application_id <> r.application_id));
select pg_temp.chk('B.7 application administrators keep full access to their OWN application only', (
  select bool_and(n = 1) from (select r.role_code, count(distinct ai.application_id) n from admin.role r join admin.role_interface_privilege p on p.role_id=r.role_id and p.status
    join admin.application_interface ai on ai.interface_id=p.interface_id where r.role_code in ('WFO_ADMIN','MFIN_ADMIN','DRUTHIAI_ADMIN') and r.organization_id is null group by 1) z));

-- ── C. Administration directory: exact organization, no dependence on the active application, explicit platform mode ─────────────────────
do $$ declare v_admin uuid; v_orgadmin uuid; v_org bigint; v_n int; v_child_n int; v_hint text; v_err text; begin
  -- an organization administrator (ORG_ADMIN, global template) whose organization HAS a child organization with its own administrator
  select ur.auth_user_id, ur.organization_id into v_orgadmin, v_org
  from admin.user_role ur join admin.role r on r.role_id=ur.role_id and r.role_code='ORG_ADMIN' and r.organization_id is null
  where ur.status and exists (select 1 from admin.organization c where c.parent_organization_id = ur.organization_id and c.status) and not admin.fn_user_holds_admin_role(ur.auth_user_id) limit 1;
  select ur.auth_user_id into v_admin from admin.user_role ur join admin.role r on r.role_id=ur.role_id and r.role_code='ADMIN' and r.organization_id is null where ur.status limit 1;
  if v_orgadmin is not null then
    update admin.user_context set active_organization_id = v_org, active_application_id = null where auth_user_id = v_orgadmin;
    perform pg_temp.as_user(v_orgadmin);
    select count(*) into v_n from admin.fn_administration_employee_directory();
    select count(*) into v_child_n from admin.fn_administration_employee_directory() d where d.organization_id <> v_org;
    perform pg_temp.chk('C.1 with NO active application the list is NOT empty for an organization that has an administrator', v_n > 0, v_n::text);
    perform pg_temp.chk('C.2 an ordinary tenant context lists ONLY the active organization (no descendants)', v_child_n = 0, v_child_n::text);
    begin perform * from admin.fn_administration_employee_directory(true); exception when others then get stacked diagnostics v_err = message_text; end;
    perform pg_temp.chk('C.3 platform-wide mode is refused for a non-System-Administrator', v_err is not null, coalesce(v_err,'(no error)'));
    reset role;
  end if;
  if v_admin is not null then
    update admin.user_context set active_organization_id = admin.fn_provider_organization_id() where auth_user_id = v_admin;
    perform pg_temp.as_user(v_admin);
    select count(*) into v_n from admin.fn_administration_employee_directory(true);
    perform pg_temp.chk('C.4 the explicit platform-wide mode works for the System Administrator at the provider root', v_n >= 0);
    reset role;
  end if;
end $$;

-- ── D. wfo.fn_update_employee ────────────────────────────────────────────────────────────────────────────────────────────────────────
do $$ declare v_u uuid; v_org bigint; v_emp uuid; v_other uuid; v_res jsonb; v_msg text; v_code text; v_before text; begin
  select ur.auth_user_id, ur.organization_id into v_u, v_org from admin.user_role ur join admin.role r on r.role_id=ur.role_id and r.role_code='WFO_ADMIN' and r.organization_id is null where ur.status limit 1;
  select e.employee_id, e.first_name into v_emp, v_before from wfo.wfo_employee e where e.organization_id = v_org limit 1;
  select e.employee_id into v_other from wfo.wfo_employee e where e.organization_id <> v_org limit 1;
  update admin.user_context set active_organization_id = v_org where auth_user_id = v_u;
  perform pg_temp.as_user(v_u);
  v_res := wfo.fn_update_employee(v_emp, jsonb_build_object('first_name', v_before || 'X'));
  perform pg_temp.chk('D.1 the update returns the canonical row with the new value', v_res->>'first_name' = v_before || 'X');
  reset role;
  perform pg_temp.chk('D.2 the database value actually changed', (select first_name from wfo.wfo_employee where employee_id = v_emp) = v_before || 'X');
  perform pg_temp.as_user(v_u);
  begin perform wfo.fn_update_employee(v_other, jsonb_build_object('first_name','Z')); exception when others then get stacked diagnostics v_code = returned_sqlstate; end;
  perform pg_temp.chk('D.3 an employee of ANOTHER organization raises P0002 (zero-row updates are not silent)', v_code = 'P0002', coalesce(v_code,'(no error)'));
  v_code := null;
  begin perform wfo.fn_update_employee(v_emp, jsonb_build_object('employment_status','terminated')); exception when others then get stacked diagnostics v_code = returned_sqlstate; end;
  perform pg_temp.chk('D.4 employment_status cannot be changed here', v_code = '23514', coalesce(v_code,'(no error)'));
  v_code := null;
  begin perform wfo.fn_update_employee(v_emp, jsonb_build_object('auth_user_id', gen_random_uuid())); exception when others then get stacked diagnostics v_code = returned_sqlstate; end;
  perform pg_temp.chk('D.5 auth_user_id cannot be changed here', v_code = '23514', coalesce(v_code,'(no error)'));
  reset role;
end $$;

select name, case when passed then 'PASS' else 'FAIL' end result, detail from _t order by name;
do $$ begin if exists (select 1 from _t where not passed) then raise exception 'suite: % check(s) failed', (select count(*) from _t where not passed); end if; end $$;
rollback;
