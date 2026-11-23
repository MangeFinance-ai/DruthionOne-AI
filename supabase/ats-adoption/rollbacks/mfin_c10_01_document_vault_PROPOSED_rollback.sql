-- Rollback for mfin_c10_01_document_vault_PROPOSED.sql
--
-- ⚠️ REFUSES WHILE THE VAULT HOLDS ANYTHING. If bucket mfin-documents contains
-- any object, or mfin.document has any row, this file stops with nothing
-- changed: removing the tables would orphan those files in storage, and
-- deleting them is not this file's decision. Empty the bucket deliberately
-- (Storage API / Dashboard) first, after deciding what happens to the files.
--
-- Removes exactly what C10 added:
--   - the role_interface_privilege rows recorded in mfin.migration_grant_ledger
--     under 'C10' (grants that existed before C10 are untouched), then the ledger;
--   - C7's component key back to mfin.accounting.bank-reconciliation;
--   - the two storage.objects policies, the five functions, the three tables;
--   - the (empty) bucket.
--
-- If the bucket delete fails with "Direct deletion from storage tables is not
-- allowed", the whole rollback is undone (one transaction). Delete the EMPTY
-- bucket mfin-documents in the Dashboard (Storage) and run this file again;
-- it skips the bucket when it is already gone.
begin;

do $$
declare v_objects bigint := 0; v_docs bigint := 0;
begin
  if exists (select 1 from storage.buckets where id = 'mfin-documents') then
    select count(*) into v_objects from storage.objects where bucket_id = 'mfin-documents';
  end if;
  if to_regclass('mfin.document') is not null then
    execute 'select count(*) from mfin.document' into v_docs;
  end if;
  if v_objects > 0 or v_docs > 0 then
    raise exception 'C10 rollback refused: bucket mfin-documents holds % object(s) and mfin.document holds % row(s). Rolling back would orphan those files in storage. Nothing was changed.', v_objects, v_docs;
  end if;
  if to_regclass('mfin.migration_grant_ledger') is null then
    raise exception 'C10 rollback refused: mfin.migration_grant_ledger not found, so the grants C10 added cannot be told apart from older ones. Nothing was changed.';
  end if;
  if exists (select 1 from mfin.migration_grant_ledger where migration_code <> 'C10') then
    raise exception 'C10 rollback refused: mfin.migration_grant_ledger has rows from later files. Roll those back first. Nothing was changed.';
  end if;
  if (select count(*) from admin.application_interface
      where interface_code = 'MFIN_ACC_BANK_RECON' and component_key = 'mfin.accounting.bank_reconciliation') <> 1 then
    raise exception 'C10 rollback refused: MFIN_ACC_BANK_RECON does not carry C10''s component key. Nothing was changed.';
  end if;
end $$;

-- Grants C10 added, and only those.
delete from admin.role_interface_privilege rip
using mfin.migration_grant_ledger g
where g.migration_code = 'C10'
  and rip.role_id = g.role_id and rip.interface_id = g.interface_id and rip.privilege_id = g.privilege_id;
drop table mfin.migration_grant_ledger;

update admin.application_interface
   set component_key = 'mfin.accounting.bank-reconciliation'
 where interface_code = 'MFIN_ACC_BANK_RECON' and component_key = 'mfin.accounting.bank_reconciliation';

drop policy if exists mfin_documents_insert on storage.objects;
drop policy if exists mfin_documents_select on storage.objects;

drop function if exists mfin.fn_mfin_document_register(jsonb);
drop function if exists mfin.fn_mfin_document_list(jsonb);
drop function if exists mfin.fn_mfin_document_soft_delete(jsonb);

-- Dropping a table does not fire its no-delete triggers; the tables are empty (checked above).
drop table mfin.document_link;
drop table mfin.document;
drop table mfin.document_folder;
drop function if exists mfin.fn_mfin_guard_document_no_delete();
drop function if exists mfin.fn_mfin_document_vault_limits();

delete from storage.buckets where id = 'mfin-documents';

do $$
begin
  if to_regclass('mfin.document') is not null or to_regclass('mfin.document_link') is not null
     or to_regclass('mfin.document_folder') is not null or to_regclass('mfin.migration_grant_ledger') is not null then
    raise exception 'Rollback incomplete: a C10 table still exists.';
  end if;
  if exists (select 1 from storage.buckets where id = 'mfin-documents') then
    raise exception 'Rollback incomplete: bucket mfin-documents still exists.';
  end if;
  if exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname like 'mfin_documents_%') then
    raise exception 'Rollback incomplete: mfin_documents_* storage policies remain.';
  end if;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin'
             and p.proname in ('fn_mfin_document_register', 'fn_mfin_document_list', 'fn_mfin_document_soft_delete',
                               'fn_mfin_document_vault_limits', 'fn_mfin_guard_document_no_delete')) then
    raise exception 'Rollback incomplete: a C10 function remains.';
  end if;
  if (select count(*) from admin.application_interface
      where interface_code = 'MFIN_ACC_BANK_RECON' and component_key = 'mfin.accounting.bank-reconciliation') <> 1 then
    raise exception 'Rollback incomplete: MFIN_ACC_BANK_RECON component key not restored.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
