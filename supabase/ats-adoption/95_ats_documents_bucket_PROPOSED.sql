-- Druthion ATS private document bucket `ats-documents` (storage schema + schema `ats` helpers). APPLIED live 2026-11-16 (project ftvphmlllttgtpmmgzvp); file name keeps _PROPOSED so the harness paths stay stable.
-- Independent of 90-94 and 99 (no shared object); the harness applies it after 94. 73-79 and 90-94 are never edited.
-- Same pattern as 20261111093000_tax_forms_store.sql (the WFO tax forms bucket), which this file mirrors on purpose.
--
--   a. storage bucket ats-documents: PRIVATE, 10 MB per file, PDF / PNG / JPEG / Word (.doc, .docx).
--   b. Object path is the access rule (storage.foldername = every part except the file name; exactly THREE folders):
--        <organization_id>/<candidate_id>/<doc_type>/<file>   candidate documents; doc_type is one of the eight
--                                                              ats.candidate_document.doc_type values
--        <organization_id>/rtr/<application_id>/<file>        right-to-represent evidence
--   c. ats.fn_document_object_writable(p_name text)  (security definer, stable, search_path = ats, pg_temp)
--      true only for an authenticated, non-must-change-password caller in an active organization whose id is the FIRST path
--      part, and (candidate path) a candidate of that organization exists and the caller holds ATS_CANDIDATE CREATE, or
--      (rtr path) an application of that organization exists and the caller holds ATS_PIPELINE UPDATE.
--   d. ats.fn_document_object_readable(p_name text)
--      true only while a REGISTERED row points at the object -- ats.candidate_document.storage_path (org-filtered; caller holds
--      ATS_CANDIDATE or ATS_SUBMISSION READ) or ats.rtr_authorization.evidence_storage_path (org-filtered; ATS_CANDIDATE,
--      ATS_SUBMISSION or ATS_PIPELINE READ) -- and the first path part is the caller's organization. An uploaded file nobody
--      registered is unreadable. Read codes equal the tables' own RLS read codes.
--   e. Policies on storage.objects: ats_documents_insert (INSERT, authenticated, writable) and ats_documents_select (SELECT,
--      authenticated, readable). NO UPDATE policy and NO DELETE policy: a stored file cannot be overwritten or removed
--      through the API (a replaced upload keeps its old object, unreferenced and unreadable once its row points elsewhere).
--   No table, column or grant in schema ats changes. Nothing is audited here: the upload is storage, not an ATS command.
--
-- OWNER DECISIONS FLAGGED (see the report):
--   * Registering a file is a SEPARATE step (insert into ats.candidate_document / fn_sign_rtr with the path). Nothing checks that
--     a candidate_document.storage_path points inside the right candidate folder; the READ side is safe anyway (the first path
--     part must be the caller's organization AND an org-filtered registered row must exist), but one candidate's row can
--     point at another candidate's object in the same organization.
--   * ATS interfaces have no DOWNLOAD privilege, so READ is the read gate. Anyone who can read a candidate_document row can open
--     its file (a recruiter sees ID and work-authorization scans). A separate DOWNLOAD privilege is a registration change.
--   * file size and mime type are enforced by the bucket settings at upload (Storage), not by these functions.
--   * Rollback removes the bucket only when it is EMPTY; a non-empty bucket stays (private, unreachable: its policies are gone).
-- Rollback (rollbacks/95_...): drops the two policies and the two functions; deletes the bucket only when no object is in it.
-- Rollback order: 95 is independent; run it anywhere before dropping the storage schema.

begin;

-- 0 preflight --------------------------------------------------------------------------------------------
do $pre$
declare
  v_have int;
begin
  if to_regclass('storage.buckets') is null or to_regclass('storage.objects') is null or to_regprocedure('storage.foldername(text)') is null then
    raise exception 'ATS95_PRECONDITION: storage.buckets, storage.objects or storage.foldername(text) is missing. Nothing was changed.' using errcode = '55000';
  end if;
  if to_regclass('ats.candidate_document') is null or to_regclass('ats.rtr_authorization') is null or to_regclass('ats.candidate') is null
     or to_regclass('ats.candidate_application') is null or to_regprocedure('ats.fn_can(text[],text)') is null
     or to_regprocedure('admin.fn_caller_organization_id()') is null or to_regprocedure('admin.fn_session_must_change_password()') is null then
    raise exception 'ATS95_PRECONDITION: an ats table, ats.fn_can or an admin session helper is missing. Nothing was changed.' using errcode = '55000';
  end if;
  -- The bucket may already exist: a rollback keeps a non-empty bucket on purpose. It must then be private (never made public here).
  if exists (select 1 from storage.buckets where (id = 'ats-documents' or name = 'ats-documents') and (public is distinct from false or id <> name)) then
    raise exception 'ATS95_PRECONDITION: a storage bucket ats-documents exists but is public or inconsistent. Nothing was changed.' using errcode = '55000';
  end if;
  v_have := (select count(*) from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname in ('ats_documents_insert', 'ats_documents_select'))
          + (case when to_regprocedure('ats.fn_document_object_writable(text)') is null then 0 else 1 end)
          + (case when to_regprocedure('ats.fn_document_object_readable(text)') is null then 0 else 1 end);
  -- 4 objects = both policies and both functions (a re-run); 0 = fresh (or the bucket survived a rollback); else drift.
  if v_have not in (0, 4) then
    raise exception 'ATS95_PRECONDITION: ats-documents policies/functions are partly installed (% of 4). Nothing was changed.', v_have using errcode = '55000';
  end if;
end $pre$;

-- 1 helper functions (re-created each run: create or replace) -------------------------------------------
create or replace function ats.fn_document_object_writable(p_name text)
returns boolean language plpgsql stable security definer set search_path = ats, pg_temp as $$
declare
  v_parts text[] := storage.foldername(p_name);
  v_org bigint := admin.fn_caller_organization_id();
begin
  if auth.uid() is null or v_org is null or admin.fn_session_must_change_password() is not false then return false; end if;
  if coalesce(array_length(v_parts, 1), 0) <> 3 or v_parts[1] <> v_org::text then return false; end if;
  if v_parts[2] = 'rtr' then
    return v_parts[3] ~ '^[0-9a-f-]{36}$'
       and exists (select 1 from ats.candidate_application a where a.organization_id = v_org and a.id = v_parts[3]::uuid)
       and coalesce(ats.fn_can(array['ATS_PIPELINE'], 'UPDATE'), false);
  end if;
  return v_parts[2] ~ '^[0-9a-f-]{36}$'
     and v_parts[3] in ('RESUME','PHOTO_ID','WORK_AUTHORIZATION','I94','H1B_APPROVAL','PASSPORT','REFERENCE','OTHER')
     and exists (select 1 from ats.candidate c where c.organization_id = v_org and c.id = v_parts[2]::uuid)
     and coalesce(ats.fn_can(array['ATS_CANDIDATE'], 'CREATE'), false);
end $$;

create or replace function ats.fn_document_object_readable(p_name text)
returns boolean language plpgsql stable security definer set search_path = ats, pg_temp as $$
declare
  v_parts text[] := storage.foldername(p_name);
  v_org bigint := admin.fn_caller_organization_id();
begin
  if auth.uid() is null or v_org is null or admin.fn_session_must_change_password() is not false then return false; end if;
  if coalesce(array_length(v_parts, 1), 0) <> 3 or v_parts[1] <> v_org::text then return false; end if;
  if exists (select 1 from ats.candidate_document d where d.organization_id = v_org and d.storage_path = p_name)
     and coalesce(ats.fn_can(array['ATS_CANDIDATE','ATS_SUBMISSION'], 'READ'), false) then
    return true;
  end if;
  return exists (select 1 from ats.rtr_authorization r where r.organization_id = v_org and r.evidence_storage_path = p_name)
     and coalesce(ats.fn_can(array['ATS_CANDIDATE','ATS_SUBMISSION','ATS_PIPELINE'], 'READ'), false);
end $$;

do $own$
declare s text;
begin
  foreach s in array array['ats.fn_document_object_writable(text)', 'ats.fn_document_object_readable(text)'] loop
    execute format('alter function %s owner to postgres', s);
    execute format('revoke all on function %s from public, anon', s);
    execute format('grant execute on function %s to authenticated', s);
  end loop;
end $own$;

-- 2 bucket + policies (only when absent: the preflight allowed 0 or all 5) ------------------------------
do $bkt$
begin
  if not exists (select 1 from storage.buckets where id = 'ats-documents') then
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    values ('ats-documents', 'ats-documents', false, 10485760,
            array['application/pdf', 'image/png', 'image/jpeg', 'application/msword',
                  'application/vnd.openxmlformats-officedocument.wordprocessingml.document']);
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'ats_documents_insert') then
    create policy ats_documents_insert on storage.objects as permissive for insert to authenticated
      with check (bucket_id = 'ats-documents' and ats.fn_document_object_writable(name));
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'ats_documents_select') then
    create policy ats_documents_select on storage.objects as permissive for select to authenticated
      using (bucket_id = 'ats-documents' and ats.fn_document_object_readable(name));
  end if;
  -- No UPDATE and no DELETE policy on purpose.
end $bkt$;

commit;
