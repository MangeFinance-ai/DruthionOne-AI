-- Rollback: removes only the SELECT grant this repair added.
begin;
do $pre$ begin if not has_table_privilege('authenticated', 'wfo.wfo_employee_document', 'select') then raise exception 'ROLLBACK PRECONDITION: authenticated has no SELECT. Nothing was changed.'; end if; end $pre$;
revoke select on wfo.wfo_employee_document from authenticated;
notify pgrst, 'reload schema';
commit;
