-- Rollback for 20260901000000_day_zero_platform_baseline_seed.sql
--
-- ⚠️ Only safe on a database where nothing real has been built on top of this seed yet -- any
-- organization, app_user, or role created since (including via self-service signup) references
-- these rows. Check first:
--     select count(*) from admin.organization;
--     select count(*) from admin.app_user;
-- If either is non-zero, do not run this -- deleting the ADMIN role and the ROOT/MFIN/WFO
-- interfaces out from under real data will break every one of those rows' foreign keys.

begin;

delete from admin.role_interface_privilege where role_id in (select role_id from admin.role where role_code = 'ADMIN');
delete from admin.role where role_code = 'ADMIN';
delete from admin.application_interface where application_id in (select application_id from admin.application where application_code in ('ROOT', 'MFIN', 'WFO'));
delete from admin.application_module where application_id in (select application_id from admin.application where application_code in ('ROOT', 'MFIN', 'WFO'));
delete from admin.application where application_code in ('ROOT', 'MFIN', 'WFO');
delete from admin.privilege where privilege_code in ('FULL_ACCESS', 'CREATE', 'READ', 'UPDATE', 'DELETE');
delete from admin.city where city_code = 'NYC';
delete from admin.state where state_code = 'NY';
delete from admin.country where country_code = 'US';

commit;

notify pgrst, 'reload schema';
