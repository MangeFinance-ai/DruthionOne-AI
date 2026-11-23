-- Rollback for mfin_c10b_01_download_grants_and_vault_folders_PROPOSED.sql
--
-- ⚠️ REFUSES WHILE ANY FOLDER IS SOFT-DELETED. C10's status check allows only ACTIVE / INACTIVE,
-- and dropping the soft-delete columns would lose who deleted each folder and why (the
-- FOLDER_DELETED audit events would remain). Deciding what happens to those folders is not this
-- file's decision; nothing is changed.
--
-- Removes exactly what C10b added:
--   - the role_interface_privilege rows recorded in mfin.migration_grant_ledger under 'C10b'
--     (DOWNLOAD grants that existed before C10b, including C10's on MFIN_DOC_VAULT, are untouched),
--     then those ledger rows; the ledger table itself is C10's and stays;
--   - the five RPCs, the three triggers and their two functions;
--   - the unique-name and parent indexes, the soft-delete columns and constraints, and puts back
--     C10's document_folder_status_check and table comment.
-- Kept, deliberately: folders created through C10b (ACTIVE rows are valid under C10's shape), the
-- folder each document was moved to, and every mfin.audit_event row.
--
-- Run this BEFORE C10's rollback (C10's refuses while the ledger holds C10b rows).
begin;

do $$
declare v_deleted bigint;
begin
  if to_regclass('mfin.migration_grant_ledger') is null then
    raise exception 'C10b rollback refused: mfin.migration_grant_ledger not found. Nothing was changed.';
  end if;
  if exists (select 1 from mfin.migration_grant_ledger where migration_code not in ('C10', 'C10b')) then
    raise exception 'C10b rollback refused: mfin.migration_grant_ledger has rows from later files. Roll those back first. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'document_folder' and column_name = 'delete_reason') then
    raise exception 'C10b rollback refused: mfin.document_folder has no C10b soft-delete columns; C10b does not look applied. Nothing was changed.';
  end if;
  select count(*) into v_deleted from mfin.document_folder where status = 'DELETED';
  if v_deleted > 0 then
    raise exception 'C10b rollback refused: % folder(s) are soft-deleted. Nothing was changed.', v_deleted;
  end if;
end $$;

-- Grants C10b added, and only those.
delete from admin.role_interface_privilege rip
using mfin.migration_grant_ledger g
where g.migration_code = 'C10b'
  and rip.role_id = g.role_id and rip.interface_id = g.interface_id and rip.privilege_id = g.privilege_id;
delete from mfin.migration_grant_ledger where migration_code = 'C10b';

drop function if exists mfin.fn_mfin_document_folder_create(jsonb);
drop function if exists mfin.fn_mfin_document_folder_rename(jsonb);
drop function if exists mfin.fn_mfin_document_folder_soft_delete(jsonb);
drop function if exists mfin.fn_mfin_document_move(jsonb);
drop function if exists mfin.fn_mfin_document_folder_list(jsonb);

drop trigger if exists trg_mfin_document_folder_active on mfin.document;
drop trigger if exists trg_mfin_document_folder_parent_active on mfin.document_folder;
drop trigger if exists trg_mfin_document_folder_no_delete on mfin.document_folder;
drop function if exists mfin.fn_mfin_guard_document_folder_active();
drop function if exists mfin.fn_mfin_guard_document_folder_no_delete();

drop index if exists mfin.uq_mfin_document_folder_active_name;
drop index if exists mfin.idx_mfin_document_folder_parent;

alter table mfin.document_folder
  drop constraint if exists chk_mfin_document_folder_soft_delete,
  drop constraint if exists chk_mfin_document_folder_status,
  drop column if exists deleted_by,
  drop column if exists deleted_at,
  drop column if exists delete_reason,
  add constraint document_folder_status_check check (status in ('ACTIVE', 'INACTIVE'));

comment on table mfin.document_folder is
  'Document Vault folders (C10). No management function yet, so empty until one is added.';

do $$
begin
  if exists (select 1 from mfin.migration_grant_ledger where migration_code = 'C10b') then
    raise exception 'Rollback incomplete: C10b ledger rows remain.';
  end if;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin'
             and p.proname in ('fn_mfin_document_folder_create', 'fn_mfin_document_folder_rename', 'fn_mfin_document_folder_soft_delete',
                               'fn_mfin_document_move', 'fn_mfin_document_folder_list',
                               'fn_mfin_guard_document_folder_no_delete', 'fn_mfin_guard_document_folder_active')) then
    raise exception 'Rollback incomplete: a C10b function remains.';
  end if;
  if exists (select 1 from pg_trigger where not tgisinternal
             and tgname in ('trg_mfin_document_folder_no_delete', 'trg_mfin_document_folder_active', 'trg_mfin_document_folder_parent_active')) then
    raise exception 'Rollback incomplete: a C10b trigger remains.';
  end if;
  if exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'document_folder'
             and column_name in ('deleted_by', 'deleted_at', 'delete_reason')) then
    raise exception 'Rollback incomplete: soft-delete columns remain on mfin.document_folder.';
  end if;
  if (select pg_get_constraintdef(c.oid) from pg_constraint c
      where c.conrelid = 'mfin.document_folder'::regclass and c.conname = 'document_folder_status_check')
     is distinct from 'CHECK ((status = ANY (ARRAY[''ACTIVE''::text, ''INACTIVE''::text])))' then
    raise exception 'Rollback incomplete: C10''s document_folder_status_check was not restored.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
