-- Druthion One / MFin Build Playbook C10 — Document Vault backend.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c10_01_document_vault_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c10_01_document_vault_VERIFY.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- The Document Vault screen (MFIN_DOC_VAULT, component_key
-- mfin.documents.vault, already registered by 20260912100000 and present in
-- the frontend registry) has nothing behind it. Confirmed by the owner,
-- read-only against production on 2026-10-23:
--   - mfin.document, mfin.document_folder and mfin.document_link do NOT
--     exist live, although docs/new-database-onboarding/06_mfin_tables.sql
--     and the frontend contracts (mfin-contracts.ts) describe them. The only
--     mfin tables with "doc" in the name are document_request (idempotency
--     claims for the create RPCs, 20260930239000) and document_sequence
--     (numbering for invoices, bills, receipts, payments and credit notes via
--     fn_mfin_issue_document_number). Neither is about stored files, and a
--     vault file has no business number, so neither is reused here.
--   - No MFin storage bucket exists. employee-documents is private but has
--     neither a size limit nor a MIME list; this bucket sets both.
-- The owner chose to CREATE the three tables in the shape 06_mfin_tables.sql
-- and mfin-contracts.ts describe, so the existing screen's types fit
-- unchanged, with legal_entity_id and the soft-delete fields added from the
-- start.
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
--
-- ============================================================================
-- HOW A FILE GETS INTO THE VAULT
-- ============================================================================
--   1. The frontend mints a uuid (the document id) and uploads the file
--      straight to Storage, bucket mfin-documents, at
--        <organization_id>/<entity_type>/<entity_id or none>/<document id>-<key name>
--      The storage INSERT policy allows that only into the caller's ACTIVE
--      organization's folder, only with CREATE on MFIN_DOC_VAULT, only at
--      that depth and only under a known entity type. The bucket itself
--      enforces the size limit and the MIME list.
--   2. The frontend calls mfin.fn_mfin_document_register. It re-checks
--      everything: privilege, organization, path shape, the linked record
--      exists in this organization, size and MIME against the same limits,
--      that the storage object really exists, was uploaded by this caller,
--      and has the size and MIME type being claimed. Only then does it write
--      mfin.document (and one mfin.document_link for the linked record).
--   3. Download: the storage SELECT policy (which signed URLs go through)
--      allows a file only in the caller's active organization, only with
--      DOWNLOAD, and only while a registered, not-deleted mfin.document row
--      points at it. An uploaded-but-never-registered object and a
--      soft-deleted document's object cannot be downloaded.
--   There is no storage UPDATE or DELETE policy: files cannot be overwritten
--   or removed through the API. Soft delete hides the document; the object
--   stays in storage (see DECISIONS below).
--
-- Entity types (the path's second segment, document_link.related_record_type):
--   ar_invoice (invoice), ap_invoice (bill), receipt, payment,
--   bank_statement, bank_reconciliation, journal_entry, or none.
-- These are the table names, the same words document_link.related_record_type
-- uses in mfin-contracts.ts ("'ar_invoice', 'vendor', … the source's own word").
--
-- Privileges on MFIN_DOC_VAULT: READ = list; CREATE = upload + register;
-- DOWNLOAD = fetch the file; DELETE = soft delete. IMPORT is not used.
--
-- ============================================================================
-- DECISIONS THIS FILE MAKES (flagged for the owner)
-- ============================================================================
--   D1  Limits: 25 MB (26,214,400 bytes); MIME types: PDF, PNG, JPEG, WebP,
--       HEIC, TIFF, CSV, plain text, XML (application/ and text/), XLSX, XLS
--       and DOCX. application/vnd.ms-excel is included because Windows
--       browsers report .csv files with it. SVG, HTML, archives, legacy .doc
--       and macro-enabled Office types are excluded. One source of truth:
--       mfin.fn_mfin_document_vault_limits(); the bucket is created from it
--       and PART 9 asserts they agree.
--   D2  "Full" = FULL_ACCESS **plus DOWNLOAD**. admin.fn_effective_interface_privileges
--       expands FULL_ACCESS to CREATE/READ/UPDATE/DELETE only, so FULL_ACCESS
--       alone could not download a file. (The same gap means MFIN_ADMIN and
--       FINAD hold no DOWNLOAD on C4's and C9's statements.)
--   D3  Grants are only added, never removed or changed. Each inserted row is
--       recorded in mfin.migration_grant_ledger so the rollback removes
--       exactly what this file added and nothing that P2_05 or anyone else
--       granted.
--   D4  document_type_code is required but not a fixed list: an upper-case
--       code (^[A-Z][A-Z0-9_]{1,39}$), e.g. INVOICE, CONTRACT, TAX_FILING.
--   D5  The checksum is the client's SHA-256 (64 lower-case hex). The server
--       cannot read the bytes to verify it; size and MIME type ARE checked
--       against the stored object's own metadata.
--   D6  Folders: the table exists (the screen lists folders), but there is no
--       folder-management function yet, so it stays empty. register accepts
--       an optional folderId and checks it belongs to the organization.
--   D7  Soft-deleted files stay in storage forever (no API path removes
--       them); purging, if ever wanted, is an operator procedure.
--   D8  admin.fn_delete_organization_cascade is NOT extended here (C7 did not
--       extend it for its tables either). Deleting an organization that has
--       vault rows fails on the foreign keys, i.e. closed, and its storage
--       objects would need removing through the Storage API. Teaching the
--       cascade about C7's and C10's tables needs its own md5-guarded file.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight (drift guards).
--   PART 2  Tables: mfin.document_folder, mfin.document, mfin.document_link.
--   PART 3  No-hard-delete triggers; RLS; table privileges (SELECT only).
--   PART 4  mfin.fn_mfin_document_vault_limits() — internal, the one copy of D1.
--   PART 5  The bucket (from PART 4) and its storage.objects policies.
--   PART 6  fn_mfin_document_register, fn_mfin_document_list, fn_mfin_document_soft_delete.
--   PART 7  Grants on MFIN_DOC_VAULT (additive, ledgered).
--   PART 8  C7 component key: mfin.accounting.bank-reconciliation -> mfin.accounting.bank_reconciliation.
--   PART 9  Closing assertions. None of them calls anything that reads auth.uid().
--
-- Schema: mfin, admin, storage. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_application_id bigint; v_count int; v_missing text;
begin
  select application_id into v_application_id from admin.application where application_code = 'MFIN' and status = true;
  if v_application_id is null then raise exception 'C10 preflight: the MFIN application row is missing or inactive. Nothing was changed.'; end if;

  select count(*) into v_count from admin.application_interface
  where application_id = v_application_id and interface_code = 'MFIN_DOC_VAULT' and status = true
    and component_key = 'mfin.documents.vault';
  if v_count <> 1 then
    raise exception 'C10 preflight: expected exactly one active MFIN_DOC_VAULT interface with component_key mfin.documents.vault, found %. Nothing was changed.', v_count;
  end if;

  select string_agg(t, ', ') into v_missing
  from unnest(array['document', 'document_folder', 'document_link', 'migration_grant_ledger']) t
  where to_regclass('mfin.' || t) is not null;
  if v_missing is not null then
    raise exception 'C10 preflight: table(s) already exist: mfin.%. Nothing was changed.', v_missing;
  end if;

  if exists (select 1 from storage.buckets where id = 'mfin-documents' or name = 'mfin-documents') then
    raise exception 'C10 preflight: a storage bucket named mfin-documents already exists. Nothing was changed.';
  end if;
  if exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname like 'mfin_documents_%') then
    raise exception 'C10 preflight: storage.objects already has mfin_documents_* policies. Nothing was changed.';
  end if;

  select string_agg(f, ', ') into v_missing
  from unnest(array['fn_mfin_document_register', 'fn_mfin_document_list', 'fn_mfin_document_soft_delete',
                    'fn_mfin_document_vault_limits', 'fn_mfin_guard_document_no_delete']) f
  where exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = f);
  if v_missing is not null then
    raise exception 'C10 preflight: function(s) already exist: %. Nothing was changed.', v_missing;
  end if;

  -- Helpers this file calls.
  select string_agg(x.s || '.' || x.f, ', ') into v_missing
  from (values ('mfin', 'fn_mfin_read_org'), ('mfin', 'fn_mfin_write_org'), ('mfin', 'fn_mfin_privileged_orgs'),
               ('mfin', 'fn_mfin_assert_payload_keys'), ('mfin', 'fn_mfin_log_audit_event'),
               ('admin', 'fn_caller_organization_id'), ('admin', 'fn_session_must_change_password'),
               ('storage', 'foldername')) as x(s, f)
  where not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = x.s and p.proname = x.f);
  if v_missing is not null then
    raise exception 'C10 preflight: helper function(s) not found: %. Nothing was changed.', v_missing;
  end if;

  -- Every column the functions and policies read. plpgsql only finds a wrong name at call time.
  select string_agg(e.s || '.' || e.t || '.' || e.c, ', ' order by e.s, e.t, e.c) into v_missing
  from (values
    ('mfin', 'ar_invoice', 'id'), ('mfin', 'ar_invoice', 'organization_id'),
    ('mfin', 'ap_invoice', 'id'), ('mfin', 'ap_invoice', 'organization_id'),
    ('mfin', 'receipt', 'id'), ('mfin', 'receipt', 'organization_id'),
    ('mfin', 'payment', 'id'), ('mfin', 'payment', 'organization_id'),
    ('mfin', 'bank_statement', 'id'), ('mfin', 'bank_statement', 'organization_id'),
    ('mfin', 'bank_reconciliation', 'id'), ('mfin', 'bank_reconciliation', 'organization_id'),
    ('mfin', 'journal_entry', 'id'), ('mfin', 'journal_entry', 'organization_id'),
    ('mfin', 'legal_entity', 'id'), ('mfin', 'legal_entity', 'organization_id'),
    ('mfin', 'fiscal_year', 'id'),
    ('storage', 'buckets', 'id'), ('storage', 'buckets', 'name'), ('storage', 'buckets', 'public'),
    ('storage', 'buckets', 'file_size_limit'), ('storage', 'buckets', 'allowed_mime_types'),
    ('storage', 'objects', 'bucket_id'), ('storage', 'objects', 'name'), ('storage', 'objects', 'owner_id'),
    ('storage', 'objects', 'metadata')
  ) as e(s, t, c)
  where not exists (select 1 from information_schema.columns ic
                    where ic.table_schema = e.s and ic.table_name = e.t and ic.column_name = e.c);
  if v_missing is not null then
    raise exception 'C10 preflight (schema drift): column(s) not found: %. Nothing was changed.', v_missing;
  end if;

  -- fn_mfin_document_register runs as the role applying this file and reads storage.objects,
  -- which Supabase's storage role owns and guards with RLS. Unless that role bypasses RLS,
  -- every lookup would come back empty ("No uploaded file") for a reason unrelated to the upload.
  if not exists (select 1 from pg_roles where rolname = current_user and (rolsuper or rolbypassrls)) then
    raise exception 'C10 preflight: % neither is superuser nor has BYPASSRLS, so fn_mfin_document_register could not see storage.objects. Apply as postgres. Nothing was changed.', current_user;
  end if;
  if not has_table_privilege(current_user, 'storage.objects', 'select') or not has_table_privilege(current_user, 'storage.buckets', 'insert') then
    raise exception 'C10 preflight: % lacks SELECT on storage.objects or INSERT on storage.buckets. Nothing was changed.', current_user;
  end if;

  -- C7's component key, renamed in PART 8.
  select count(*) into v_count from admin.application_interface
  where interface_code = 'MFIN_ACC_BANK_RECON' and component_key = 'mfin.accounting.bank-reconciliation';
  if v_count <> 1 then
    raise exception 'C10 preflight: expected exactly one MFIN_ACC_BANK_RECON row with component_key mfin.accounting.bank-reconciliation, found %. Nothing was changed.', v_count;
  end if;
  if exists (select 1 from admin.application_interface where component_key = 'mfin.accounting.bank_reconciliation') then
    raise exception 'C10 preflight: component_key mfin.accounting.bank_reconciliation is already in use. Nothing was changed.';
  end if;

  select string_agg(x.code, ', ' order by x.code) into v_missing
  from unnest(array['OWNER', 'ACCOUNTANT', 'MFIN_ADMIN', 'FINAD', 'AR_ADMIN', 'AP_ADMIN', 'CONTROLLER', 'AUDITOR']) as x(code)
  where not exists (select 1 from admin.role r where r.role_code::text = x.code);
  if v_missing is not null then
    raise exception 'C10 preflight: role code(s) not found: %. Nothing was changed.', v_missing;
  end if;
  select string_agg(x.code, ', ' order by x.code) into v_missing
  from unnest(array['FULL_ACCESS', 'READ', 'CREATE', 'DOWNLOAD']) as x(code)
  where not exists (select 1 from admin.privilege p where p.privilege_code::text = x.code);
  if v_missing is not null then
    raise exception 'C10 preflight: privilege code(s) not found: %. Nothing was changed.', v_missing;
  end if;
end $$;

-- ============================================================================
-- PART 2 — Tables. Shape from 06_mfin_tables.sql / mfin-contracts.ts, plus
-- legal_entity_id, soft-delete fields and document_link.organization_id (for RLS).
-- ============================================================================
create table mfin.document_folder (
  id               uuid primary key default gen_random_uuid(),
  organization_id  bigint not null references admin.organization (organization_id),
  parent_folder_id uuid references mfin.document_folder (id),
  folder_name      text not null check (btrim(folder_name) <> ''),
  folder_type_code text not null,
  fiscal_year_id   uuid references mfin.fiscal_year (id),
  quarter_number   integer check (quarter_number between 1 and 4),
  status           text not null default 'ACTIVE' check (status in ('ACTIVE', 'INACTIVE')),
  created_at       timestamptz not null default now(),
  created_by       uuid not null,
  updated_at       timestamptz not null default now(),
  updated_by       uuid not null
);

create table mfin.document (
  id                 uuid primary key default gen_random_uuid(),
  organization_id    bigint not null references admin.organization (organization_id),
  legal_entity_id    uuid references mfin.legal_entity (id),
  document_folder_id uuid references mfin.document_folder (id),
  object_path        text not null unique,
  file_name          text not null check (btrim(file_name) <> ''),
  mime_type          text not null,
  file_size          bigint not null check (file_size > 0),
  checksum           text not null check (checksum ~ '^[0-9a-f]{64}$'),
  document_type_code text not null check (document_type_code ~ '^[A-Z][A-Z0-9_]{1,39}$'),
  document_date      date,
  uploaded_by        uuid not null,
  uploaded_at        timestamptz not null default now(),
  status             text not null default 'ACTIVE' check (status in ('ACTIVE', 'DELETED')),
  deleted_by         uuid,
  deleted_at         timestamptz,
  delete_reason      text,
  created_at         timestamptz not null default now(),
  created_by         uuid not null,
  updated_at         timestamptz not null default now(),
  updated_by         uuid not null,
  constraint chk_mfin_document_soft_delete check (
    (status = 'ACTIVE' and deleted_by is null and deleted_at is null and delete_reason is null)
    or (status = 'DELETED' and deleted_by is not null and deleted_at is not null and btrim(coalesce(delete_reason, '')) <> '')
  )
);

create table mfin.document_link (
  id                  uuid primary key default gen_random_uuid(),
  organization_id     bigint not null references admin.organization (organization_id),
  document_id         uuid not null references mfin.document (id),
  related_record_type text not null check (related_record_type in
    ('ar_invoice', 'ap_invoice', 'receipt', 'payment', 'bank_statement', 'bank_reconciliation', 'journal_entry')),
  related_record_id   uuid not null,
  status              text not null default 'ACTIVE' check (status in ('ACTIVE', 'INACTIVE')),
  created_at          timestamptz not null default now(),
  created_by          uuid not null,
  updated_at          timestamptz not null default now(),
  updated_by          uuid not null,
  constraint uq_mfin_document_link unique (document_id, related_record_type, related_record_id)
);

create index idx_mfin_document_org_uploaded on mfin.document (organization_id, uploaded_at desc);
create index idx_mfin_document_document_folder_id on mfin.document (document_folder_id);
create index idx_mfin_document_link_record on mfin.document_link (related_record_type, related_record_id);
create index idx_mfin_document_link_document on mfin.document_link (document_id);
create index idx_mfin_document_folder_org on mfin.document_folder (organization_id);
create index idx_mfin_document_folder_fiscal_year_id on mfin.document_folder (fiscal_year_id);

comment on table mfin.document is
  'Document Vault file metadata (C10). One row per registered storage object in bucket mfin-documents. Written only by fn_mfin_document_register / fn_mfin_document_soft_delete. Never hard-deleted.';
comment on table mfin.document_link is
  'What a vault document is attached to (C10): related_record_type is the record''s table name. Written only by fn_mfin_document_register. Never hard-deleted.';
comment on table mfin.document_folder is
  'Document Vault folders (C10). No management function yet, so empty until one is added.';

-- Internal, for this file's additive grants (D3). No client access.
create table mfin.migration_grant_ledger (
  migration_code text not null,
  role_id        bigint not null,
  interface_id   bigint not null,
  privilege_id   bigint not null,
  inserted_at    timestamptz not null default now(),
  primary key (migration_code, role_id, interface_id, privilege_id)
);
comment on table mfin.migration_grant_ledger is
  'Which role_interface_privilege rows a proposed file inserted, so its rollback removes exactly those. Internal: no client access.';

-- ============================================================================
-- PART 3 — No hard deletes; RLS; table privileges.
-- ============================================================================
create or replace function mfin.fn_mfin_guard_document_no_delete()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
begin
  raise exception 'Vault % rows are never deleted. Use fn_mfin_document_soft_delete.', tg_table_name using errcode = '42501';
end;
$function$;
revoke all on function mfin.fn_mfin_guard_document_no_delete() from public, anon, authenticated;

create trigger trg_mfin_document_no_delete before delete on mfin.document
  for each row execute function mfin.fn_mfin_guard_document_no_delete();
create trigger trg_mfin_document_link_no_delete before delete on mfin.document_link
  for each row execute function mfin.fn_mfin_guard_document_no_delete();

alter table mfin.document_folder enable row level security;
alter table mfin.document enable row level security;
alter table mfin.document_link enable row level security;
alter table mfin.migration_grant_ledger enable row level security;

create policy mfin_document_folder_active_organization_only on mfin.document_folder
  as restrictive for all to authenticated using (organization_id = admin.fn_caller_organization_id());
create policy mfin_document_folder_must_change_password_guard on mfin.document_folder
  as restrictive for all to authenticated using (admin.fn_session_must_change_password() is not true);
create policy mfin_document_folder_select on mfin.document_folder
  as permissive for select to authenticated using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_DOC_VAULT'], 'READ')));

create policy mfin_document_active_organization_only on mfin.document
  as restrictive for all to authenticated using (organization_id = admin.fn_caller_organization_id());
create policy mfin_document_must_change_password_guard on mfin.document
  as restrictive for all to authenticated using (admin.fn_session_must_change_password() is not true);
create policy mfin_document_select on mfin.document
  as permissive for select to authenticated using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_DOC_VAULT'], 'READ')));

create policy mfin_document_link_active_organization_only on mfin.document_link
  as restrictive for all to authenticated using (organization_id = admin.fn_caller_organization_id());
create policy mfin_document_link_must_change_password_guard on mfin.document_link
  as restrictive for all to authenticated using (admin.fn_session_must_change_password() is not true);
create policy mfin_document_link_select on mfin.document_link
  as permissive for select to authenticated using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_DOC_VAULT'], 'READ')));

-- SELECT only, and only through RLS. Every write goes through the PART 6 functions.
revoke all on mfin.document_folder, mfin.document, mfin.document_link, mfin.migration_grant_ledger from public, anon, authenticated;
grant select on mfin.document_folder, mfin.document, mfin.document_link to authenticated;

-- ============================================================================
-- PART 4 — The one copy of the limits (D1). Internal: not executable by clients.
-- ============================================================================
create or replace function mfin.fn_mfin_document_vault_limits()
returns jsonb
language sql
immutable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
  select jsonb_build_object(
    'bucket', 'mfin-documents',
    'maxBytes', 26214400,
    'mimeTypes', jsonb_build_array(
      'application/pdf',
      'image/png', 'image/jpeg', 'image/webp', 'image/heic', 'image/tiff',
      'text/csv', 'text/plain', 'application/xml', 'text/xml',
      'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      'application/vnd.ms-excel',
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document'),
    'entityTypes', jsonb_build_array(
      'ar_invoice', 'ap_invoice', 'receipt', 'payment', 'bank_statement', 'bank_reconciliation', 'journal_entry', 'none')
  );
$function$;
-- ⚠️ Constants only: no data, no caller context. Not granted to anyone, so the org /
-- password / privilege rechecks every client-callable function carries do not apply.
revoke all on function mfin.fn_mfin_document_vault_limits() from public, anon, authenticated;

-- ============================================================================
-- PART 5 — The bucket and its storage policies.
-- ============================================================================
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
select l->>'bucket', l->>'bucket', false, (l->>'maxBytes')::bigint,
       array(select jsonb_array_elements_text(l->'mimeTypes'))
from (select mfin.fn_mfin_document_vault_limits() as l) x;

-- Upload: own active organization's folder, CREATE on MFIN_DOC_VAULT, path
-- <org>/<entity_type>/<entity_id|none>/<file>, known entity type.
create policy mfin_documents_insert on storage.objects
  as permissive for insert to authenticated
  with check (
    bucket_id = 'mfin-documents'
    and admin.fn_session_must_change_password() is not true
    and array_length(storage.foldername(name), 1) = 3
    and (storage.foldername(name))[1] = admin.fn_caller_organization_id()::text
    and (storage.foldername(name))[1] = any (mfin.fn_mfin_privileged_orgs(array['MFIN_DOC_VAULT'], 'CREATE')::text[])
    and (storage.foldername(name))[2] = any (array['ar_invoice', 'ap_invoice', 'receipt', 'payment', 'bank_statement',
                                                   'bank_reconciliation', 'journal_entry', 'none'])
  );

-- Download (and signed URLs): own active organization, DOWNLOAD on MFIN_DOC_VAULT,
-- and only while a registered, not-deleted document points at the object.
create policy mfin_documents_select on storage.objects
  as permissive for select to authenticated
  using (
    bucket_id = 'mfin-documents'
    and admin.fn_session_must_change_password() is not true
    and (storage.foldername(name))[1] = admin.fn_caller_organization_id()::text
    and (storage.foldername(name))[1] = any (mfin.fn_mfin_privileged_orgs(array['MFIN_DOC_VAULT'], 'DOWNLOAD')::text[])
    and exists (select 1 from mfin.document d where d.object_path = objects.name and d.status = 'ACTIVE')
  );
-- No UPDATE and no DELETE policy: objects in this bucket cannot be overwritten or removed via the API.

-- ============================================================================
-- PART 6 — Functions.
-- ============================================================================
create or replace function mfin.fn_mfin_document_register(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_actor uuid := auth.uid();
  v_limits jsonb := mfin.fn_mfin_document_vault_limits();
  v_id uuid;
  v_path text;
  v_parts text[];
  v_type text;
  v_entity uuid;
  v_name text;
  v_mime text;
  v_size bigint;
  v_checksum text;
  v_doc_type text;
  v_doc_date date;
  v_le uuid;
  v_folder uuid;
  v_obj record;
  v_ok boolean;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload,
    array['documentId', 'objectPath', 'fileName', 'mimeType', 'fileSize', 'checksum', 'documentTypeCode',
          'documentDate', 'entityType', 'entityId', 'legalEntityId', 'folderId'], 'The upload');
  -- Authenticated, active app user, active organization, CREATE on MFIN_DOC_VAULT.
  v_org := mfin.fn_mfin_write_org('MFIN_DOC_VAULT', 'CREATE');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;

  v_id := nullif(p_payload->>'documentId', '')::uuid;
  v_path := nullif(p_payload->>'objectPath', '');
  v_type := coalesce(nullif(p_payload->>'entityType', ''), 'none');
  v_entity := nullif(p_payload->>'entityId', '')::uuid;
  v_name := nullif(btrim(coalesce(p_payload->>'fileName', '')), '');
  v_mime := lower(nullif(btrim(coalesce(p_payload->>'mimeType', '')), ''));
  v_size := nullif(p_payload->>'fileSize', '')::bigint;
  v_checksum := lower(nullif(btrim(coalesce(p_payload->>'checksum', '')), ''));
  v_doc_type := upper(nullif(btrim(coalesce(p_payload->>'documentTypeCode', '')), ''));
  v_doc_date := nullif(p_payload->>'documentDate', '')::date;
  v_le := nullif(p_payload->>'legalEntityId', '')::uuid;
  v_folder := nullif(p_payload->>'folderId', '')::uuid;

  if v_id is null or v_path is null or v_name is null or v_mime is null or v_size is null
     or v_checksum is null or v_doc_type is null then
    raise exception 'documentId, objectPath, fileName, mimeType, fileSize, checksum and documentTypeCode are required.'
      using errcode = 'null_value_not_allowed';
  end if;
  if length(v_name) > 255 or v_name ~ '[/\\[:cntrl:]]' then
    raise exception 'The file name must be at most 255 characters with no slashes or control characters.' using errcode = '23514';
  end if;
  if v_checksum !~ '^[0-9a-f]{64}$' then
    raise exception 'checksum must be the file''s SHA-256 as 64 hexadecimal characters.' using errcode = '23514';
  end if;
  if v_doc_type !~ '^[A-Z][A-Z0-9_]{1,39}$' then
    raise exception 'documentTypeCode must be an upper-case code such as INVOICE or CONTRACT.' using errcode = '23514';
  end if;
  if v_size <= 0 or v_size > (v_limits->>'maxBytes')::bigint then
    raise exception 'The file is % bytes; the limit is % bytes.', v_size, v_limits->>'maxBytes' using errcode = '23514';
  end if;
  if not (v_limits->'mimeTypes') ? v_mime then
    raise exception 'Files of type % cannot be stored in the vault.', v_mime using errcode = '23514';
  end if;
  if not (v_limits->'entityTypes') ? v_type then
    raise exception 'Unknown entity type %.', v_type using errcode = '23514';
  end if;
  if (v_type = 'none') <> (v_entity is null) then
    raise exception 'entityId is required with an entity type, and must be empty when entityType is none.' using errcode = '23514';
  end if;

  -- Path: <org>/<entity_type>/<entity_id|none>/<documentId>-<key name>
  v_parts := string_to_array(v_path, '/');
  if length(v_path) > 1024 or array_length(v_parts, 1) <> 4
     or v_parts[1] <> v_org::text
     or v_parts[2] <> v_type
     or v_parts[3] <> coalesce(v_entity::text, 'none')
     or left(v_parts[4], 37) <> v_id::text || '-'
     or length(v_parts[4]) < 38 then
    raise exception 'objectPath must be %/%/%/%-<file name>.', v_org, v_type, coalesce(v_entity::text, 'none'), v_id
      using errcode = '23514';
  end if;

  -- The linked record exists in this organization.
  v_ok := case v_type
    when 'none'                then true
    when 'ar_invoice'          then exists (select 1 from mfin.ar_invoice x where x.id = v_entity and x.organization_id = v_org)
    when 'ap_invoice'          then exists (select 1 from mfin.ap_invoice x where x.id = v_entity and x.organization_id = v_org)
    when 'receipt'             then exists (select 1 from mfin.receipt x where x.id = v_entity and x.organization_id = v_org)
    when 'payment'             then exists (select 1 from mfin.payment x where x.id = v_entity and x.organization_id = v_org)
    when 'bank_statement'      then exists (select 1 from mfin.bank_statement x where x.id = v_entity and x.organization_id = v_org)
    when 'bank_reconciliation' then exists (select 1 from mfin.bank_reconciliation x where x.id = v_entity and x.organization_id = v_org)
    when 'journal_entry'       then exists (select 1 from mfin.journal_entry x where x.id = v_entity and x.organization_id = v_org)
    else false
  end;
  if not v_ok then
    raise exception 'That % does not exist in this organization.', v_type using errcode = 'foreign_key_violation';
  end if;
  if v_le is not null and not exists (select 1 from mfin.legal_entity le where le.id = v_le and le.organization_id = v_org) then
    raise exception 'That legal entity does not belong to the current organization.' using errcode = 'foreign_key_violation';
  end if;
  if v_folder is not null and not exists (select 1 from mfin.document_folder f where f.id = v_folder and f.organization_id = v_org and f.status = 'ACTIVE') then
    raise exception 'That folder does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;

  -- The object is really there, uploaded by this caller, with the size and type claimed.
  select o.owner_id, o.metadata into v_obj
  from storage.objects o where o.bucket_id = v_limits->>'bucket' and o.name = v_path;
  if not found then
    raise exception 'No uploaded file at %. Upload it first.', v_path using errcode = 'P0002';
  end if;
  if v_obj.owner_id is distinct from v_actor::text then
    raise exception 'That file was uploaded by someone else.' using errcode = '42501';
  end if;
  if (v_obj.metadata->>'size')::bigint is distinct from v_size
     or lower(v_obj.metadata->>'mimetype') is distinct from v_mime then
    raise exception 'The stored file (% bytes, %) does not match what was declared (% bytes, %).',
      v_obj.metadata->>'size', v_obj.metadata->>'mimetype', v_size, v_mime using errcode = '23514';
  end if;

  if exists (select 1 from mfin.document d where d.id = v_id or d.object_path = v_path) then
    raise exception 'That document is already registered.' using errcode = '23505';
  end if;

  insert into mfin.document (id, organization_id, legal_entity_id, document_folder_id, object_path, file_name,
                             mime_type, file_size, checksum, document_type_code, document_date,
                             uploaded_by, created_by, updated_by)
  values (v_id, v_org, v_le, v_folder, v_path, v_name, v_mime, v_size, v_checksum, v_doc_type, v_doc_date,
          v_actor, v_actor, v_actor);
  if v_type <> 'none' then
    insert into mfin.document_link (organization_id, document_id, related_record_type, related_record_id, created_by, updated_by)
    values (v_org, v_id, v_type, v_entity, v_actor, v_actor);
  end if;

  perform mfin.fn_mfin_log_audit_event('DOCUMENT_REGISTERED', 'document', v_id,
    jsonb_build_object('objectPath', v_path, 'entityType', v_type, 'entityId', v_entity, 'fileSize', v_size, 'mimeType', v_mime));

  return jsonb_build_object('documentId', v_id, 'objectPath', v_path, 'status', 'ACTIVE');
end;
$function$;

create or replace function mfin.fn_mfin_document_list(p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_type text;
  v_entity uuid;
  v_doc_type text;
  v_folder uuid;
  v_from date;
  v_to date;
  v_deleted boolean;
  v_page int;
  v_size int;
  v_total bigint;
  v_rows jsonb;
begin
  perform mfin.fn_mfin_assert_payload_keys(coalesce(p_query, '{}'::jsonb),
    array['entityType', 'entityId', 'documentTypeCode', 'folderId', 'dateFrom', 'dateTo', 'includeDeleted', 'page', 'pageSize'],
    'The document query');
  -- Authenticated, active app user, active organization, READ on MFIN_DOC_VAULT.
  v_org := mfin.fn_mfin_read_org('MFIN_DOC_VAULT');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;

  v_type := nullif(p_query->>'entityType', '');
  v_entity := nullif(p_query->>'entityId', '')::uuid;
  v_doc_type := upper(nullif(btrim(coalesce(p_query->>'documentTypeCode', '')), ''));
  v_folder := nullif(p_query->>'folderId', '')::uuid;
  v_from := nullif(p_query->>'dateFrom', '')::date;
  v_to := nullif(p_query->>'dateTo', '')::date;
  v_deleted := coalesce((p_query->>'includeDeleted')::boolean, false);
  v_page := greatest(coalesce((p_query->>'page')::int, 1), 1);
  v_size := least(greatest(coalesce((p_query->>'pageSize')::int, 50), 1), 200);
  if v_type is not null and not (mfin.fn_mfin_document_vault_limits()->'entityTypes') ? v_type then
    raise exception 'Unknown entity type %.', v_type using errcode = '23514';
  end if;
  if v_from is not null and v_to is not null and v_from > v_to then
    raise exception 'dateFrom % is after dateTo %.', v_from, v_to using errcode = 'invalid_parameter_value';
  end if;

  with matched as (
    select d.* from mfin.document d
    where d.organization_id = v_org
      and (v_deleted or d.status = 'ACTIVE')
      and (v_doc_type is null or d.document_type_code = v_doc_type)
      and (v_folder is null or d.document_folder_id = v_folder)
      and (v_from is null or d.uploaded_at >= v_from::timestamptz)
      and (v_to is null or d.uploaded_at < (v_to + 1)::timestamptz)
      and (v_type is null
           or (v_type = 'none' and not exists (select 1 from mfin.document_link l where l.document_id = d.id and l.status = 'ACTIVE'))
           or (v_type <> 'none' and exists (select 1 from mfin.document_link l
                                            where l.document_id = d.id and l.status = 'ACTIVE' and l.related_record_type = v_type
                                              and (v_entity is null or l.related_record_id = v_entity))))
  ),
  paged as (
    select m.* from matched m order by m.uploaded_at desc, m.id
    limit v_size offset (v_page - 1) * v_size
  )
  select (select count(*) from matched),
         coalesce((select jsonb_agg(jsonb_build_object(
             'id', p.id, 'organizationId', p.organization_id, 'legalEntityId', p.legal_entity_id,
             'documentFolderId', p.document_folder_id, 'objectPath', p.object_path, 'name', p.file_name,
             'mimeType', p.mime_type, 'fileSize', p.file_size, 'checksum', p.checksum,
             'documentTypeCode', p.document_type_code, 'documentDate', p.document_date,
             'uploadedBy', p.uploaded_by, 'uploadedAt', p.uploaded_at, 'active', p.status = 'ACTIVE',
             'deletedBy', p.deleted_by, 'deletedAt', p.deleted_at, 'deleteReason', p.delete_reason,
             'links', coalesce((select jsonb_agg(jsonb_build_object(
                         'id', l.id, 'documentId', l.document_id, 'relatedRecordType', l.related_record_type,
                         'relatedRecordId', l.related_record_id, 'active', l.status = 'ACTIVE') order by l.created_at, l.id)
                       from mfin.document_link l where l.document_id = p.id), '[]'::jsonb)
           ) order by p.uploaded_at desc, p.id) from paged p), '[]'::jsonb)
    into v_total, v_rows;

  return jsonb_build_object('rows', v_rows, 'total', v_total, 'page', v_page, 'pageSize', v_size);
end;
$function$;

create or replace function mfin.fn_mfin_document_soft_delete(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_actor uuid := auth.uid();
  v_id uuid;
  v_reason text;
  d record;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['documentId', 'reason'], 'The delete request');
  -- Authenticated, active app user, active organization, DELETE on MFIN_DOC_VAULT.
  v_org := mfin.fn_mfin_write_org('MFIN_DOC_VAULT', 'DELETE');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;

  v_id := nullif(p_payload->>'documentId', '')::uuid;
  v_reason := nullif(btrim(coalesce(p_payload->>'reason', '')), '');
  if v_id is null then raise exception 'A document is required.' using errcode = 'null_value_not_allowed'; end if;
  if v_reason is null then raise exception 'A reason is required to delete a document.' using errcode = 'null_value_not_allowed'; end if;

  select * into d from mfin.document where id = v_id for update;
  if d.id is null or d.organization_id <> v_org then
    raise exception 'That document does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if d.status = 'DELETED' then raise exception 'That document is already deleted.'; end if;

  update mfin.document
     set status = 'DELETED', deleted_by = v_actor, deleted_at = now(), delete_reason = v_reason,
         updated_at = now(), updated_by = v_actor
   where id = v_id;

  perform mfin.fn_mfin_log_audit_event('DOCUMENT_DELETED', 'document', v_id,
    jsonb_build_object('objectPath', d.object_path, 'reason', v_reason));

  return jsonb_build_object('documentId', v_id, 'status', 'DELETED');
end;
$function$;

comment on function mfin.fn_mfin_document_register(jsonb) is
  'Registers a file already uploaded to bucket mfin-documents: checks privilege (CREATE on MFIN_DOC_VAULT), path, linked record, limits, and the stored object itself, then writes mfin.document and its document_link.';
comment on function mfin.fn_mfin_document_list(jsonb) is
  'Lists vault documents for the active organization (READ on MFIN_DOC_VAULT), filtered by entity, document type, folder and upload date; {rows, total, page, pageSize} in the DocumentRecord shape.';
comment on function mfin.fn_mfin_document_soft_delete(jsonb) is
  'Soft-deletes a vault document with a required reason (DELETE on MFIN_DOC_VAULT). The storage object is kept and can no longer be downloaded.';

revoke all on function mfin.fn_mfin_document_register(jsonb) from public, anon;
revoke all on function mfin.fn_mfin_document_list(jsonb) from public, anon;
revoke all on function mfin.fn_mfin_document_soft_delete(jsonb) from public, anon;
grant execute on function mfin.fn_mfin_document_register(jsonb) to authenticated;
grant execute on function mfin.fn_mfin_document_list(jsonb) to authenticated;
grant execute on function mfin.fn_mfin_document_soft_delete(jsonb) to authenticated;

-- ============================================================================
-- PART 7 — Grants on MFIN_DOC_VAULT. Additive and ledgered (D2, D3).
-- ============================================================================
with matrix(role_code, privilege_code) as (values
  ('OWNER', 'FULL_ACCESS'), ('OWNER', 'DOWNLOAD'),
  ('ACCOUNTANT', 'FULL_ACCESS'), ('ACCOUNTANT', 'DOWNLOAD'),
  ('MFIN_ADMIN', 'FULL_ACCESS'), ('MFIN_ADMIN', 'DOWNLOAD'),
  ('FINAD', 'FULL_ACCESS'), ('FINAD', 'DOWNLOAD'),
  ('AR_ADMIN', 'READ'), ('AR_ADMIN', 'CREATE'),
  ('AP_ADMIN', 'READ'), ('AP_ADMIN', 'CREATE'),
  ('CONTROLLER', 'READ'), ('CONTROLLER', 'DOWNLOAD'),
  ('AUDITOR', 'READ'), ('AUDITOR', 'DOWNLOAD')
),
wanted as (
  select r.role_id, ai.interface_id, p.privilege_id
  from matrix m
  join admin.role r on r.role_code::text = m.role_code
  join admin.privilege p on p.privilege_code::text = m.privilege_code
  join admin.application_interface ai on ai.interface_code = 'MFIN_DOC_VAULT' and ai.status = true
),
missing as (
  select w.* from wanted w
  where not exists (select 1 from admin.role_interface_privilege rip
                    where rip.role_id = w.role_id and rip.interface_id = w.interface_id and rip.privilege_id = w.privilege_id)
),
inserted as (
  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  select role_id, interface_id, privilege_id, 'ALLOW', true from missing
  returning role_id, interface_id, privilege_id
)
insert into mfin.migration_grant_ledger (migration_code, role_id, interface_id, privilege_id)
select 'C10', role_id, interface_id, privilege_id from inserted;

-- ============================================================================
-- PART 8 — C7's component key, renamed to the underscore convention.
-- ============================================================================
update admin.application_interface
   set component_key = 'mfin.accounting.bank_reconciliation'
 where interface_code = 'MFIN_ACC_BANK_RECON' and component_key = 'mfin.accounting.bank-reconciliation';

-- ============================================================================
-- PART 9 — Closing assertions. Catalog and table reads only; nothing here
-- calls a function that reads auth.uid().
-- ============================================================================
do $$
declare
  v_limits jsonb := mfin.fn_mfin_document_vault_limits();
  v_bad text;
  v_count int;
begin
  -- Bucket: private, and its limits are exactly the function's.
  if not exists (
    select 1 from storage.buckets b
    where b.id = 'mfin-documents' and b.public = false
      and b.file_size_limit = (v_limits->>'maxBytes')::bigint
      and b.allowed_mime_types::text[] = array(select jsonb_array_elements_text(v_limits->'mimeTypes'))
  ) then
    raise exception 'Bucket mfin-documents is missing, public, or its limits differ from fn_mfin_document_vault_limits().';
  end if;

  -- Tables: RLS on, three policies each, authenticated may only SELECT, anon nothing.
  select string_agg(t, ', ') into v_bad
  from unnest(array['document_folder', 'document', 'document_link']) t
  where not (select c.relrowsecurity from pg_class c where c.oid = ('mfin.' || t)::regclass)
     or (select count(*) from pg_policies p where p.schemaname = 'mfin' and p.tablename = t) <> 3
     or not has_table_privilege('authenticated', 'mfin.' || t, 'select')
     or has_table_privilege('authenticated', 'mfin.' || t, 'insert')
     or has_table_privilege('authenticated', 'mfin.' || t, 'update')
     or has_table_privilege('authenticated', 'mfin.' || t, 'delete')
     or has_table_privilege('anon', 'mfin.' || t, 'select');
  if v_bad is not null then raise exception 'RLS / table privileges are wrong on: mfin.%.', v_bad; end if;
  if has_table_privilege('authenticated', 'mfin.migration_grant_ledger', 'select') then
    raise exception 'mfin.migration_grant_ledger is readable by clients.';
  end if;

  -- Storage: exactly our insert + select policies, no update/delete policy for this bucket's names.
  select count(*) into v_count from pg_policies
  where schemaname = 'storage' and tablename = 'objects' and policyname like 'mfin_documents_%';
  if v_count <> 2 or not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects'
                                   and policyname = 'mfin_documents_insert' and cmd = 'INSERT')
                  or not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects'
                                   and policyname = 'mfin_documents_select' and cmd = 'SELECT') then
    raise exception 'storage.objects policies for mfin-documents are not exactly mfin_documents_insert (INSERT) and mfin_documents_select (SELECT).';
  end if;

  -- Functions: SECURITY DEFINER, fixed search_path; the three RPCs for authenticated only, helpers for nobody.
  select string_agg(p.proname, ', ') into v_bad
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin'
    and p.proname in ('fn_mfin_document_register', 'fn_mfin_document_list', 'fn_mfin_document_soft_delete',
                      'fn_mfin_document_vault_limits', 'fn_mfin_guard_document_no_delete')
    and (not p.prosecdef or not exists (select 1 from unnest(p.proconfig) c where c like 'search_path=%')
         or has_function_privilege('anon', p.oid, 'execute')
         or has_function_privilege('authenticated', p.oid, 'execute')
              <> (p.proname in ('fn_mfin_document_register', 'fn_mfin_document_list', 'fn_mfin_document_soft_delete')));
  if v_bad is not null then raise exception 'Function attributes or execute grants are wrong on: %.', v_bad; end if;
  select count(*) into v_count from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin' and p.proname in ('fn_mfin_document_register', 'fn_mfin_document_list', 'fn_mfin_document_soft_delete',
                                             'fn_mfin_document_vault_limits', 'fn_mfin_guard_document_no_delete');
  if v_count <> 5 then raise exception 'Expected 5 C10 functions, found %.', v_count; end if;

  -- Grants: every role now holds at least its intended set on MFIN_DOC_VAULT.
  with matrix(role_code, privilege_code) as (values
    ('OWNER', 'FULL_ACCESS'), ('OWNER', 'DOWNLOAD'), ('ACCOUNTANT', 'FULL_ACCESS'), ('ACCOUNTANT', 'DOWNLOAD'),
    ('MFIN_ADMIN', 'FULL_ACCESS'), ('MFIN_ADMIN', 'DOWNLOAD'), ('FINAD', 'FULL_ACCESS'), ('FINAD', 'DOWNLOAD'),
    ('AR_ADMIN', 'READ'), ('AR_ADMIN', 'CREATE'), ('AP_ADMIN', 'READ'), ('AP_ADMIN', 'CREATE'),
    ('CONTROLLER', 'READ'), ('CONTROLLER', 'DOWNLOAD'), ('AUDITOR', 'READ'), ('AUDITOR', 'DOWNLOAD')
  )
  select string_agg(m.role_code || '/' || m.privilege_code, ', ') into v_bad
  from matrix m
  where not exists (
    select 1 from admin.role_interface_privilege rip
    join admin.role r on r.role_id = rip.role_id
    join admin.privilege p on p.privilege_id = rip.privilege_id
    join admin.application_interface ai on ai.interface_id = rip.interface_id
    where ai.interface_code = 'MFIN_DOC_VAULT' and r.role_code::text = m.role_code and p.privilege_code::text = m.privilege_code
      and rip.effect = 'ALLOW' and rip.status = true);
  if v_bad is not null then raise exception 'MFIN_DOC_VAULT is missing active grant(s): %.', v_bad; end if;
  if exists (select 1 from mfin.migration_grant_ledger g
             join admin.role r on r.role_id = g.role_id
             where g.migration_code = 'C10'
               and r.role_code::text <> all (array['OWNER', 'ACCOUNTANT', 'MFIN_ADMIN', 'FINAD', 'AR_ADMIN', 'AP_ADMIN', 'CONTROLLER', 'AUDITOR'])) then
    raise exception 'C10 granted something to a role outside its matrix.';
  end if;
  if exists (select 1 from mfin.migration_grant_ledger g join admin.privilege p on p.privilege_id = g.privilege_id
             where g.migration_code = 'C10' and p.privilege_code::text = 'IMPORT') then
    raise exception 'C10 granted IMPORT, which it does not use.';
  end if;

  -- C7 key renamed, nothing left on the old spelling.
  if (select count(*) from admin.application_interface
      where interface_code = 'MFIN_ACC_BANK_RECON' and component_key = 'mfin.accounting.bank_reconciliation') <> 1
     or exists (select 1 from admin.application_interface where component_key = 'mfin.accounting.bank-reconciliation') then
    raise exception 'The MFIN_ACC_BANK_RECON component key was not renamed cleanly.';
  end if;

  select count(*) into v_count from mfin.migration_grant_ledger where migration_code = 'C10';
  raise notice 'C10 applied: bucket mfin-documents (private, % bytes, % MIME types), 3 tables, 2 storage policies, 3 RPCs, % new grant row(s) on MFIN_DOC_VAULT, C7 key renamed.',
    v_limits->>'maxBytes', jsonb_array_length(v_limits->'mimeTypes'), v_count;
end $$;

notify pgrst, 'reload schema';

commit;
