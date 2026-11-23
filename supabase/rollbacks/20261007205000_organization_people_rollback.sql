-- Rollback for 20261007205000_organization_people.sql. Pure addition.
begin;
drop function if exists admin.fn_organization_people(bigint);
commit;
notify pgrst, 'reload schema';
