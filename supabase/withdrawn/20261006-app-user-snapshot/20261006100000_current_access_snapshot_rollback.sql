-- Rollback for 20261006100000_current_access_snapshot.sql. Pure addition: dropping the function restores the prior state.
begin;
drop function if exists admin.fn_current_access_snapshot(bigint);
commit;
