-- Read-only verify for mfin_c10_01_document_vault_PROPOSED.sql. Selects only. Queries 0-4 and 6
-- run before or after applying; 5 and 7 read C10's own tables, so they only work afterwards.
-- (The three RPCs need an authenticated session, so they cannot be called from here.)

-- 0. Before applying: the applying role must bypass RLS and read storage.objects (C10's preflight checks this too).
select current_user, r.rolsuper, r.rolbypassrls,
       has_table_privilege(current_user, 'storage.objects', 'select') as can_select_objects,
       has_table_privilege(current_user, 'storage.buckets', 'insert') as can_insert_buckets
from pg_roles r where r.rolname = current_user;

-- 1. The bucket (expect one private row after applying: 26214400 bytes, 13 MIME types).
select id, name, public, file_size_limit, allowed_mime_types
from storage.buckets where id = 'mfin-documents';

-- 2. EVERY policy on storage.objects. Review them together: a broad permissive policy written
--    for another bucket (one that does not test bucket_id) would also open this one.
select policyname, cmd, roles, qual, with_check
from pg_policies where schemaname = 'storage' and tablename = 'objects'
order by policyname;

-- 3. The three tables: RLS, policies, client privileges (expect authenticated = SELECT only).
select c.relname, c.relrowsecurity as rls,
       (select count(*) from pg_policies p where p.schemaname = 'mfin' and p.tablename = c.relname) as policies,
       has_table_privilege('authenticated', c.oid, 'select') as auth_select,
       has_table_privilege('authenticated', c.oid, 'insert') as auth_insert,
       has_table_privilege('authenticated', c.oid, 'update') as auth_update,
       has_table_privilege('authenticated', c.oid, 'delete') as auth_delete,
       has_table_privilege('anon', c.oid, 'select') as anon_select
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'mfin' and c.relname in ('document', 'document_folder', 'document_link', 'migration_grant_ledger')
order by c.relname;

-- 4. Functions: definer, search_path, who can execute.
select p.oid::regprocedure as signature, p.prosecdef as security_definer, p.proconfig,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute,
       has_function_privilege('anon', p.oid, 'execute') as anon_can_execute
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'mfin' and (p.proname like 'fn_mfin_document%' or p.proname = 'fn_mfin_guard_document_no_delete')
order by 1;

-- 5. MFIN_DOC_VAULT grants, and which of them C10 added.
select r.role_code::text as role_code, p.privilege_code::text as privilege_code, rip.effect, rip.status,
       exists (select 1 from mfin.migration_grant_ledger g
               where g.migration_code = 'C10' and g.role_id = rip.role_id
                 and g.interface_id = rip.interface_id and g.privilege_id = rip.privilege_id) as added_by_c10
from admin.role_interface_privilege rip
join admin.role r on r.role_id = rip.role_id
join admin.privilege p on p.privilege_id = rip.privilege_id
join admin.application_interface ai on ai.interface_id = rip.interface_id
where ai.interface_code = 'MFIN_DOC_VAULT'
order by r.role_code, p.privilege_code;

-- 6. C7's component key (expect mfin.accounting.bank_reconciliation after applying).
select interface_code, component_key, route, status from admin.application_interface
where interface_code in ('MFIN_ACC_BANK_RECON', 'MFIN_DOC_VAULT');

-- 7. Contents, per organization, and storage objects with no registered document
--    (uploaded but never registered: not downloadable, and what a rollback would orphan).
select d.organization_id, d.status, count(*) as documents, sum(d.file_size) as bytes
from mfin.document d group by d.organization_id, d.status order by 1, 2;

select o.name, o.owner_id, o.created_at, o.metadata->>'size' as size, o.metadata->>'mimetype' as mimetype
from storage.objects o
where o.bucket_id = 'mfin-documents'
  and not exists (select 1 from mfin.document d where d.object_path = o.name)
order by o.created_at;
