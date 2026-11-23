-- Rollback of 20261106120000: removes exactly the JOURNEY_START_CHECKS block from wfo.fn_start_employee_journey.
begin;
do $$
declare v_def text; v_start int; v_end int; v_end_marker constant text := '-- JOURNEY_START_CHECKS end';
begin
  v_def := pg_get_functiondef('wfo.fn_start_employee_journey(uuid, text, uuid, jsonb)'::regprocedure);
  v_start := position('-- JOURNEY_START_CHECKS begin' in v_def);
  v_end := position(v_end_marker in v_def);
  if v_start = 0 or v_end = 0 then raise notice 'Block not present; nothing to roll back.'; return; end if;
  -- drop the block and the blank line that followed it
  execute left(v_def, v_start - 1) || ltrim(substr(v_def, v_end + length(v_end_marker)), E'\n ');
end $$;
notify pgrst, 'reload schema';
commit;
