-- ROLLBACK for 82_wfo_my_bank_add_PROPOSED.sql. Removes the two self-service bank functions. Bank rows employees already saved or removed are kept (they are the employees' data); remove the 82g grant first.
begin;
drop function if exists wfo.fn_wfo_save_my_bank_account(jsonb);
drop function if exists wfo.fn_wfo_remove_my_bank_account();
delete from supabase_migrations.schema_migrations where version = '20261112294000';
notify pgrst, 'reload schema';
commit;
