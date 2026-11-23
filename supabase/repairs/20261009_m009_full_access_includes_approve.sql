-- M-009 / Option A (owner decision 2026-10-09, project ftvphmlllttgtpmmgzvp pilot/test only): FULL_ACCESS now expands to CREATE, READ, UPDATE, DELETE **and APPROVE**.
-- This DELIBERATELY reverses the earlier rule "FULL_ACCESS never implies APPROVE": every FULL_ACCESS holder (and every global administrator's blanket grant) now also holds APPROVE.
-- Three live spots hard-coded the four-privilege list; each is edited by an ASSERTED text patch of the LIVE definition (not re-typed), so everything else is preserved:
--   admin.fn_effective_interface_privileges(uuid,bigint)  -- 2 places: the FULL_ACCESS expansion join and the administrator blanket grant
--   admin.fn_role_within_caller_authority(bigint,bigint)  -- 1 place: so an administrator can assign a role that carries APPROVE
--   wfo.fn_assignable_roles()                              -- 1 place: the access preview shown in the wizard
-- NOT changed: admin.fn_save_role_grants / fn_create_role_and_assign (which privileges a role EDITOR may save) and the legacy numeric evaluator overload.
begin;
do $patch$
declare
  v_old text; v_new text; v_n int; v_total int := 0;
  v_list constant text := '(''CREATE'', ''READ'', ''UPDATE'', ''DELETE'')';
  v_list5 constant text := '(''CREATE'', ''READ'', ''UPDATE'', ''DELETE'', ''APPROVE'')';
  v_target record;
begin
  if not exists (select 1 from admin.privilege where privilege_code = 'APPROVE' and status) then raise exception 'PRECONDITION: the APPROVE privilege is missing or inactive. Nothing was changed.'; end if;
  for v_target in select * from (values ('admin.fn_effective_interface_privileges(uuid,bigint)', 2), ('admin.fn_role_within_caller_authority(bigint,bigint)', 1), ('wfo.fn_assignable_roles()', 1)) t(sig, expected) loop
    v_old := pg_get_functiondef(v_target.sig::regprocedure);
    if pg_get_userbyid((select proowner from pg_proc where oid = v_target.sig::regprocedure)) <> 'postgres' then raise exception 'PRECONDITION: % is not owned by postgres. Nothing was changed.', v_target.sig; end if;
    if v_old like '%''APPROVE''%' then raise exception 'PRECONDITION: % already mentions APPROVE. Nothing was changed.', v_target.sig; end if;
    v_n := (length(v_old) - length(replace(v_old, v_list, ''))) / length(v_list);
    if v_n <> v_target.expected then raise exception 'PRECONDITION: % has % occurrence(s) of the four-privilege list, expected %. Nothing was changed.', v_target.sig, v_n, v_target.expected; end if;
    v_new := replace(v_old, v_list, v_list5);
    execute v_new;
    if pg_get_functiondef(v_target.sig::regprocedure) not like '%''APPROVE''%' then raise exception 'POSTCHECK: % was not patched. Rolling back.', v_target.sig; end if;
    v_total := v_total + v_n;
  end loop;
  if v_total <> 4 then raise exception 'POSTCHECK: expected 4 replacements, made %. Rolling back.', v_total; end if;
  raise notice 'FULL_ACCESS now includes APPROVE in % places.', v_total;
end $patch$;
notify pgrst, 'reload schema';
commit;
