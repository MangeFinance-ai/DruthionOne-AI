-- Pilot repair (owner-approved 2026-10-09, project ftvphmlllttgtpmmgzvp pilot/test only): authenticated lacked table-level SELECT on wfo.wfo_employee_document
-- ("42501 permission denied for table wfo_employee_document" on Dashboard, My Tasks, Document Compliance). This adds ONLY that grant. It adds NO policy: the table's existing
-- row-level-security policies (organization isolation, evidence scope, compliance select, ...) decide which rows each caller sees. RLS stays enabled.
begin;
do $pre$ begin
  if to_regclass('wfo.wfo_employee_document') is null then raise exception 'PRECONDITION: table missing. Nothing was changed.'; end if;
  if not (select relrowsecurity from pg_class where oid = 'wfo.wfo_employee_document'::regclass) then raise exception 'PRECONDITION: RLS is not enabled on wfo.wfo_employee_document. Nothing was changed.'; end if;
  if has_table_privilege('authenticated', 'wfo.wfo_employee_document', 'select') then raise exception 'PRECONDITION: authenticated already has SELECT. Nothing was changed.'; end if;
  if has_table_privilege('anon', 'wfo.wfo_employee_document', 'select') then raise exception 'PRECONDITION: anon unexpectedly has SELECT. Nothing was changed.'; end if;
  if not exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_document') then raise exception 'PRECONDITION: the table has no RLS policies. Nothing was changed.'; end if;
end $pre$;
grant select on wfo.wfo_employee_document to authenticated;
do $post$ begin
  if not has_table_privilege('authenticated', 'wfo.wfo_employee_document', 'select') then raise exception 'POSTCHECK: grant missing. Rolling back.'; end if;
  if has_table_privilege('authenticated', 'wfo.wfo_employee_document', 'insert,update,delete') or has_table_privilege('anon', 'wfo.wfo_employee_document', 'select') then raise exception 'POSTCHECK: unexpected extra privilege. Rolling back.'; end if;
  if not (select relrowsecurity from pg_class where oid = 'wfo.wfo_employee_document'::regclass) then raise exception 'POSTCHECK: RLS off. Rolling back.'; end if;
end $post$;
notify pgrst, 'reload schema';
commit;
