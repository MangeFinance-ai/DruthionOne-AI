-- Rollback for 20260916150000_application_route_required_unique.sql
--
-- Drops the uniqueness index and makes route nullable again. Data note: no row is changed --
-- every route value already written stays exactly as it is.

begin;

drop index if exists admin.uq_application_route_active;
alter table admin.application alter column route drop not null;
comment on column admin.application.route is null;

commit;

notify pgrst, 'reload schema';
