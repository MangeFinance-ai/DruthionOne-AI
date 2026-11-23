-- Druthion One / MFin Build Playbook C10b — DOWNLOAD for the MFin admin roles, and Document Vault folders.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c10b_01_download_grants_and_vault_folders_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c10b_01_download_grants_and_vault_folders_VERIFY.sql
--
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. It writes no journal.
-- ⚠️ Requires C10 (mfin_c10_01_document_vault) and C13 (mfin_c13_01_reports) to be live; PART 1 refuses otherwise.
-- ⚠️ Roll this file back BEFORE C10's rollback: C10's rollback refuses while mfin.migration_grant_ledger
--    holds rows from a later file, and this file's grants are ledgered under 'C10b'.
-- ⚠️ DOWNLOAD on MFIN_ACC_BANK_RECON is SCREEN-WIDE. It is granted so MFIN_ADMIN and FINAD can export C13's
--    reconciliation report, but a privilege belongs to the whole interface, not to one report on it: anything
--    on the Bank Reconciliation screen that is ever gated on DOWNLOAD opens to them too. Nothing is today (D2).
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- 1. admin.fn_effective_interface_privileges expands FULL_ACCESS to CREATE/READ/UPDATE/DELETE
--    only, never DOWNLOAD (C10 D2). MFIN_ADMIN and FINAD hold FULL_ACCESS on C4's Customer
--    Statement (MFIN_MI_STATEMENT), C9's Vendor Statement (MFIN_MO_STATEMENT) and the report
--    screens, so the two admin roles cannot export anything: C13's fn_mfin_report_export refuses
--    them, and the statements' DOWNLOAD-gated export buttons stay hidden. C10 already granted them
--    DOWNLOAD on MFIN_DOC_VAULT; it is in the list again and simply skipped if present.
-- 2. C10 created mfin.document_folder but no function writes it (C10 D6), so the vault has no
--    folders and fn_mfin_document_register's optional folderId can never be used.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight: C10 and C13 live, interfaces, roles, privileges, the exact C10 shape of
--           mfin.document_folder, not already applied; lists (and refuses on) non-deleted sibling
--           folders whose names match ignoring case; probes that GENERAL is an accepted folder type.
--   PART 2  DOWNLOAD for MFIN_ADMIN and FINAD on MFIN_MI_STATEMENT, MFIN_MO_STATEMENT,
--           MFIN_DOC_VAULT, every active MFIN_RPT_* interface and MFIN_ACC_BANK_RECON (C13's
--           reconciliation report is exported under that code). Additive, ledgered as 'C10b'.
--   PART 3  mfin.document_folder: soft-delete columns and constraint, status DELETED, unique
--           active name per parent, no-hard-delete trigger, and a guard trigger so nothing can be
--           filed into a folder that is not ACTIVE.
--   PART 4  Functions (all SECURITY DEFINER, fixed search_path, authenticated only):
--             fn_mfin_document_folder_create       CREATE on MFIN_DOC_VAULT   FOLDER_CREATED
--             fn_mfin_document_folder_rename       UPDATE on MFIN_DOC_VAULT   FOLDER_RENAMED
--             fn_mfin_document_folder_soft_delete  DELETE on MFIN_DOC_VAULT   FOLDER_DELETED
--             fn_mfin_document_move                UPDATE on MFIN_DOC_VAULT   DOCUMENT_MOVED
--             fn_mfin_document_folder_list         READ on MFIN_DOC_VAULT     (no audit; a read)
--   PART 5  Closing assertions (catalog and table reads only; nothing reads auth.uid()).
--
-- RLS: unchanged from C10. mfin.document_folder keeps its three policies (active organization,
-- password guard, READ via fn_mfin_privileged_orgs) and authenticated keeps SELECT only; every
-- write goes through PART 4. No grant on MFIN_DOC_VAULT changes for the folder functions: they
-- use the CREATE / UPDATE / DELETE that C10 (and P2_05) already granted.
--
-- ============================================================================
-- DECISIONS THIS FILE MAKES (flagged for the owner)
-- ============================================================================
--   D1  DOWNLOAD only, MFIN_ADMIN and FINAD only. No other role or privilege changes. "Every
--       MFIN_RPT_* screen" is read from admin.application_interface at apply time (active, MFIN
--       application, code like MFIN_RPT_%), and PART 1 requires at least the six known codes
--       (TB, BS, IS, AR, AP, MARGIN). A seventh would be granted too and is named in the notice.
--   D2  DOWNLOAD on MFIN_ACC_BANK_RECON is the whole screen's DOWNLOAD, not only the report's.
--       Nothing else in the repository checks DOWNLOAD on that code today.
--   D3  A deleted folder gets status DELETED (new) plus deleted_by / deleted_at / delete_reason,
--       the same fields and the same all-or-nothing check as mfin.document. INACTIVE stays
--       allowed (C10's shape) but no function sets it.
--   D4  Soft delete refuses while the folder holds any ACTIVE document (as asked) and also while
--       it has any non-deleted child folder; otherwise children would hang off a deleted parent.
--   D5  Folder names: trimmed, 1–120 characters, no slashes or control characters, unique
--       (case-insensitive) among the non-deleted folders with the same parent in the
--       organization. A unique partial index is the backstop.
--   D6  folderTypeCode is optional on create and defaults to GENERAL (the column is NOT NULL);
--       when given it is an upper-case code like document_type_code. C10 constrains the column no
--       further; PART 1 probes that GENERAL is accepted before relying on it. quarterNumber needs a
--       fiscalYearId; the fiscal year must belong to the organization, checked with the live helper
--       mfin.fn_mfin_org_of_fiscal_year (fiscal_year has no organization_id of its own).
--   D7  There is no function to re-parent a folder, so cycles cannot arise; parent is set once, at
--       create, and must be an ACTIVE folder of the organization.
--   D8  Move: the document must be ACTIVE; the target is an ACTIVE folder of the organization or
--       null (unfiled). Moving to where it already is changes nothing and writes no audit row.
--       Renaming to the same name likewise.
--   D9  fn_mfin_document_folder_list is not in the C10b brief. It is here because
--       DocumentFolderRecord.documentCount is "derived by the server" (mfin-contracts.ts) and a
--       plain table read cannot supply it. It is READ-gated and returns the DocumentFolderRecord
--       shape ({rows, total, page, pageSize}, like fn_mfin_document_list).
--   D10 Concurrency: soft delete locks the folder FOR UPDATE; the PART 3 guard trigger reads the
--       target folder FOR SHARE on every insert into mfin.document / mfin.document_folder and every
--       change of document_folder_id / parent_folder_id. The two locks conflict, so a concurrent
--       register, move or child create either commits first (and the delete then sees it and
--       refuses) or waits and then finds the folder DELETED and fails.
--
-- Schema: mfin, admin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_application_id bigint; v_missing text; v_count int; v_def text;
begin
  select application_id into v_application_id from admin.application where application_code = 'MFIN' and status = true;
  if v_application_id is null then raise exception 'C10b preflight: the MFIN application row is missing or inactive. Nothing was changed.'; end if;

  -- C10 live.
  select string_agg(t, ', ') into v_missing
  from unnest(array['document', 'document_folder', 'document_link', 'migration_grant_ledger', 'audit_event']) t
  where to_regclass('mfin.' || t) is null;
  if v_missing is not null then raise exception 'C10b preflight: C10 is not live, table(s) missing: mfin.%. Nothing was changed.', v_missing; end if;
  if not exists (select 1 from storage.buckets where id = 'mfin-documents') then
    raise exception 'C10b preflight: C10 is not live, bucket mfin-documents missing. Nothing was changed.';
  end if;

  -- Helpers this file calls, C10's and C13's functions.
  select string_agg(x.s || '.' || x.f, ', ') into v_missing
  from (values ('mfin', 'fn_mfin_document_register'), ('mfin', 'fn_mfin_document_list'), ('mfin', 'fn_mfin_document_soft_delete'),
               ('mfin', 'fn_mfin_guard_document_no_delete'),
               ('mfin', 'fn_mfin_bank_recon_report'), ('mfin', 'fn_mfin_report_export'),
               ('mfin', 'fn_mfin_read_org'), ('mfin', 'fn_mfin_write_org'), ('mfin', 'fn_mfin_assert_payload_keys'),
               ('mfin', 'fn_mfin_log_audit_event'), ('mfin', 'fn_mfin_org_of_fiscal_year'),
               ('admin', 'fn_caller_organization_id'), ('admin', 'fn_session_must_change_password'),
               ('admin', 'fn_has_interface_privilege_in_org')) as x(s, f)
  where not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = x.s and p.proname = x.f);
  if v_missing is not null then
    raise exception 'C10b preflight: function(s) not found (C10 and C13 must be live): %. Nothing was changed.', v_missing;
  end if;

  -- Not already applied.
  if exists (select 1 from mfin.migration_grant_ledger where migration_code = 'C10b') then
    raise exception 'C10b preflight: mfin.migration_grant_ledger already has C10b rows. Nothing was changed.';
  end if;
  select string_agg(f, ', ') into v_missing
  from unnest(array['fn_mfin_document_folder_create', 'fn_mfin_document_folder_rename', 'fn_mfin_document_folder_soft_delete',
                    'fn_mfin_document_move', 'fn_mfin_document_folder_list',
                    'fn_mfin_guard_document_folder_no_delete', 'fn_mfin_guard_document_folder_active']) f
  where exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = f);
  if v_missing is not null then raise exception 'C10b preflight: function(s) already exist: %. Nothing was changed.', v_missing; end if;
  if exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'document_folder'
             and column_name in ('deleted_by', 'deleted_at', 'delete_reason')) then
    raise exception 'C10b preflight: mfin.document_folder already has soft-delete columns. Nothing was changed.';
  end if;

  -- mfin.document_folder is exactly C10's shape where this file touches it.
  select pg_get_constraintdef(c.oid) into v_def
  from pg_constraint c where c.conrelid = 'mfin.document_folder'::regclass and c.conname = 'document_folder_status_check';
  if v_def is distinct from 'CHECK ((status = ANY (ARRAY[''ACTIVE''::text, ''INACTIVE''::text])))' then
    raise exception 'C10b preflight (drift): mfin.document_folder.document_folder_status_check is %, not C10''s ACTIVE/INACTIVE check. Nothing was changed.', coalesce(v_def, 'missing');
  end if;
  select string_agg(e.t || '.' || e.c, ', ' order by e.t, e.c) into v_missing
  from (values
    ('document_folder', 'id'), ('document_folder', 'organization_id'), ('document_folder', 'parent_folder_id'),
    ('document_folder', 'folder_name'), ('document_folder', 'folder_type_code'), ('document_folder', 'fiscal_year_id'),
    ('document_folder', 'quarter_number'), ('document_folder', 'status'), ('document_folder', 'created_at'),
    ('document_folder', 'created_by'), ('document_folder', 'updated_at'), ('document_folder', 'updated_by'),
    ('document', 'id'), ('document', 'organization_id'), ('document', 'document_folder_id'), ('document', 'status'),
    ('document', 'updated_at'), ('document', 'updated_by')
  ) as e(t, c)
  where not exists (select 1 from information_schema.columns ic where ic.table_schema = 'mfin' and ic.table_name = e.t and ic.column_name = e.c);
  if v_missing is not null then raise exception 'C10b preflight (schema drift): column(s) not found: mfin.%. Nothing was changed.', v_missing; end if;

  -- The unique index in PART 3 would fail on existing duplicates; name every clash instead.
  -- Same key as the index: organization, parent, trimmed name ignoring case, non-deleted rows.
  select string_agg(format('org %s, parent %s: %s', d.organization_id, coalesce(d.parent_folder_id::text, '(top level)'), d.names),
                    '; ' order by d.organization_id, d.parent_folder_id) into v_missing
  from (select f.organization_id, f.parent_folder_id,
               string_agg(format('"%s" (%s)', f.folder_name, f.id), ', ' order by f.folder_name, f.id) as names
        from mfin.document_folder f
        where f.status <> 'DELETED'
        group by f.organization_id, f.parent_folder_id, lower(btrim(f.folder_name))
        having count(*) > 1) d;
  if v_missing is not null then
    raise exception 'C10b preflight: non-deleted sibling folders whose names match ignoring case: %. Rename or delete them first. Nothing was changed.', v_missing;
  end if;

  -- GENERAL, the default folderTypeCode (D6), must be a value mfin.document_folder accepts. C10 puts no
  -- CHECK and no foreign key on folder_type_code, but live may differ, so try it: insert a probe row
  -- in a sub-block and always undo it. Any rejection that names the column (a CHECK, a foreign key to
  -- a code list, a trigger) stops the file.
  if not exists (select 1 from admin.organization) then
    raise exception 'C10b preflight: admin.organization is empty, so GENERAL could not be probed. Nothing was changed.';
  end if;
  begin
    insert into mfin.document_folder (organization_id, folder_name, folder_type_code, created_by, updated_by)
    select o.organization_id, 'C10b preflight probe', 'GENERAL',
           '00000000-0000-0000-0000-000000000000', '00000000-0000-0000-0000-000000000000'
    from admin.organization o order by o.organization_id limit 1;
    raise exception using errcode = 'P0001', message = 'c10b-probe-ok';
  exception
    when others then
      if sqlerrm <> 'c10b-probe-ok' then
        raise exception 'C10b preflight: mfin.document_folder does not accept folder_type_code GENERAL (the default folder type): %. Nothing was changed.', sqlerrm;
      end if;
  end;

  -- Interfaces: exactly one active row each, on the MFIN application.
  select string_agg(x.code || ' (' || x.n || ')', ', ' order by x.code) into v_missing
  from (select c.code, (select count(*) from admin.application_interface ai
                        where ai.application_id = v_application_id and ai.interface_code = c.code and ai.status = true) as n
        from unnest(array['MFIN_MI_STATEMENT', 'MFIN_MO_STATEMENT', 'MFIN_DOC_VAULT', 'MFIN_ACC_BANK_RECON',
                          'MFIN_RPT_TB', 'MFIN_RPT_BS', 'MFIN_RPT_IS', 'MFIN_RPT_AR', 'MFIN_RPT_AP', 'MFIN_RPT_MARGIN']) as c(code)) x
  where x.n <> 1;
  if v_missing is not null then
    raise exception 'C10b preflight: expected exactly one active MFIN interface for each of these, found: %. Nothing was changed.', v_missing;
  end if;

  select string_agg(x.code, ', ' order by x.code) into v_missing
  from unnest(array['MFIN_ADMIN', 'FINAD']) as x(code)
  where not exists (select 1 from admin.role r where r.role_code::text = x.code);
  if v_missing is not null then raise exception 'C10b preflight: role code(s) not found: %. Nothing was changed.', v_missing; end if;
  if not exists (select 1 from admin.privilege p where p.privilege_code::text = 'DOWNLOAD') then
    raise exception 'C10b preflight: privilege DOWNLOAD not found. Nothing was changed.';
  end if;

  perform set_config('c10b.journal_baseline',
    (select count(*) from mfin.journal_entry)::text || '/' || (select count(*) from mfin.journal_entry_line)::text, true);
end $$;

-- ============================================================================
-- PART 2 — DOWNLOAD for MFIN_ADMIN and FINAD. Additive and ledgered (D1, D2).
-- ============================================================================
with targets as (
  select ai.interface_id
  from admin.application_interface ai
  join admin.application a on a.application_id = ai.application_id and a.application_code = 'MFIN' and a.status = true
  where ai.status = true
    and (ai.interface_code in ('MFIN_MI_STATEMENT', 'MFIN_MO_STATEMENT', 'MFIN_DOC_VAULT', 'MFIN_ACC_BANK_RECON')
         or ai.interface_code like 'MFIN\_RPT\_%')
),
wanted as (
  select r.role_id, t.interface_id, p.privilege_id
  from targets t
  cross join admin.role r
  cross join admin.privilege p
  where r.role_code::text in ('MFIN_ADMIN', 'FINAD') and p.privilege_code::text = 'DOWNLOAD'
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
select 'C10b', role_id, interface_id, privilege_id from inserted;

-- ============================================================================
-- PART 3 — mfin.document_folder: soft delete, unique names, guards (D3, D5, D10).
-- ============================================================================
alter table mfin.document_folder drop constraint document_folder_status_check;
alter table mfin.document_folder
  add column deleted_by    uuid,
  add column deleted_at    timestamptz,
  add column delete_reason text,
  add constraint chk_mfin_document_folder_status check (status in ('ACTIVE', 'INACTIVE', 'DELETED')),
  add constraint chk_mfin_document_folder_soft_delete check (
    (status in ('ACTIVE', 'INACTIVE') and deleted_by is null and deleted_at is null and delete_reason is null)
    or (status = 'DELETED' and deleted_by is not null and deleted_at is not null and btrim(coalesce(delete_reason, '')) <> '')
  );

create unique index uq_mfin_document_folder_active_name on mfin.document_folder
  (organization_id, coalesce(parent_folder_id, '00000000-0000-0000-0000-000000000000'::uuid), lower(btrim(folder_name)))
  where status <> 'DELETED';
create index idx_mfin_document_folder_parent on mfin.document_folder (parent_folder_id);

comment on table mfin.document_folder is
  'Document Vault folders (C10; managed by C10b). Written only by fn_mfin_document_folder_create / _rename / _soft_delete. Never hard-deleted.';

create or replace function mfin.fn_mfin_guard_document_folder_no_delete()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
begin
  raise exception 'Vault folders are never deleted. Use fn_mfin_document_folder_soft_delete.' using errcode = '42501';
end;
$function$;
revoke all on function mfin.fn_mfin_guard_document_folder_no_delete() from public, anon, authenticated;

create trigger trg_mfin_document_folder_no_delete before delete on mfin.document_folder
  for each row execute function mfin.fn_mfin_guard_document_folder_no_delete();

-- Nothing is filed into, or created under, a folder that is not ACTIVE. FOR SHARE conflicts with
-- the soft delete's FOR UPDATE, which is what closes the race in D10.
create or replace function mfin.fn_mfin_guard_document_folder_active()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_target uuid; v_status text; v_org bigint;
begin
  -- Two IFs, not one CASE: plpgsql plans an expression whole, and NEW lacks the other table's column.
  if tg_table_name = 'document' then
    v_target := new.document_folder_id;
  else
    v_target := new.parent_folder_id;
  end if;
  if v_target is null then return new; end if;
  select f.status, f.organization_id into v_status, v_org from mfin.document_folder f where f.id = v_target for share;
  if v_status is distinct from 'ACTIVE' or v_org is distinct from new.organization_id then
    raise exception 'That folder does not exist in this organization or has been deleted.' using errcode = 'foreign_key_violation';
  end if;
  return new;
end;
$function$;
revoke all on function mfin.fn_mfin_guard_document_folder_active() from public, anon, authenticated;

create trigger trg_mfin_document_folder_active before insert or update of document_folder_id on mfin.document
  for each row execute function mfin.fn_mfin_guard_document_folder_active();
create trigger trg_mfin_document_folder_parent_active before insert or update of parent_folder_id on mfin.document_folder
  for each row execute function mfin.fn_mfin_guard_document_folder_active();

-- ============================================================================
-- PART 4 — Functions.
-- ============================================================================
create or replace function mfin.fn_mfin_document_folder_create(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_actor uuid := auth.uid();
  v_name text;
  v_type text;
  v_parent uuid;
  v_fy uuid;
  v_quarter int;
  v_id uuid;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload,
    array['folderName', 'folderTypeCode', 'parentFolderId', 'fiscalYearId', 'quarterNumber'], 'The folder');
  -- Authenticated, active app user, active organization, CREATE on MFIN_DOC_VAULT.
  v_org := mfin.fn_mfin_write_org('MFIN_DOC_VAULT', 'CREATE');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;

  v_name := nullif(btrim(coalesce(p_payload->>'folderName', '')), '');
  v_type := coalesce(upper(nullif(btrim(coalesce(p_payload->>'folderTypeCode', '')), '')), 'GENERAL');
  v_parent := nullif(p_payload->>'parentFolderId', '')::uuid;
  v_fy := nullif(p_payload->>'fiscalYearId', '')::uuid;
  v_quarter := nullif(p_payload->>'quarterNumber', '')::int;

  if v_name is null then raise exception 'A folder name is required.' using errcode = 'null_value_not_allowed'; end if;
  if length(v_name) > 120 or v_name ~ '[/\\[:cntrl:]]' then
    raise exception 'The folder name must be at most 120 characters with no slashes or control characters.' using errcode = '23514';
  end if;
  if v_type !~ '^[A-Z][A-Z0-9_]{1,39}$' then
    raise exception 'folderTypeCode must be an upper-case code such as GENERAL or TAX.' using errcode = '23514';
  end if;
  if v_quarter is not null and (v_quarter not between 1 and 4 or v_fy is null) then
    raise exception 'quarterNumber must be 1 to 4 and needs a fiscalYearId.' using errcode = '23514';
  end if;
  if v_fy is not null and mfin.fn_mfin_org_of_fiscal_year(v_fy) is distinct from v_org then
    raise exception 'That fiscal year does not belong to the current organization.' using errcode = 'foreign_key_violation';
  end if;
  if v_parent is not null and not exists (select 1 from mfin.document_folder f where f.id = v_parent and f.organization_id = v_org and f.status = 'ACTIVE') then
    raise exception 'That parent folder does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if exists (select 1 from mfin.document_folder f
             where f.organization_id = v_org and f.status <> 'DELETED' and f.parent_folder_id is not distinct from v_parent
               and lower(btrim(f.folder_name)) = lower(v_name)) then
    raise exception 'A folder named "%" already exists here.', v_name using errcode = '23505';
  end if;

  insert into mfin.document_folder (organization_id, parent_folder_id, folder_name, folder_type_code, fiscal_year_id,
                                    quarter_number, created_by, updated_by)
  values (v_org, v_parent, v_name, v_type, v_fy, v_quarter, v_actor, v_actor)
  returning id into v_id;

  perform mfin.fn_mfin_log_audit_event('FOLDER_CREATED', 'document_folder', v_id,
    jsonb_build_object('name', v_name, 'parentFolderId', v_parent, 'folderTypeCode', v_type));

  return jsonb_build_object('folderId', v_id, 'name', v_name, 'status', 'ACTIVE');
end;
$function$;

create or replace function mfin.fn_mfin_document_folder_rename(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_actor uuid := auth.uid();
  v_id uuid;
  v_name text;
  f record;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['folderId', 'folderName'], 'The rename request');
  -- Authenticated, active app user, active organization, UPDATE on MFIN_DOC_VAULT.
  v_org := mfin.fn_mfin_write_org('MFIN_DOC_VAULT', 'UPDATE');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;

  v_id := nullif(p_payload->>'folderId', '')::uuid;
  v_name := nullif(btrim(coalesce(p_payload->>'folderName', '')), '');
  if v_id is null then raise exception 'A folder is required.' using errcode = 'null_value_not_allowed'; end if;
  if v_name is null then raise exception 'A folder name is required.' using errcode = 'null_value_not_allowed'; end if;
  if length(v_name) > 120 or v_name ~ '[/\\[:cntrl:]]' then
    raise exception 'The folder name must be at most 120 characters with no slashes or control characters.' using errcode = '23514';
  end if;

  select * into f from mfin.document_folder where id = v_id for update;
  if f.id is null or f.organization_id <> v_org then
    raise exception 'That folder does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if f.status <> 'ACTIVE' then raise exception 'That folder has been deleted.' using errcode = '23514'; end if;
  if f.folder_name = v_name then
    return jsonb_build_object('folderId', v_id, 'name', v_name, 'renamed', false);
  end if;
  if exists (select 1 from mfin.document_folder x
             where x.organization_id = v_org and x.status <> 'DELETED' and x.id <> v_id
               and x.parent_folder_id is not distinct from f.parent_folder_id
               and lower(btrim(x.folder_name)) = lower(v_name)) then
    raise exception 'A folder named "%" already exists here.', v_name using errcode = '23505';
  end if;

  update mfin.document_folder set folder_name = v_name, updated_at = now(), updated_by = v_actor where id = v_id;

  perform mfin.fn_mfin_log_audit_event('FOLDER_RENAMED', 'document_folder', v_id,
    jsonb_build_object('from', f.folder_name, 'to', v_name));

  return jsonb_build_object('folderId', v_id, 'name', v_name, 'renamed', true);
end;
$function$;

create or replace function mfin.fn_mfin_document_folder_soft_delete(p_payload jsonb)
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
  v_docs bigint;
  v_children bigint;
  f record;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['folderId', 'reason'], 'The delete request');
  -- Authenticated, active app user, active organization, DELETE on MFIN_DOC_VAULT.
  v_org := mfin.fn_mfin_write_org('MFIN_DOC_VAULT', 'DELETE');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;

  v_id := nullif(p_payload->>'folderId', '')::uuid;
  v_reason := nullif(btrim(coalesce(p_payload->>'reason', '')), '');
  if v_id is null then raise exception 'A folder is required.' using errcode = 'null_value_not_allowed'; end if;
  if v_reason is null then raise exception 'A reason is required to delete a folder.' using errcode = 'null_value_not_allowed'; end if;

  -- FOR UPDATE first, then count: see D10.
  select * into f from mfin.document_folder where id = v_id for update;
  if f.id is null or f.organization_id <> v_org then
    raise exception 'That folder does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if f.status = 'DELETED' then raise exception 'That folder is already deleted.' using errcode = '23514'; end if;

  select count(*) into v_docs from mfin.document d where d.document_folder_id = v_id and d.status = 'ACTIVE';
  if v_docs > 0 then
    raise exception 'That folder still holds % document(s). Move or delete them first.', v_docs using errcode = '23514';
  end if;
  select count(*) into v_children from mfin.document_folder c where c.parent_folder_id = v_id and c.status <> 'DELETED';
  if v_children > 0 then
    raise exception 'That folder still holds % folder(s). Delete them first.', v_children using errcode = '23514';
  end if;

  update mfin.document_folder
     set status = 'DELETED', deleted_by = v_actor, deleted_at = now(), delete_reason = v_reason,
         updated_at = now(), updated_by = v_actor
   where id = v_id;

  perform mfin.fn_mfin_log_audit_event('FOLDER_DELETED', 'document_folder', v_id,
    jsonb_build_object('name', f.folder_name, 'reason', v_reason));

  return jsonb_build_object('folderId', v_id, 'status', 'DELETED');
end;
$function$;

create or replace function mfin.fn_mfin_document_move(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_actor uuid := auth.uid();
  v_id uuid;
  v_folder uuid;
  d record;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['documentId', 'folderId'], 'The move request');
  -- Authenticated, active app user, active organization, UPDATE on MFIN_DOC_VAULT.
  v_org := mfin.fn_mfin_write_org('MFIN_DOC_VAULT', 'UPDATE');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;

  v_id := nullif(p_payload->>'documentId', '')::uuid;
  v_folder := nullif(p_payload->>'folderId', '')::uuid;   -- null: unfiled
  if v_id is null then raise exception 'A document is required.' using errcode = 'null_value_not_allowed'; end if;

  select * into d from mfin.document where id = v_id for update;
  if d.id is null or d.organization_id <> v_org then
    raise exception 'That document does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if d.status <> 'ACTIVE' then raise exception 'That document has been deleted.' using errcode = '23514'; end if;
  if v_folder is not null and not exists (select 1 from mfin.document_folder f where f.id = v_folder and f.organization_id = v_org and f.status = 'ACTIVE') then
    raise exception 'That folder does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if d.document_folder_id is not distinct from v_folder then
    return jsonb_build_object('documentId', v_id, 'folderId', v_folder, 'moved', false);
  end if;

  -- trg_mfin_document_folder_active re-checks the target under FOR SHARE.
  update mfin.document set document_folder_id = v_folder, updated_at = now(), updated_by = v_actor where id = v_id;

  perform mfin.fn_mfin_log_audit_event('DOCUMENT_MOVED', 'document', v_id,
    jsonb_build_object('fromFolderId', d.document_folder_id, 'toFolderId', v_folder));

  return jsonb_build_object('documentId', v_id, 'folderId', v_folder, 'moved', true);
end;
$function$;

create or replace function mfin.fn_mfin_document_folder_list(p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_deleted boolean;
  v_rows jsonb;
  v_total bigint;
begin
  perform mfin.fn_mfin_assert_payload_keys(coalesce(p_query, '{}'::jsonb), array['includeDeleted'], 'The folder query');
  -- Authenticated, active app user, active organization, READ on MFIN_DOC_VAULT.
  v_org := mfin.fn_mfin_read_org('MFIN_DOC_VAULT');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  v_deleted := coalesce((p_query->>'includeDeleted')::boolean, false);

  select count(*),
         coalesce(jsonb_agg(jsonb_build_object(
           'id', f.id, 'organizationId', f.organization_id, 'parentFolderId', f.parent_folder_id,
           'name', f.folder_name, 'folderTypeCode', f.folder_type_code, 'fiscalYearId', f.fiscal_year_id,
           'quarterNumber', f.quarter_number, 'active', f.status = 'ACTIVE',
           'documentCount', (select count(*) from mfin.document d where d.document_folder_id = f.id and d.status = 'ACTIVE'),
           'deletedBy', f.deleted_by, 'deletedAt', f.deleted_at, 'deleteReason', f.delete_reason
         ) order by lower(f.folder_name), f.id), '[]'::jsonb)
    into v_total, v_rows
  from mfin.document_folder f
  where f.organization_id = v_org and (v_deleted or f.status <> 'DELETED');

  return jsonb_build_object('rows', v_rows, 'total', v_total, 'page', 1, 'pageSize', greatest(v_total, 1));
end;
$function$;

comment on function mfin.fn_mfin_document_folder_create(jsonb) is
  'C10b: creates a vault folder (CREATE on MFIN_DOC_VAULT); name unique among non-deleted siblings; audited FOLDER_CREATED.';
comment on function mfin.fn_mfin_document_folder_rename(jsonb) is
  'C10b: renames an active vault folder (UPDATE on MFIN_DOC_VAULT); audited FOLDER_RENAMED.';
comment on function mfin.fn_mfin_document_folder_soft_delete(jsonb) is
  'C10b: soft-deletes a vault folder with a required reason (DELETE on MFIN_DOC_VAULT); refuses while it holds active documents or non-deleted folders; audited FOLDER_DELETED.';
comment on function mfin.fn_mfin_document_move(jsonb) is
  'C10b: moves an active document to an active folder or to unfiled (UPDATE on MFIN_DOC_VAULT); audited DOCUMENT_MOVED.';
comment on function mfin.fn_mfin_document_folder_list(jsonb) is
  'C10b: lists the active organization''s vault folders (READ on MFIN_DOC_VAULT) in the DocumentFolderRecord shape, with the server-derived documentCount.';

revoke all on function mfin.fn_mfin_document_folder_create(jsonb) from public, anon;
revoke all on function mfin.fn_mfin_document_folder_rename(jsonb) from public, anon;
revoke all on function mfin.fn_mfin_document_folder_soft_delete(jsonb) from public, anon;
revoke all on function mfin.fn_mfin_document_move(jsonb) from public, anon;
revoke all on function mfin.fn_mfin_document_folder_list(jsonb) from public, anon;
grant execute on function mfin.fn_mfin_document_folder_create(jsonb) to authenticated;
grant execute on function mfin.fn_mfin_document_folder_rename(jsonb) to authenticated;
grant execute on function mfin.fn_mfin_document_folder_soft_delete(jsonb) to authenticated;
grant execute on function mfin.fn_mfin_document_move(jsonb) to authenticated;
grant execute on function mfin.fn_mfin_document_folder_list(jsonb) to authenticated;

-- ============================================================================
-- PART 5 — Closing assertions. Catalog and table reads only; nothing here
-- calls a function that reads auth.uid().
-- ============================================================================
do $$
declare v_bad text; v_count int; v_reports text;
begin
  if (select count(*) from mfin.journal_entry)::text || '/' || (select count(*) from mfin.journal_entry_line)::text
     <> current_setting('c10b.journal_baseline') then
    raise exception 'Journal tables changed during C10b.';
  end if;

  -- Grants: MFIN_ADMIN and FINAD hold an active ALLOW DOWNLOAD on every target interface.
  select string_agg(r.role_code::text || '/' || ai.interface_code, ', ' order by ai.interface_code, r.role_code::text) into v_bad
  from admin.application_interface ai
  join admin.application a on a.application_id = ai.application_id and a.application_code = 'MFIN' and a.status = true
  cross join admin.role r
  where ai.status = true
    and (ai.interface_code in ('MFIN_MI_STATEMENT', 'MFIN_MO_STATEMENT', 'MFIN_DOC_VAULT', 'MFIN_ACC_BANK_RECON')
         or ai.interface_code like 'MFIN\_RPT\_%')
    and r.role_code::text in ('MFIN_ADMIN', 'FINAD')
    and not exists (select 1 from admin.role_interface_privilege rip join admin.privilege p on p.privilege_id = rip.privilege_id
                    where rip.role_id = r.role_id and rip.interface_id = ai.interface_id and p.privilege_code::text = 'DOWNLOAD'
                      and rip.effect = 'ALLOW' and rip.status = true);
  if v_bad is not null then raise exception 'DOWNLOAD is missing or not an active ALLOW for: %.', v_bad; end if;

  -- The ledger holds only DOWNLOAD, only for the two roles.
  if exists (select 1 from mfin.migration_grant_ledger g
             join admin.role r on r.role_id = g.role_id
             join admin.privilege p on p.privilege_id = g.privilege_id
             where g.migration_code = 'C10b'
               and (r.role_code::text not in ('MFIN_ADMIN', 'FINAD') or p.privilege_code::text <> 'DOWNLOAD')) then
    raise exception 'C10b ledgered a grant outside DOWNLOAD for MFIN_ADMIN / FINAD.';
  end if;

  -- Folder table: soft-delete shape, RLS and client privileges as C10 left them.
  if (select count(*) from information_schema.columns where table_schema = 'mfin' and table_name = 'document_folder'
      and column_name in ('deleted_by', 'deleted_at', 'delete_reason')) <> 3
     or not exists (select 1 from pg_constraint where conrelid = 'mfin.document_folder'::regclass and conname = 'chk_mfin_document_folder_soft_delete')
     or not exists (select 1 from pg_constraint where conrelid = 'mfin.document_folder'::regclass and conname = 'chk_mfin_document_folder_status')
     or exists (select 1 from pg_constraint where conrelid = 'mfin.document_folder'::regclass and conname = 'document_folder_status_check') then
    raise exception 'mfin.document_folder soft-delete columns or constraints are wrong.';
  end if;
  if not (select relrowsecurity from pg_class where oid = 'mfin.document_folder'::regclass)
     or (select count(*) from pg_policies where schemaname = 'mfin' and tablename = 'document_folder') <> 3
     or has_table_privilege('authenticated', 'mfin.document_folder', 'insert')
     or has_table_privilege('authenticated', 'mfin.document_folder', 'update')
     or has_table_privilege('authenticated', 'mfin.document_folder', 'delete')
     or has_table_privilege('anon', 'mfin.document_folder', 'select') then
    raise exception 'RLS or client privileges on mfin.document_folder changed.';
  end if;
  select count(*) into v_count from pg_trigger
  where not tgisinternal and tgname in ('trg_mfin_document_folder_no_delete', 'trg_mfin_document_folder_active', 'trg_mfin_document_folder_parent_active');
  if v_count <> 3 then raise exception 'Expected the three C10b triggers, found %.', v_count; end if;

  -- Functions: SECURITY DEFINER, fixed search_path; five RPCs for authenticated only, two trigger functions for nobody.
  select string_agg(p.proname, ', ') into v_bad
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin'
    and p.proname in ('fn_mfin_document_folder_create', 'fn_mfin_document_folder_rename', 'fn_mfin_document_folder_soft_delete',
                      'fn_mfin_document_move', 'fn_mfin_document_folder_list',
                      'fn_mfin_guard_document_folder_no_delete', 'fn_mfin_guard_document_folder_active')
    and (not p.prosecdef or not exists (select 1 from unnest(p.proconfig) c where c like 'search_path=%')
         or has_function_privilege('anon', p.oid, 'execute')
         or has_function_privilege('authenticated', p.oid, 'execute')
              <> (p.proname not like 'fn_mfin_guard_%'));
  if v_bad is not null then raise exception 'Function attributes or execute grants are wrong on: %.', v_bad; end if;
  select count(*) into v_count from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin'
    and p.proname in ('fn_mfin_document_folder_create', 'fn_mfin_document_folder_rename', 'fn_mfin_document_folder_soft_delete',
                      'fn_mfin_document_move', 'fn_mfin_document_folder_list',
                      'fn_mfin_guard_document_folder_no_delete', 'fn_mfin_guard_document_folder_active');
  if v_count <> 7 then raise exception 'Expected 7 C10b functions, found %.', v_count; end if;

  select string_agg(ai.interface_code, ', ' order by ai.interface_code) into v_reports
  from admin.application_interface ai join admin.application a on a.application_id = ai.application_id and a.application_code = 'MFIN'
  where ai.status = true and ai.interface_code like 'MFIN\_RPT\_%';
  select count(*) into v_count from mfin.migration_grant_ledger where migration_code = 'C10b';
  raise notice 'C10b applied: % new DOWNLOAD grant row(s) for MFIN_ADMIN / FINAD (reports: %); folder soft delete, 5 RPCs, 3 triggers; no journal touched.',
    v_count, v_reports;
end $$;

notify pgrst, 'reload schema';

commit;
