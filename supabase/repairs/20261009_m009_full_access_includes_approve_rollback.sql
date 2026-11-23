-- Rollback for M-009: FULL_ACCESS returns to CREATE, READ, UPDATE, DELETE (no APPROVE) in the same three functions. Asserted the same way.
begin;
do $patch$
declare
  v_old text; v_new text; v_n int; v_target record;
  v_list constant text := '(''CREATE'', ''READ'', ''UPDATE'', ''DELETE'')';
  v_list5 constant text := '(''CREATE'', ''READ'', ''UPDATE'', ''DELETE'', ''APPROVE'')';
begin
  for v_target in select * from (values ('admin.fn_effective_interface_privileges(uuid,bigint)', 2), ('admin.fn_role_within_caller_authority(bigint,bigint)', 1), ('wfo.fn_assignable_roles()', 1)) t(sig, expected) loop
    v_old := pg_get_functiondef(v_target.sig::regprocedure);
    v_n := (length(v_old) - length(replace(v_old, v_list5, ''))) / length(v_list5);
    if v_n <> v_target.expected then raise exception 'ROLLBACK PRECONDITION: % has % five-privilege list(s), expected %. Nothing was changed.', v_target.sig, v_n, v_target.expected; end if;
    execute replace(v_old, v_list5, v_list);
  end loop;
end $patch$;
notify pgrst, 'reload schema';
commit;
