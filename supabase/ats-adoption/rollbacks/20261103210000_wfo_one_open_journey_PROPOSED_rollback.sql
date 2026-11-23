-- Rollback of 20261103210000: removes the open-journey guard and reopens the three cancelled duplicates.
begin;
do $$
declare v_def text; v_start int; v_end int;
begin
  v_def := pg_get_functiondef('wfo.fn_start_employee_journey(uuid, text, uuid, jsonb)'::regprocedure);
  v_start := position('if exists (select 1 from wfo.wfo_employee_process' in v_def);
  v_end := position('select coalesce(max(employment_episode), 0)' in v_def);
  if v_start > 0 and v_end > v_start then
    execute left(v_def, v_start - 1) || substr(v_def, v_end);
  end if;
end $$;
update wfo.wfo_employee_process set process_status = 'ACTIVE'
 where employee_process_id in ('784b038a-1ab8-4b9b-8823-343dc0d8a206','bbbc67f6-c60b-47fa-b333-9be0c5f14d4f','d606813a-6d8a-4e7c-ad4e-b21675e71f5c')
   and process_status = 'CANCELLED';
-- Tasks cancelled by the forward migration are not reopened automatically; reopen by hand if ever needed.
notify pgrst, 'reload schema';
commit;
