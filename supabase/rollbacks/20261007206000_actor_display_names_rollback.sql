-- Rollback for 20261007206000_actor_display_names.sql. Pure addition.
begin;
drop function if exists admin.fn_actor_display_names(uuid[]);
commit;
notify pgrst, 'reload schema';
