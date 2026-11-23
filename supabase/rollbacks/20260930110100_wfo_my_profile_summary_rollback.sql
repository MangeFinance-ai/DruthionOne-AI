-- Rollback for 20260930110100_wfo_my_profile_summary.sql
begin;
revoke all on function wfo.fn_my_profile_summary() from authenticated;
drop function if exists wfo.fn_my_profile_summary();
commit;
notify pgrst, 'reload schema';
