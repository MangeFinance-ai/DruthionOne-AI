-- LOCAL ONLY. Behaviour of file 26 (the lock) after file 24, on the stand-in. Every refusal and every allowed case.
-- try(sql): runs the statement(s), forces the deferred guards to fire (SET CONSTRAINTS ALL IMMEDIATE) and ALWAYS rolls the change back.
create or replace function public.try(p_sql text) returns text language plpgsql as $f$
begin
  begin
    execute p_sql;
    set constraints all immediate;
    raise exception 'ROLLBACK_ME' using errcode = 'P9999';
  exception
    when sqlstate '42501' then
      if sqlerrm <> 'Organization administrator access is permanent and cannot be reduced' then return 'refused-with-WRONG-message: ' || sqlerrm; end if;
      return 'refused';
    when sqlstate 'P9999' then return 'allowed';
    when others then return 'ERROR ' || sqlstate || ' ' || sqlerrm;
  end;
end $f$;
create or replace function public.rid(p_role text) returns bigint language sql as $f$ select role_id from admin.role where role_code = p_role and organization_id is null $f$;
create or replace function public.iid(p_code text) returns bigint language sql as $f$ select interface_id from admin.application_interface where interface_code = p_code $f$;
create or replace function public.pid(p_code text) returns bigint language sql as $f$ select privilege_id from admin.privilege where privilege_code = p_code $f$;
create or replace function public.a1() returns uuid language sql as $f$ select '00000000-0000-0000-0000-0000000000a1'::uuid $f$;

-- 1. grant rows
select t('R1 delete a protected grant row (MFIN_ADMIN PUBLISH on payroll) is refused', public.try(format('delete from admin.role_interface_privilege where role_id=%s and interface_id=%s and privilege_id=%s', public.rid('MFIN_ADMIN'), public.iid('MFIN_MONTHLY_PAYROLL'), public.pid('PUBLISH'))) = 'refused');
select t('R1b deleting an explicit APPROVE row is allowed (FULL_ACCESS already covers APPROVE on production)', public.try(format('delete from admin.role_interface_privilege where role_id=%s and interface_id=%s and privilege_id=%s', public.rid('MFIN_ADMIN'), public.iid('MFIN_X'), public.pid('APPROVE'))) = 'allowed');
select t('R2 disable a protected grant row is refused', public.try(format('update admin.role_interface_privilege set status=false where role_id=%s and interface_id=%s and privilege_id=%s', public.rid('ORG_ADMIN'), public.iid('USER_ROLES'), public.pid('FULL_ACCESS'))) = 'refused');
select t('R3 flip a protected grant row to DENY is refused', public.try(format('update admin.role_interface_privilege set effect=''DENY'' where role_id=%s and interface_id=%s and privilege_id=%s', public.rid('WFO_ADMIN'), public.iid('WFO_A'), public.pid('EXPORT'))) = 'refused');
select t('R3b delete ALL grant rows of a protected role (the Access Control "clear role" path) is refused', public.try(format('delete from admin.role_interface_privilege where role_id=%s', public.rid('MFIN_ADMIN'))) = 'refused');
select t('R3c the Access Control save path (fn_save_role_grants deleting a protected row) is refused', public.try(format('select admin.fn_save_role_grants(%s, array(select role_interface_privilege_id from admin.role_interface_privilege where role_id=%s limit 3))', public.rid('MFIN_ADMIN'), public.rid('MFIN_ADMIN'))) = 'refused');
select t('R4 delete and re-insert the same grant in one transaction is allowed (nothing reduced)', public.try(format('with d as (delete from admin.role_interface_privilege where role_id=%s and interface_id=%s and privilege_id=%s returning 1) insert into admin.role_interface_privilege (role_id, interface_id, privilege_id) select %s, %s, %s from d', public.rid('MFIN_ADMIN'), public.iid('MFIN_X'), public.pid('APPROVE'), public.rid('MFIN_ADMIN'), public.iid('MFIN_X'), public.pid('APPROVE'))) = 'allowed');
select t('R5 deleting an explicit READ row of ORG_ADMIN is allowed (FULL_ACCESS still covers it)', public.try(format('delete from admin.role_interface_privilege where role_id=%s and interface_id=%s and privilege_id=%s', public.rid('ORG_ADMIN'), public.iid('USER_ROLES'), public.pid('READ'))) = 'allowed');
select t('R6 editing a role that is not protected (PAYROLL_ADMIN grants) is allowed', public.try(format('delete from admin.role_interface_privilege where role_id=%s', public.rid('PAYROLL_ADMIN'))) = 'allowed');
select t('R6b editing DTS_CORE_ADMIN (excluded from the rule) is allowed', public.try(format('update admin.role set status=false where role_id=%s', public.rid('DTS_CORE_ADMIN'))) = 'allowed');
select t('R7 deactivating an interface and removing its grants is allowed', public.try(format('update admin.application_interface set status=false where interface_id=%s; delete from admin.role_interface_privilege where interface_id=%s', public.iid('MFIN_X'), public.iid('MFIN_X'))) = 'allowed');
select t('R8 deleting an interface (cascade of its grants and rows) is allowed', public.try(format('delete from admin.user_role where interface_id=%s; delete from admin.role_interface_privilege where interface_id=%s; delete from admin.application_interface where interface_id=%s', public.iid('WFO_A'), public.iid('WFO_A'), public.iid('WFO_A'))) = 'allowed');
-- 2. roles
select t('R9 deactivating MFIN_ADMIN is refused', public.try(format('update admin.role set status=false where role_id=%s', public.rid('MFIN_ADMIN'))) = 'refused');
select t('R9b deactivating ORG_ADMIN is refused', public.try(format('update admin.role set status=false where role_id=%s', public.rid('ORG_ADMIN'))) = 'refused');
select t('R9c re-homing a protected role to another application is refused', public.try(format('update admin.role set application_id=4 where role_id=%s', public.rid('WFO_ADMIN'))) = 'refused');
select t('R9d deleting a protected role is refused', public.try(format('delete from admin.role where role_id=%s', public.rid('DRUTHIAI_ADMIN'))) = 'refused');
select t('R9e deactivating EMPLOYEE (not protected) is allowed', public.try(format('update admin.role set status=false where role_id=%s', public.rid('EMPLOYEE'))) = 'allowed');
select t('R9f the org_assignable flag of a protected role may still change (file 24 style sync)', public.try(format('update admin.role set org_assignable=false where role_id=%s', public.rid('MFIN_ADMIN'))) = 'allowed');
-- 3. role_application and organization_role
select t('R10 removing MFIN_ADMIN''s role_application row for its own application is refused', public.try(format('delete from admin.role_application where role_id=%s and application_id=4', public.rid('MFIN_ADMIN'))) = 'refused');
select t('R10b the same for PAYROLL_ADMIN (not protected) is allowed', public.try(format('delete from admin.role_application where role_id=%s and application_id=4', public.rid('PAYROLL_ADMIN'))) = 'allowed');
select t('R11 disabling MFIN_ADMIN in organization 178 is refused', public.try(format('update admin.organization_role set status=false where role_id=%s and organization_id=178', public.rid('MFIN_ADMIN'))) = 'refused');
select t('R11b deleting the organization_role row is refused', public.try(format('delete from admin.organization_role where role_id=%s and organization_id=178', public.rid('MFIN_ADMIN'))) = 'refused');
select t('R11c PAYROLL_ADMIN in organization 178 may be disabled (not protected)', public.try(format('update admin.organization_role set status=false where role_id=%s and organization_id=178', public.rid('PAYROLL_ADMIN'))) = 'allowed');
select t('R11d removing the application from an organization, then its role, is allowed', public.try(format('update admin.organization_application set status=false where organization_id=190 and application_id=5; update admin.organization_role set status=false where organization_id=190 and role_id=%s', public.rid('WFO_ADMIN'))) = 'allowed');
-- 4. the org admin's default-administrator assignments
select t('R12 removing an active org admin''s MFIN_ADMIN rows while they stay ORG_ADMIN is refused', public.try(format('delete from admin.user_role where auth_user_id=public.a1() and organization_id=178 and role_id=%s', public.rid('MFIN_ADMIN'))) = 'refused');
select t('R12b disabling one default-administrator row of an active org admin is refused', public.try(format('update admin.user_role set status=false where auth_user_id=public.a1() and organization_id=178 and role_id=%s and interface_id=%s', public.rid('MFIN_ADMIN'), public.iid('MFIN_MONTHLY_PAYROLL'))) = 'refused');
select t('R12c thinning an active org admin''s own ORG_ADMIN rows is refused', public.try(format('delete from admin.user_role where auth_user_id=public.a1() and organization_id=178 and role_id=%s and interface_id=%s', public.rid('ORG_ADMIN'), public.iid('USER_CREATION_REQUESTS'))) = 'refused');
select t('R13 demoting the person (ORG_ADMIN and every default administrator role together) is allowed', public.try(format('delete from admin.user_role where auth_user_id=public.a1() and organization_id=178 and role_id in (%s,%s,%s,%s)', public.rid('ORG_ADMIN'), public.rid('MFIN_ADMIN'), public.rid('WFO_ADMIN'), public.rid('DRUTHIAI_ADMIN'))) = 'allowed');
select t('R13b removing ORG_ADMIN first, then MFIN_ADMIN, is allowed (the second removal comes after the demotion)', public.try(format('select admin.fn_remove_access(public.a1(),178,%s); select admin.fn_remove_access(public.a1(),178,%s)', public.rid('ORG_ADMIN'), public.rid('MFIN_ADMIN'))) = 'allowed');
select t('R13c a non-admin holder of MFIN_ADMIN (c3) may be removed freely', public.try(format('delete from admin.user_role where auth_user_id=''00000000-0000-0000-0000-0000000000c3'' and organization_id=178 and role_id=%s', public.rid('MFIN_ADMIN'))) = 'allowed');
select t('R13d an org admin whose membership is deactivated is no longer protected', public.try(format('update admin.user_organization set status=false where auth_user_id=public.a1() and organization_id=178; delete from admin.user_role where auth_user_id=public.a1() and organization_id=178 and role_id=%s', public.rid('MFIN_ADMIN'))) = 'allowed');
select t('R13e an org admin whose account is deactivated is no longer protected', public.try(format('update admin.app_user set status=false where auth_user_id=public.a1(); delete from admin.user_role where auth_user_id=public.a1() and organization_id=178 and role_id=%s', public.rid('MFIN_ADMIN'))) = 'allowed');
-- 5. application
select t('R14 clearing MFIN''s default_admin_role_code is refused', public.try('update admin.application set default_admin_role_code=null where application_id=4') = 'refused');
select t('R14b changing WFO''s default_admin_role_code is refused', public.try('update admin.application set default_admin_role_code=''EMPLOYEE'' where application_id=5') = 'refused');
select t('R14c the root application''s code (excluded role) may change', public.try('update admin.application set default_admin_role_code=null where application_id=2') = 'allowed');
select t('R14d deleting an application (and so its screens) is allowed', public.try('delete from admin.application where application_id=6') = 'allowed');
select t('R14e setting a default for the first time is allowed', public.try('insert into admin.application values (9, ''X'', null, true); update admin.application set default_admin_role_code=''EMPLOYEE'' where application_id=9') = 'allowed');
-- 6. organization deletion and the automation keep working under the lock
select t('R15 deleting an organization (cascade) is allowed', public.try('select admin.fn_delete_organization_cascade(180)') = 'allowed');
select t('R15b deleting a freshly onboarded organization is allowed', public.try('select admin.fn_onboard_organization(310, ''Temp'', array[2,4,5], ''00000000-0000-0000-0000-0000000000a9''); select admin.fn_delete_organization_cascade(310)') = 'allowed');
select t('R16 file 24 automation still works: a new screen is granted under the lock', public.try('insert into admin.application_interface (application_id, module_id, interface_code) values (4, 11, ''MFIN_LOCK_NEW'')') = 'allowed'
  and public.try('insert into admin.privilege (privilege_code) values (''SEAL'')') = 'allowed');
select t('R16b ...and a new organization is onboarded under the lock', public.try('select admin.fn_onboard_organization(311, ''Temp2'', array[2,4,5], ''00000000-0000-0000-0000-0000000000a8'')') = 'allowed');
select t('R17 the refusal message and SQLSTATE are exact', (select public.try(format('update admin.role set status=false where role_id=%s', public.rid('ORG_ADMIN')))) = 'refused');
select t('R18 no lock function is callable by authenticated or anon', not exists (select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='admin' and p.proname like 'fn\_org\_admin\_lock\_%'
  and (has_function_privilege('authenticated', p.oid, 'execute') or has_function_privilege('anon', p.oid, 'execute'))));
select t('R19 ledger row recorded', exists (select 1 from supabase_migrations.schema_migrations where version='20261031110000'));
