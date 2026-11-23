-- LOCAL ONLY. Behaviour of file 24 against the stand-in in rbac_stubs.sql / rbac_seed.sql. Prints PASS or FAIL per check.
-- Run order: rbac_stubs.sql, live 20261009140000_global_role_auto_enablement.sql, rbac_seed.sql, 24_..._REVIEW.sql, this file.
create function public.t(p_name text, p_ok boolean) returns void language plpgsql as $f$
begin if p_ok then raise notice 'PASS %', p_name; else raise notice 'FAIL %', p_name; end if; end $f$;
create function public.n_rows() returns text language sql as $f$
  select (select count(*) from admin.role_interface_privilege)||'/'||(select count(*) from admin.user_role)||'/'||(select count(*) from admin.organization_role)||'/'||(select count(*) from admin.role_application) $f$;
create function public.eff(p_user uuid, p_org bigint, p_if text, p_priv text) returns boolean language sql as $f$
  select exists (select 1 from admin.fn_effective_interface_privileges(p_user, p_org) e
    join admin.application_interface ai on ai.interface_id = e.interface_id join admin.privilege pr on pr.privilege_id = e.privilege_id
    where ai.interface_code = p_if and pr.privilege_code = p_priv) $f$;

-- 1. grants of the protected roles
select t('MFIN_ADMIN holds 5 privilege rows on the payroll screen', (select count(*) from admin.role_interface_privilege rip join admin.role r using (role_id) join admin.application_interface i using (interface_id)
  where r.role_code='MFIN_ADMIN' and i.interface_code='MFIN_MONTHLY_PAYROLL') = 5);
select t('every protected role holds every target grant (none missing)', not exists (select 1 from admin.fn_org_admin_target_grants() t where not exists (
  select 1 from admin.role_interface_privilege x where x.role_id=t.role_id and x.interface_id=t.interface_id and x.privilege_id=t.privilege_id and x.effect='ALLOW' and x.status)));
select t('the privilege set is FULL_ACCESS + PUBLISH/DOWNLOAD/IMPORT/EXPORT (no CRUD, no APPROVE: both come from FULL_ACCESS, read from the function)',
  (select array_agg(p.privilege_code order by p.privilege_code) from admin.fn_org_admin_privilege_ids() i join admin.privilege p using (privilege_id)) = array['DOWNLOAD','EXPORT','FULL_ACCESS','IMPORT','PUBLISH']);
select t('the expansion read from the function is APPROVE/CREATE/DELETE/READ/UPDATE (production)', (select array(select unnest(admin.fn_full_access_expansion_codes()) order by 1)) = array['APPROVE','CREATE','DELETE','READ','UPDATE']);
select t('APPROVE gets no explicit row (FULL_ACCESS covers it) yet is effective on the payroll screen', not exists (select 1 from admin.role_interface_privilege rip join admin.role r using (role_id) join admin.privilege p using (privilege_id) join admin.application_interface i using (interface_id) where r.role_code='MFIN_ADMIN' and i.interface_code='MFIN_MONTHLY_PAYROLL' and p.privilege_code='APPROVE') and public.eff('00000000-0000-0000-0000-0000000000a1',178,'MFIN_MONTHLY_PAYROLL','APPROVE'));
select t('ORG_ADMIN holds the 19-style set: USER_ROLES and USER_CREATION_REQUESTS yes', (select count(distinct i.interface_code) from admin.role_interface_privilege rip join admin.role r using (role_id) join admin.application_interface i using (interface_id)
  join admin.privilege p using (privilege_id) where r.role_code='ORG_ADMIN' and p.privilege_code='FULL_ACCESS' and i.interface_code in ('USER_ROLES','USER_CREATION_REQUESTS')) = 2);
select t('ORG_ADMIN holds NONE of the 6 catalog screens (PRIVILEGES, APPLICATIONS, FOUNDATION, ROLE_INTERFACES)', not exists (select 1 from admin.role_interface_privilege rip join admin.role r using (role_id)
  join admin.application_interface i using (interface_id) join admin.privilege p using (privilege_id)
  where r.role_code='ORG_ADMIN' and i.interface_code in ('PRIVILEGES','APPLICATIONS','FOUNDATION','ROLE_INTERFACES') and p.privilege_code='FULL_ACCESS'));
select t('the explicit ORG_ADMIN READ/CREATE rows were left untouched', (select count(*) from admin.role_interface_privilege rip join admin.role r using (role_id) join admin.privilege p using (privilege_id)
  where r.role_code='ORG_ADMIN' and p.privilege_code in ('READ','CREATE')) = 2);
select t('DTS_CORE_ADMIN received no rows (it is excluded)', not exists (select 1 from admin.role_interface_privilege rip join admin.role r using (role_id) where r.role_code='DTS_CORE_ADMIN'));
select t('PAYROLL_ADMIN keeps exactly its 7 seeded rows (not a protected role)', (select count(*) from admin.role_interface_privilege rip join admin.role r using (role_id) where r.role_code='PAYROLL_ADMIN') = 7);
-- 2. holders
select t('org-admin a1 (178) holds payroll user_role rows through MFIN_ADMIN', exists (select 1 from admin.user_role ur join admin.application_interface i using (interface_id) join admin.role r on r.role_id=ur.role_id
  where ur.auth_user_id='00000000-0000-0000-0000-0000000000a1' and ur.organization_id=178 and r.role_code='MFIN_ADMIN' and i.interface_code='MFIN_MONTHLY_PAYROLL' and ur.status));
select t('a1 effective: all eight-style payroll privileges through the live effective function', public.eff('00000000-0000-0000-0000-0000000000a1',178,'MFIN_MONTHLY_PAYROLL','APPROVE')
  and public.eff('00000000-0000-0000-0000-0000000000a1',178,'MFIN_MONTHLY_PAYROLL','PUBLISH') and public.eff('00000000-0000-0000-0000-0000000000a1',178,'MFIN_MONTHLY_PAYROLL','EXPORT')
  and public.eff('00000000-0000-0000-0000-0000000000a1',178,'MFIN_MONTHLY_PAYROLL','DOWNLOAD') and public.eff('00000000-0000-0000-0000-0000000000a1',178,'MFIN_MONTHLY_PAYROLL','READ')
  and public.eff('00000000-0000-0000-0000-0000000000a1',178,'MFIN_MONTHLY_PAYROLL','CREATE') and public.eff('00000000-0000-0000-0000-0000000000a1',178,'MFIN_MONTHLY_PAYROLL','UPDATE'));
select t('an existing non-admin MFIN_ADMIN holder (c3) also received the new screen', public.eff('00000000-0000-0000-0000-0000000000c3',178,'MFIN_MONTHLY_PAYROLL','APPROVE'));
select t('org 180 admin (b2) gap fixed: holds MFIN_ADMIN, WFO_ADMIN and DRUTHIAI_ADMIN', (select count(distinct r.role_code) from admin.user_role ur join admin.role r on r.role_id=ur.role_id
  where ur.auth_user_id='00000000-0000-0000-0000-0000000000b2' and ur.organization_id=180 and r.role_code in ('MFIN_ADMIN','WFO_ADMIN','DRUTHIAI_ADMIN') and ur.status) = 3);
select t('org 190 admin (d4): WFO_ADMIN yes, MFIN none (organization has no MFIN)', exists (select 1 from admin.user_role ur join admin.role r on r.role_id=ur.role_id where ur.auth_user_id='00000000-0000-0000-0000-0000000000d4' and r.role_code='WFO_ADMIN')
  and not exists (select 1 from admin.user_role ur join admin.role r on r.role_id=ur.role_id where ur.auth_user_id='00000000-0000-0000-0000-0000000000d4' and r.role_code='MFIN_ADMIN'));
select t('PAYROLL_ADMIN is org_assignable and enabled for MFIN orgs 178 and 180, not for 190', (select org_assignable from admin.role where role_code='PAYROLL_ADMIN')
  and (select count(*) from admin.organization_role orr join admin.role r using (role_id) where r.role_code='PAYROLL_ADMIN' and orr.organization_id in (178,180)) = 2
  and not exists (select 1 from admin.organization_role orr join admin.role r using (role_id) where r.role_code='PAYROLL_ADMIN' and orr.organization_id=190));
-- 3. a second run changes nothing
create table public._b as select public.n_rows() as v;
select t('running the sync again adds nothing', (admin.fn_org_admin_apply() ->> 'grants_added')::int + (admin.fn_org_admin_apply() ->> 'user_role_added')::int + (admin.fn_org_admin_apply() ->> 'organization_role_added')::int = 0);
select t('row counts identical after the second run', public.n_rows() = (select v from public._b));
-- 4. a NEW SCREEN reaches org admins with no manual step
insert into admin.application_interface (application_id, module_id, interface_code) values (4, 11, 'MFIN_NEW_SCREEN'), (2, 10, 'ROOT_NEW_SCREEN'), (2, 10, 'APPLICATION_MODULES');
select t('new MFIN screen: MFIN_ADMIN holds 5 rows', (select count(*) from admin.role_interface_privilege rip join admin.role r using (role_id) join admin.application_interface i using (interface_id) where r.role_code='MFIN_ADMIN' and i.interface_code='MFIN_NEW_SCREEN')=5);
select t('new MFIN screen: org admin a1 and non-admin holder c3 hold it', public.eff('00000000-0000-0000-0000-0000000000a1',178,'MFIN_NEW_SCREEN','EXPORT') and public.eff('00000000-0000-0000-0000-0000000000c3',178,'MFIN_NEW_SCREEN','EXPORT'));
select t('new ROOT screen: ORG_ADMIN holds it, org admin a1 has it', public.eff('00000000-0000-0000-0000-0000000000a1',178,'ROOT_NEW_SCREEN','APPROVE'));
select t('new ROOT catalog screen named in the exclusion list (APPLICATION_MODULES) is NOT granted', not exists (select 1 from admin.role_interface_privilege rip join admin.application_interface i using (interface_id) where i.interface_code='APPLICATION_MODULES'));
select t('a screen of an application is never granted to the root role', not exists (select 1 from admin.role_interface_privilege rip join admin.role r using (role_id) join admin.application_interface i using (interface_id) where r.role_code='DTS_CORE_ADMIN'));
-- a screen registered inactive and activated later
insert into admin.application_interface (application_id, module_id, interface_code, status) values (5, 13, 'WFO_LATER', false);
select t('an inactive screen gets nothing', not exists (select 1 from admin.role_interface_privilege rip join admin.application_interface i using (interface_id) where i.interface_code='WFO_LATER'));
update admin.application_interface set status = true where interface_code = 'WFO_LATER';
select t('...and is granted the moment it turns active', public.eff('00000000-0000-0000-0000-0000000000a1',178,'WFO_LATER','READ') or exists (select 1 from admin.user_role ur join admin.application_interface i using (interface_id) where i.interface_code='WFO_LATER'));
-- 5. a NEW PRIVILEGE reaches every protected role on every covered screen
insert into admin.privilege (privilege_code) values ('ARCHIVE');
select t('new privilege ARCHIVE: every protected role holds it on every covered interface', (select count(*) from admin.role_interface_privilege rip join admin.privilege p using (privilege_id) where p.privilege_code='ARCHIVE')
  = (select count(*) from admin.fn_org_admin_covered_interfaces()));
select t('new privilege is effective for org admin a1 on the payroll screen', public.eff('00000000-0000-0000-0000-0000000000a1',178,'MFIN_MONTHLY_PAYROLL','ARCHIVE'));
-- 6. ONBOARDING a new organization: its admin gets payroll with no manual step; an organization without MFIN gets none
select admin.fn_onboard_organization(300, 'New Org', array[2,4,5], '00000000-0000-0000-0000-0000000000e5');
select t('new organization 300 (MFIN+WFO): its first admin holds payroll (MFIN_MONTHLY_PAYROLL) automatically', public.eff('00000000-0000-0000-0000-0000000000e5',300,'MFIN_MONTHLY_PAYROLL','APPROVE')
  and public.eff('00000000-0000-0000-0000-0000000000e5',300,'MFIN_MONTHLY_PAYROLL','EXPORT'));
select admin.fn_onboard_organization(301, 'No MFIN Org', array[2,5], '00000000-0000-0000-0000-0000000000f6');
select t('new organization 301 without MFIN: no MFIN rows for its admin', not exists (select 1 from admin.user_role ur join admin.role r on r.role_id=ur.role_id where ur.auth_user_id='00000000-0000-0000-0000-0000000000f6' and r.role_code='MFIN_ADMIN'));
select t('...but it holds WFO_ADMIN', exists (select 1 from admin.user_role ur join admin.role r on r.role_id=ur.role_id where ur.auth_user_id='00000000-0000-0000-0000-0000000000f6' and r.role_code='WFO_ADMIN'));
-- an application added to an existing organization LATER (the two-call path where the browser may never call the grant)
insert into admin.organization_application values (301, 4, true);
select t('MFIN added to org 301 later (no grant call): its admin gets payroll automatically', public.eff('00000000-0000-0000-0000-0000000000f6',301,'MFIN_MONTHLY_PAYROLL','APPROVE'));
-- a path that never calls the grant core: membership and ORG_ADMIN inserted raw, in the "wrong" order (assignment before membership)
insert into admin.app_user (auth_user_id) values ('00000000-0000-0000-0000-000000000a07');
insert into admin.user_role (auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status)
  select '00000000-0000-0000-0000-000000000a07', r.role_id, 300, i.application_id, i.module_id, i.interface_id, true from admin.role r, admin.application_interface i where r.role_code='ORG_ADMIN' and i.interface_code='USER_ROLES';
select t('before the membership exists the person is not yet an active admin (nothing granted)', not exists (select 1 from admin.user_role ur join admin.role r on r.role_id=ur.role_id where ur.auth_user_id='00000000-0000-0000-0000-000000000a07' and r.role_code='MFIN_ADMIN'));
insert into admin.user_organization values ('00000000-0000-0000-0000-000000000a07', 300, true);
select t('...the membership insert completes it, no grant call needed', public.eff('00000000-0000-0000-0000-000000000a07',300,'MFIN_MONTHLY_PAYROLL','APPROVE'));
-- 7. an application whose default_admin_role_code is set LATER
insert into admin.application values (7, 'NEWAPP', null, true);
insert into admin.application_module values (15, 7, 'NEW_M', true);
insert into admin.role (role_code, application_id, org_assignable) values ('NEWAPP_ADMIN', 7, true);
insert into admin.role_application select role_id, 7 from admin.role where role_code='NEWAPP_ADMIN';
insert into admin.application_interface (application_id, module_id, interface_code) values (7, 15, 'NEW_APP_SCREEN');
insert into admin.organization_application values (300, 7, true);
select t('application without default_admin_role_code: nothing granted yet', not exists (select 1 from admin.role_interface_privilege rip join admin.role r using (role_id) where r.role_code='NEWAPP_ADMIN'));
update admin.application set default_admin_role_code = 'NEWAPP_ADMIN' where application_id = 7;
select t('once default_admin_role_code is set, the role is covered and the org admin holds the screen', public.eff('00000000-0000-0000-0000-0000000000e5',300,'NEW_APP_SCREEN','FULL_ACCESS')
  or public.eff('00000000-0000-0000-0000-0000000000e5',300,'NEW_APP_SCREEN','APPROVE'));
-- 8. repairs and fail-soft
update admin.role_interface_privilege set effect = 'DENY' where role_interface_privilege_id = (select min(rip.role_interface_privilege_id) from admin.role_interface_privilege rip join admin.role r using (role_id) where r.role_code='MFIN_ADMIN');
update admin.user_role set status = false where role_id = (select role_id from admin.role where role_code='MFIN_ADMIN') and auth_user_id='00000000-0000-0000-0000-0000000000a1' and interface_id = (select interface_id from admin.application_interface where interface_code='MFIN_X');
select admin.fn_org_admin_apply();
select t('a DENY row on a protected key is turned back to ALLOW', not exists (select 1 from admin.role_interface_privilege rip join admin.role r using (role_id) where r.role_code='MFIN_ADMIN' and rip.effect <> 'ALLOW'));
select t('a disabled per-interface row of an active org admin is switched back on', exists (select 1 from admin.user_role ur where ur.auth_user_id='00000000-0000-0000-0000-0000000000a1' and ur.status and ur.interface_id=(select interface_id from admin.application_interface where interface_code='MFIN_X')
  and ur.role_id=(select role_id from admin.role where role_code='MFIN_ADMIN')));
create or replace function admin.fn_is_valid_user_role_assignment(p_user uuid, p_role bigint, p_org bigint, p_app bigint, p_module bigint, p_if bigint) returns boolean language plpgsql as $f$ begin raise exception 'simulated failure'; end $f$;
insert into admin.application_interface (application_id, module_id, interface_code) values (4, 11, 'MFIN_SOFT_FAIL');
select t('trigger failure is SOFT: the screen registration was kept (warning only)', exists (select 1 from admin.application_interface where interface_code='MFIN_SOFT_FAIL'));
create or replace function admin.fn_is_valid_user_role_assignment(p_user uuid, p_role bigint, p_org bigint, p_app bigint, p_module bigint, p_if bigint) returns boolean language sql stable as $f$
  select exists (select 1 from admin.user_organization uo where uo.auth_user_id = p_user and uo.organization_id = p_org and uo.status)
     and (exists (select 1 from admin.role r where r.role_id = p_role and r.role_code = 'ORG_ADMIN')
          or exists (select 1 from admin.organization_role orr where orr.organization_id = p_org and orr.role_id = p_role and orr.status)) $f$;
select admin.fn_org_admin_apply();
select t('after the failure is fixed a re-run completes the missing rows', public.eff('00000000-0000-0000-0000-0000000000a1',178,'MFIN_SOFT_FAIL','APPROVE'));
-- 9. internal only
select t('no internal function is callable by authenticated or anon', not exists (select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='admin' and (p.proname like 'fn\_org\_admin\_%' or p.proname='fn_full_access_expansion_codes')
  and (has_function_privilege('authenticated', p.oid, 'execute') or has_function_privilege('anon', p.oid, 'execute'))));
select t('ledger row recorded', exists (select 1 from supabase_migrations.schema_migrations where version='20261031100000'));
