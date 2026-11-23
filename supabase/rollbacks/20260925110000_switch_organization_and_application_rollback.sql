-- Rollback for 20260925110000_switch_organization_and_application.sql

begin;

drop policy if exists user_context_select on admin.user_context;
alter table admin.user_context disable row level security;
drop function if exists admin.fn_switch_application(bigint);
drop function if exists admin.fn_switch_organization(bigint);

commit;

notify pgrst, 'reload schema';
