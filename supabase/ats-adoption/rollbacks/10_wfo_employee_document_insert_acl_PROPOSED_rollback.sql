-- Rollback for 10_wfo_employee_document_insert_acl_PROPOSED.sql. Returns the table ACL to its
-- pre-10 state. It does not delete any evidence rows or Storage objects created while 10 was active.

begin;

do $preflight$
begin
  if to_regclass('wfo.wfo_employee_document') is null then
    raise exception 'wfo.wfo_employee_document is missing. Nothing was changed.';
  end if;
  if not exists (
    select 1 from supabase_migrations.schema_migrations
    where version = '20261018160000' and name = 'wfo_employee_document_insert_acl'
  ) then
    raise exception 'Migration ledger row 20261018160000/wfo_employee_document_insert_acl is absent. Refusing to revoke INSERT.';
  end if;
  if not has_table_privilege('authenticated', 'wfo.wfo_employee_document', 'INSERT') then
    raise exception 'authenticated no longer has INSERT on wfo.wfo_employee_document; ACL has drifted. Nothing was changed.';
  end if;
end $preflight$;

revoke insert on table wfo.wfo_employee_document from authenticated;

do $postcheck$
begin
  if has_table_privilege('authenticated', 'wfo.wfo_employee_document', 'INSERT') then
    raise exception 'Postcondition failed: authenticated still has INSERT on wfo.wfo_employee_document.';
  end if;
end $postcheck$;

delete from supabase_migrations.schema_migrations
where version = '20261018160000' and name = 'wfo_employee_document_insert_acl';

notify pgrst, 'reload schema';

commit;
