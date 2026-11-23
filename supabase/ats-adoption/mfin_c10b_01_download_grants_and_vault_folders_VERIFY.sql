-- Read-only verify for mfin_c10b_01_download_grants_and_vault_folders_PROPOSED.sql. Selects only.
-- Queries 0-2 run before or after applying; 3-6 read what C10b adds, so they only work afterwards.
-- (The five RPCs need an authenticated session, so they cannot be called from here.)

-- 0. Before applying: C10 and C13 live (expect every row true).
select 'mfin.document' as what, to_regclass('mfin.document') is not null as present
union all select 'mfin.document_folder', to_regclass('mfin.document_folder') is not null
union all select 'mfin.migration_grant_ledger', to_regclass('mfin.migration_grant_ledger') is not null
union all select 'bucket mfin-documents', exists (select 1 from storage.buckets where id = 'mfin-documents')
union all select 'C13 ' || f, exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = f)
  from unnest(array['fn_mfin_bank_recon_report', 'fn_mfin_report_export']) f;

-- 1. MFIN_ADMIN and FINAD on every target interface: does each hold READ (directly or via
--    FULL_ACCESS) and DOWNLOAD, and which DOWNLOAD rows C10b added. A row with has_read = false
--    means DOWNLOAD alone cannot export there (C13's export also needs READ).
select ai.interface_code, r.role_code::text as role_code,
       exists (select 1 from admin.role_interface_privilege rip join admin.privilege p on p.privilege_id = rip.privilege_id
               where rip.role_id = r.role_id and rip.interface_id = ai.interface_id and rip.status = true and rip.effect = 'ALLOW'
                 and p.privilege_code::text in ('READ', 'FULL_ACCESS')) as has_read,
       exists (select 1 from admin.role_interface_privilege rip join admin.privilege p on p.privilege_id = rip.privilege_id
               where rip.role_id = r.role_id and rip.interface_id = ai.interface_id and rip.status = true and rip.effect = 'ALLOW'
                 and p.privilege_code::text = 'DOWNLOAD') as has_download,
       exists (select 1 from mfin.migration_grant_ledger g
               where g.migration_code = 'C10b' and g.role_id = r.role_id and g.interface_id = ai.interface_id) as added_by_c10b
from admin.application_interface ai
join admin.application a on a.application_id = ai.application_id and a.application_code = 'MFIN'
cross join admin.role r
where ai.status = true
  and (ai.interface_code in ('MFIN_MI_STATEMENT', 'MFIN_MO_STATEMENT', 'MFIN_DOC_VAULT', 'MFIN_ACC_BANK_RECON')
       or ai.interface_code like 'MFIN\_RPT\_%')
  and r.role_code::text in ('MFIN_ADMIN', 'FINAD')
order by ai.interface_code, r.role_code;

-- 2. Every ledger row, by file (C10 and C10b).
select g.migration_code, r.role_code::text as role_code, ai.interface_code, p.privilege_code::text as privilege_code, g.inserted_at
from mfin.migration_grant_ledger g
join admin.role r on r.role_id = g.role_id
join admin.application_interface ai on ai.interface_id = g.interface_id
join admin.privilege p on p.privilege_id = g.privilege_id
order by g.migration_code, ai.interface_code, r.role_code, p.privilege_code;

-- 3. mfin.document_folder: columns, constraints, indexes, triggers.
select column_name, data_type, is_nullable from information_schema.columns
where table_schema = 'mfin' and table_name = 'document_folder' order by ordinal_position;

select conname, pg_get_constraintdef(oid) as definition from pg_constraint
where conrelid = 'mfin.document_folder'::regclass and contype = 'c' order by conname;

select indexname, indexdef from pg_indexes where schemaname = 'mfin' and tablename = 'document_folder' order by indexname;

select tgrelid::regclass as on_table, tgname, pg_get_triggerdef(oid) as definition from pg_trigger
where not tgisinternal and tgrelid in ('mfin.document'::regclass, 'mfin.document_folder'::regclass) order by 1, 2;

-- 4. RLS and client privileges on mfin.document_folder (expect rls true, 3 policies, SELECT only).
select c.relrowsecurity as rls,
       (select count(*) from pg_policies p where p.schemaname = 'mfin' and p.tablename = 'document_folder') as policies,
       has_table_privilege('authenticated', c.oid, 'select') as auth_select,
       has_table_privilege('authenticated', c.oid, 'insert') as auth_insert,
       has_table_privilege('authenticated', c.oid, 'update') as auth_update,
       has_table_privilege('authenticated', c.oid, 'delete') as auth_delete,
       has_table_privilege('anon', c.oid, 'select') as anon_select
from pg_class c where c.oid = 'mfin.document_folder'::regclass;

-- 5. Functions: definer, search_path, who can execute (RPCs: authenticated only; guards: nobody).
select p.oid::regprocedure as signature, p.prosecdef as security_definer, p.proconfig,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute,
       has_function_privilege('anon', p.oid, 'execute') as anon_can_execute
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'mfin'
  and p.proname in ('fn_mfin_document_folder_create', 'fn_mfin_document_folder_rename', 'fn_mfin_document_folder_soft_delete',
                    'fn_mfin_document_move', 'fn_mfin_document_folder_list',
                    'fn_mfin_guard_document_folder_no_delete', 'fn_mfin_guard_document_folder_active')
order by 1;

-- 6. Contents: folders per organization and status, active documents per folder, folder audit trail.
select f.organization_id, f.status, count(*) as folders from mfin.document_folder f group by 1, 2 order by 1, 2;

select f.organization_id, f.folder_name, f.status,
       (select count(*) from mfin.document d where d.document_folder_id = f.id and d.status = 'ACTIVE') as active_documents
from mfin.document_folder f order by f.organization_id, lower(f.folder_name);

select e.organization_id, e.event_type, e.entity_id, e.actor, e.occurred_at, e.detail
from mfin.audit_event e
where e.event_type in ('FOLDER_CREATED', 'FOLDER_RENAMED', 'FOLDER_DELETED', 'DOCUMENT_MOVED')
order by e.occurred_at desc limit 100;
