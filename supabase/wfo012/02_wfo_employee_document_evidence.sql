-- WFO-012 / 02 -- Add versioned, reviewable EVIDENCE rows to wfo.wfo_employee_document, alongside the
-- existing one-row-per-type RESUME rows, without changing how resumes are saved.
-- NOT APPLIED. Prerequisite: 01. Recovery: docs/wfo012/RECOVERY.md (not a blind rollback).
-- Tests (disposable local Postgres only): supabase/wfo012/tests/run_local_tests.sh
--
-- Corrective pass (2026-10-01), live catalog read before writing this file:
--   * Live policies on wfo.wfo_employee_document: self_insert, self_update (WFO_MY_RESUME), select +
--     delete (WFO_HR_EMPLOYEE), restrictive active_organization_only + must_change_password_guard.
--     There is NO wfo_employee_document_self_select live. Repo migration 20260930305000 (not yet applied
--     live) CREATES/ALTERS one, and would ALTER it again if run after this file. This file therefore
--     does NOT own that name: it adds a separately named, evidence-only read policy and leaves the
--     legacy name to 305000. The preflight refuses to run if a policy with the legacy name exists in a
--     shape that is not own-row scoped (unknown drift), instead of silently replacing it.
--   * Frontend (src/features/wfo/services/wfo-my-profile.service.ts, uploadMyResume) saves resumes with
--     PostgREST upsert onConflict 'employee_id,document_type'. That conflict target REQUIRES the unique
--     constraint wfo_employee_document_employee_type_key; dropping it makes every resume save fail
--     (42P10). The earlier draft dropped it. This version KEEPS it unchanged.
--   * Evidence rows therefore use document_type = NULL (unique NULLs are distinct, so versions coexist)
--     and identify WHAT they are by document_type_id. A resume row has document_type set and
--     document_type_id NULL. A CHECK makes the two kinds mutually exclusive.
--
-- Rerun behaviour: this file is NOT re-runnable. If its marker objects exist it raises and changes
-- nothing; use 99_verify_readonly.sql to inspect. Any other mismatch with the expected starting state
-- raises with the name of the drifted object. Everything is in one transaction: a failure leaves no
-- partial change.
begin;

-- ---------------------------------------------------------------- preflight (no changes yet)
do $$
declare v_qual text; v_cmd text; v_perm text;
begin
  if exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee_document'
             and column_name = 'document_type_id') then
    raise exception 'WFO-012/02 already applied (wfo_employee_document.document_type_id exists). Not re-running. Inspect with 99_verify_readonly.sql.';
  end if;
  if to_regclass('wfo.wfo_document_type') is null then
    raise exception 'WFO-012/02 needs 01 (wfo.wfo_document_type missing). Nothing changed.';
  end if;
  if not exists (select 1 from pg_constraint where conrelid = 'wfo.wfo_employee_document'::regclass
                 and conname = 'wfo_employee_document_employee_type_key'
                 and pg_get_constraintdef(oid) = 'UNIQUE (employee_id, document_type)') then
    raise exception 'Drift: wfo_employee_document_employee_type_key is not UNIQUE (employee_id, document_type). Resume upsert depends on it. Nothing changed.';
  end if;
  if not exists (select 1 from pg_constraint where conrelid = 'wfo.wfo_employee_document'::regclass
                 and conname = 'wfo_employee_document_type_check') then
    raise exception 'Drift: wfo_employee_document_type_check missing. Nothing changed.';
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_document'
                 and policyname = 'active_organization_only' and permissive = 'RESTRICTIVE' and cmd = 'ALL') then
    raise exception 'Drift: restrictive active_organization_only missing on wfo_employee_document; tenant isolation cannot be assumed. Nothing changed.';
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects'
                 and policyname = 'employee manages own documents') then
    raise exception 'Drift: storage policy "employee manages own documents" missing. Nothing changed.';
  end if;
  select qual, cmd, permissive into v_qual, v_cmd, v_perm from pg_policies
   where schemaname = 'wfo' and tablename = 'wfo_employee_document' and policyname = 'wfo_employee_document_self_select';
  if found and (v_cmd <> 'SELECT' or v_perm <> 'PERMISSIVE'
                or not (v_qual like '%fn_is_own_employee_record%' or v_qual like '%fn_caller_user_id()%')) then
    raise exception 'Drift: wfo_employee_document_self_select exists but is not an own-row SELECT policy: %. Review before applying.', v_qual;
  end if;
  if exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_document'
             and policyname in ('wfo_employee_document_evidence_self_select','wfo_employee_document_compliance_select',
                                'wfo_employee_document_task_insert','wfo_employee_document_evidence_scope'))
     or exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects'
             and policyname in ('wfo_employee_documents_reviewer_read','wfo_evidence_object_no_update','wfo_evidence_object_no_delete')) then
    raise exception 'Drift: some WFO-012/02 policies exist although its columns do not (partial manual change?). Nothing changed.';
  end if;
end $$;

-- ---------------------------------------------------------------- columns and constraints
alter table wfo.wfo_employee_document
  add column document_type_id uuid,
  add column version_number integer check (version_number is null or version_number >= 1),
  add column review_status text
    check (review_status in ('SUBMITTED','UNDER_REVIEW','ACCEPTED','REJECTED','EXPIRED','SUPERSEDED')),
  add column issuing_country_code text check (issuing_country_code ~ '^[A-Z]{2}$'),
  add column expires_on date,
  add column mime_type text,
  add column file_size bigint check (file_size is null or file_size > 0),
  add column submitted_by bigint references admin.app_user(user_id) on delete restrict,
  add column reviewed_by bigint references admin.app_user(user_id) on delete restrict,
  add column reviewed_at timestamptz,
  add column rejection_reason text,
  add constraint wfo_employee_document_type_fkey foreign key (organization_id, document_type_id)
    references wfo.wfo_document_type(organization_id, document_type_id) on delete restrict,
  add constraint wfo_employee_document_reject_reason check (review_status is distinct from 'REJECTED' or btrim(coalesce(rejection_reason,'')) <> ''),
  add constraint wfo_employee_document_org_id_key unique (organization_id, employee_document_id);

-- Resume rows keep document_type NOT NULL through the kind check; evidence rows carry NULL there.
alter table wfo.wfo_employee_document alter column document_type drop not null;
alter table wfo.wfo_employee_document drop constraint wfo_employee_document_type_check;
alter table wfo.wfo_employee_document add constraint wfo_employee_document_type_check check (
  (document_type_id is null and document_type in ('short_resume','detailed_resume')
     and review_status is null and version_number is null)
  or
  (document_type_id is not null and document_type is null
     and review_status is not null and version_number is not null
     -- Evidence objects live under <employee_id>/evidence/ so they never collide with resume names.
     and storage_path like employee_id::text || '/evidence/%'
     -- The file name must never carry an identifier; the app writes an opaque name.
     and file_name !~ '[0-9]{6,}'));
-- wfo_employee_document_employee_type_key UNIQUE (employee_id, document_type) is deliberately kept.
create unique index wfo_employee_document_evidence_version_key
  on wfo.wfo_employee_document (organization_id, employee_id, document_type_id, version_number)
  where document_type_id is not null;
create unique index wfo_employee_document_evidence_path_key
  on wfo.wfo_employee_document (storage_path) where document_type_id is not null;

-- ---------------------------------------------------------------- definer helpers (narrow, read-only)
-- Next version for (employee, type); serialised per pair. Callable only via the trigger's context.
create function wfo.fn_wfo_next_evidence_version(p_org bigint, p_employee uuid, p_type uuid)
returns integer language plpgsql security definer set search_path = wfo, pg_temp as $$
begin
  perform pg_advisory_xact_lock(hashtextextended('wfo_evidence:' || p_employee::text || ':' || p_type::text, 0));
  return coalesce((select max(version_number) from wfo.wfo_employee_document
                    where organization_id = p_org and employee_id = p_employee and document_type_id = p_type), 0) + 1;
end $$;

-- True when a storage object is referenced by an evidence row. Used by restrictive storage policies,
-- so it must not depend on the caller's own read rights on the metadata table.
create function wfo.fn_wfo_is_locked_evidence_object(p_bucket text, p_name text)
returns boolean language sql stable security definer set search_path = wfo, pg_temp as $$
  select p_bucket = 'employee-documents' and exists (
    select 1 from wfo.wfo_employee_document d where d.document_type_id is not null and d.storage_path = p_name)
$$;

create function wfo.fn_wfo_storage_object_exists(p_bucket text, p_name text)
returns boolean language sql stable security definer set search_path = pg_temp as $$
  select exists (select 1 from storage.objects o where o.bucket_id = p_bucket and o.name = p_name)
$$;

revoke all on function wfo.fn_wfo_next_evidence_version(bigint, uuid, uuid) from public, anon;
revoke all on function wfo.fn_wfo_is_locked_evidence_object(text, text) from public, anon;
revoke all on function wfo.fn_wfo_storage_object_exists(text, text) from public, anon;
grant execute on function wfo.fn_wfo_next_evidence_version(bigint, uuid, uuid) to authenticated;
grant execute on function wfo.fn_wfo_is_locked_evidence_object(text, text) to authenticated;
grant execute on function wfo.fn_wfo_storage_object_exists(text, text) to authenticated;

-- ---------------------------------------------------------------- integrity trigger
-- Client sessions (current_user authenticated/anon) are distinguished from SECURITY DEFINER review code
-- (current_user = function owner). This replaces the earlier session-setting flag, which any client
-- able to call set_config() could have forged.
create function wfo.fn_wfo_employee_document_guard()
returns trigger language plpgsql security invoker set search_path = wfo, pg_temp as $$
declare v_client boolean := current_user in ('authenticated', 'anon');
begin
  if tg_op = 'DELETE' then
    if old.document_type_id is not null and old.review_status <> 'SUBMITTED' then
      raise exception 'Reviewed evidence is never deleted; it is superseded by a new version.' using errcode = '42501';
    end if;
    return old;
  end if;

  if tg_op = 'INSERT' then
    if new.document_type_id is null then return new; end if;  -- resume row: legacy behaviour
    if v_client and (new.reviewed_by is not null or new.reviewed_at is not null or new.rejection_reason is not null
                     or coalesce(new.review_status, 'SUBMITTED') <> 'SUBMITTED') then
      raise exception 'New evidence must start as SUBMITTED.' using errcode = '42501';
    end if;
    new.review_status := 'SUBMITTED';
    new.reviewed_by := null; new.reviewed_at := null; new.rejection_reason := null;
    new.submitted_by := admin.fn_caller_user_id();
    new.version_number := wfo.fn_wfo_next_evidence_version(new.organization_id, new.employee_id, new.document_type_id);
    if not wfo.fn_wfo_storage_object_exists('employee-documents', new.storage_path) then
      raise exception 'Upload the file before registering its evidence row.' using errcode = '23503';
    end if;
    return new;
  end if;

  -- UPDATE. Identity of the row never changes, for either kind (closes the legacy self_update gap
  -- whose WITH CHECK does not re-assert own-row ownership).
  if (new.employee_id, new.organization_id, new.document_type, new.document_type_id)
     is distinct from (old.employee_id, old.organization_id, old.document_type, old.document_type_id) then
    raise exception 'Document owner and type are immutable.' using errcode = '42501';
  end if;
  if new.document_type_id is null then return new; end if;  -- resume row: file may be replaced in place

  if (new.storage_path, new.file_name, new.mime_type, new.file_size, new.version_number, new.issuing_country_code,
      new.expires_on, new.submitted_by, new.uploaded_at)
     is distinct from
     (old.storage_path, old.file_name, old.mime_type, old.file_size, old.version_number, old.issuing_country_code,
      old.expires_on, old.submitted_by, old.uploaded_at) then
    raise exception 'Evidence content is immutable; submit a new version instead.' using errcode = '42501';
  end if;
  if v_client and (new.review_status, new.reviewed_by, new.reviewed_at, new.rejection_reason)
        is distinct from (old.review_status, old.reviewed_by, old.reviewed_at, old.rejection_reason) then
    raise exception 'Review fields change only through wfo.fn_review_employee_document.' using errcode = '42501';
  end if;
  return new;
end $$;
create trigger trg_wfo_employee_document_guard before insert or update or delete on wfo.wfo_employee_document
  for each row execute function wfo.fn_wfo_employee_document_guard();

-- A new version supersedes every earlier undecided-or-decided version of the same type. Historical
-- rows, and lifecycle evidence links pointing at them by id, are kept.
create function wfo.fn_wfo_employee_document_supersede()
returns trigger language plpgsql security definer set search_path = wfo, pg_temp as $$
begin
  update wfo.wfo_employee_document set review_status = 'SUPERSEDED'
   where organization_id = new.organization_id and employee_id = new.employee_id
     and document_type_id = new.document_type_id and version_number < new.version_number
     and review_status <> 'SUPERSEDED';
  return null;
end $$;
revoke all on function wfo.fn_wfo_employee_document_supersede() from public, anon;
create trigger trg_wfo_employee_document_supersede after insert on wfo.wfo_employee_document
  for each row when (new.document_type_id is not null) execute function wfo.fn_wfo_employee_document_supersede();

-- ---------------------------------------------------------------- table policies
-- Restrictive scope: an evidence row can only be written by a caller holding WFO_MY_TASK CREATE for
-- their own record. Restrictive, so the legacy permissive self_insert (WFO_MY_RESUME CREATE) cannot be
-- used to submit evidence, and 305000 re-altering the legacy policies cannot undo it.
create policy wfo_employee_document_evidence_scope on wfo.wfo_employee_document as restrictive for insert to authenticated
  with check (document_type_id is null
    or (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_TASK'], 'CREATE')
        and exists (select 1 from wfo.wfo_employee e where e.organization_id = wfo_employee_document.organization_id
          and e.employee_id = wfo_employee_document.employee_id and e.app_user_id is not null
          and e.app_user_id = admin.fn_caller_user_id())));
create policy wfo_employee_document_task_insert on wfo.wfo_employee_document for insert to authenticated
  with check (document_type_id is not null
    and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_TASK'], 'CREATE')
    and exists (select 1 from wfo.wfo_employee e where e.organization_id = wfo_employee_document.organization_id
      and e.employee_id = wfo_employee_document.employee_id and e.app_user_id is not null
      and e.app_user_id = admin.fn_caller_user_id()));
-- Employees read their OWN evidence (not resumes -- those stay under the legacy name owned by 305000).
create policy wfo_employee_document_evidence_self_select on wfo.wfo_employee_document for select to authenticated
  using (document_type_id is not null
    and organization_id = (select admin.fn_caller_organization_id())
    and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_TASK'], 'READ')
    and exists (select 1 from wfo.wfo_employee e where e.organization_id = wfo_employee_document.organization_id
      and e.employee_id = wfo_employee_document.employee_id and e.app_user_id is not null
      and e.app_user_id = admin.fn_caller_user_id()));
create policy wfo_employee_document_compliance_select on wfo.wfo_employee_document for select to authenticated
  using (document_type_id is not null
    and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_DOC_COMPLIANCE'], 'READ'));

-- ---------------------------------------------------------------- storage policies
-- Owned by supabase_storage_admin: if this session may not create them, the whole file rolls back.
do $$
begin
  -- Reviewers may read evidence objects (never resumes) of their active organization.
  execute $p$create policy wfo_employee_documents_reviewer_read on storage.objects for select to authenticated
    using (bucket_id = 'employee-documents' and exists (
      select 1 from wfo.wfo_employee_document d
      where d.document_type_id is not null and d.storage_path = storage.objects.name
        and (storage.foldername(storage.objects.name))[1] = d.employee_id::text
        and d.organization_id = (select admin.fn_caller_organization_id())
        and admin.fn_has_interface_privilege_in_org(d.organization_id, array['WFO_HR_DOC_COMPLIANCE','WFO_HR_LIFECYCLE'], 'READ')))$p$;
  -- Nobody (client side) overwrites or deletes an object an evidence row points at. Restrictive, so the
  -- existing permissive "employee manages own documents" (FOR ALL) can no longer replace it. Other
  -- buckets and resume objects are unaffected: the helper returns false for them.
  execute $p$create policy wfo_evidence_object_no_update on storage.objects as restrictive for update to authenticated
    using (not wfo.fn_wfo_is_locked_evidence_object(bucket_id, name))
    with check (not wfo.fn_wfo_is_locked_evidence_object(bucket_id, name))$p$;
  execute $p$create policy wfo_evidence_object_no_delete on storage.objects as restrictive for delete to authenticated
    using (not wfo.fn_wfo_is_locked_evidence_object(bucket_id, name))$p$;
exception when insufficient_privilege then
  raise exception 'WFO-012/02: this session may not create policies on storage.objects. Run as its owner. Nothing changed.';
end $$;

comment on table wfo.wfo_employee_document is
  'Employee documents. Resume rows: document_type set, one per type (upsert target employee_id,document_type). Evidence rows (WFO-012/02): document_type_id set, versioned, immutable content, reviewed only via wfo.fn_review_employee_document.';

commit;
notify pgrst, 'reload schema';
