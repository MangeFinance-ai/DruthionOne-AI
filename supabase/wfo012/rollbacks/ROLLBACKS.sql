-- WFO-012 GUARDED teardown. Read docs/wfo012/RECOVERY.md first.
-- Use only when the objects are verified unused. Each block raises (changing nothing) if any guard fails.
-- Never deletes wfo.wfo_task rows. Never drops shared wfo_task columns. Never touches storage objects.
-- Run blocks individually, newest first (06, 05, 04, 03, 02, 01), and only for files you applied.

-- 06 -- removes the WFO_MY_TASK row only if nothing references it ----------------------------
begin;
do $$ declare v_id bigint; begin
  select interface_id into v_id from admin.application_interface ai join admin.application a using (application_id)
   where a.application_code = 'WFO' and ai.interface_code = 'WFO_MY_TASK';
  if v_id is null then raise notice '06: not registered; nothing to do.'; return; end if;
  if exists (select 1 from admin.role_interface_privilege where interface_id = v_id)
     or exists (select 1 from admin.application_interface where parent_interface_id = v_id) then
    raise exception '06: WFO_MY_TASK has privileges or children. Revoke in Admin first. Nothing changed.';
  end if;
  delete from admin.application_interface where interface_id = v_id;
end $$;
commit;

-- 05 -- functions only; safe while no caller depends on them --------------------------------
begin;
drop function if exists wfo.fn_complete_lifecycle_task(uuid, text);
drop function if exists wfo.fn_lifecycle_requirement_satisfied(uuid);
drop function if exists wfo.fn_review_employee_document(uuid, text, text);
drop function if exists wfo.fn_start_employee_journey(uuid, text, uuid, jsonb);
drop function if exists wfo.fn_publish_process_template(uuid, text, boolean);
commit;

-- 04 -- only if every runtime table is empty and no lifecycle task exists --------------------
begin;
do $$ declare t text; n bigint; begin
  foreach t in array array['wfo_integration_event','wfo_lifecycle_task_approval','wfo_lifecycle_task_evidence',
    'wfo_lifecycle_requirement','wfo_lifecycle_task_dependency','wfo_lifecycle_task','wfo_employee_process'] loop
    if to_regclass('wfo.' || t) is not null then
      execute format('select count(*) from wfo.%I', t) into n;
      if n > 0 then raise exception '04: wfo.% has % rows. Runtime data exists: fix forward (RECOVERY.md §4). Nothing changed.', t, n; end if;
    end if;
  end loop;
  if exists (select 1 from information_schema.columns where table_schema='wfo' and table_name='wfo_task' and column_name='source_code') then
    execute 'select count(*) from wfo.wfo_task where source_code is not null' into n;
    if n > 0 then raise exception '04: % wfo_task rows carry source_code. Not deleting tasks. Nothing changed.', n; end if;
  end if;
end $$;
drop table if exists wfo.wfo_integration_event, wfo.wfo_lifecycle_task_approval, wfo.wfo_lifecycle_task_evidence,
  wfo.wfo_lifecycle_requirement, wfo.wfo_lifecycle_task_dependency, wfo.wfo_lifecycle_task, wfo.wfo_employee_process;
-- Shared wfo_task columns (task_number, source_code, completed_at, completed_by, cancellation_reason) are
-- intentionally LEFT IN PLACE. Removing them requires a separate reviewed change.
commit;

-- 03 -- only if no template exists --------------------------------------------------------
begin;
do $$ declare n bigint; begin
  if to_regclass('wfo.wfo_process_template') is not null then
    select count(*) into n from wfo.wfo_process_template;
    if n > 0 then raise exception '03: % process templates exist. Retire with is_active = false instead. Nothing changed.', n; end if;
  end if;
  if to_regclass('wfo.wfo_employee_process') is not null then
    raise exception '03: 04 objects still exist; tear down 04 first. Nothing changed.';
  end if;
end $$;
drop table if exists wfo.wfo_process_template_requirement_type, wfo.wfo_process_template_requirement,
  wfo.wfo_process_template_task_dependency, wfo.wfo_process_template_task, wfo.wfo_process_template;
drop function if exists wfo.fn_wfo_template_dependency_no_cycle();
drop function if exists wfo.fn_wfo_process_template_guard_immutable();
commit;

-- 02 -- only if no evidence row exists; resumes are untouched ------------------------------
begin;
do $$ declare n bigint; begin
  select count(*) into n from wfo.wfo_employee_document where document_type_id is not null;
  if n > 0 then raise exception '02: % evidence rows exist. Evidence is never discarded by teardown. Nothing changed.', n; end if;
  if to_regclass('wfo.wfo_lifecycle_task_evidence') is not null then
    raise exception '02: 04 objects still reference this table; tear down 04 first. Nothing changed.';
  end if;
end $$;
drop policy if exists wfo_evidence_object_no_delete on storage.objects;
drop policy if exists wfo_evidence_object_no_update on storage.objects;
drop policy if exists wfo_employee_documents_reviewer_read on storage.objects;
drop policy if exists wfo_employee_document_compliance_select on wfo.wfo_employee_document;
drop policy if exists wfo_employee_document_evidence_self_select on wfo.wfo_employee_document;
drop policy if exists wfo_employee_document_task_insert on wfo.wfo_employee_document;
drop policy if exists wfo_employee_document_evidence_scope on wfo.wfo_employee_document;
-- wfo_employee_document_self_select is NOT dropped: it belongs to 20260930305000, not to 02.
drop trigger if exists trg_wfo_employee_document_supersede on wfo.wfo_employee_document;
drop trigger if exists trg_wfo_employee_document_guard on wfo.wfo_employee_document;
drop function if exists wfo.fn_wfo_employee_document_supersede();
drop function if exists wfo.fn_wfo_employee_document_guard();
drop function if exists wfo.fn_wfo_storage_object_exists(text, text);
drop function if exists wfo.fn_wfo_is_locked_evidence_object(text, text);
drop function if exists wfo.fn_wfo_next_evidence_version(bigint, uuid, uuid);
drop index if exists wfo.wfo_employee_document_evidence_path_key;
drop index if exists wfo.wfo_employee_document_evidence_version_key;
alter table wfo.wfo_employee_document drop constraint wfo_employee_document_type_check;
alter table wfo.wfo_employee_document add constraint wfo_employee_document_type_check check (document_type in ('short_resume','detailed_resume'));
alter table wfo.wfo_employee_document alter column document_type set not null;
alter table wfo.wfo_employee_document drop constraint wfo_employee_document_org_id_key,
  drop constraint wfo_employee_document_reject_reason, drop constraint wfo_employee_document_type_fkey,
  drop column rejection_reason, drop column reviewed_at, drop column reviewed_by, drop column submitted_by,
  drop column file_size, drop column mime_type, drop column expires_on, drop column issuing_country_code,
  drop column review_status, drop column version_number, drop column document_type_id;
commit;

-- 01 -- only if no document type exists ----------------------------------------------------
begin;
do $$ declare n bigint; begin
  if to_regclass('wfo.wfo_document_type') is null then return; end if;
  select count(*) into n from wfo.wfo_document_type;
  if n > 0 then raise exception '01: % document types exist. Retire with is_active = false. Nothing changed.', n; end if;
  if exists (select 1 from information_schema.columns where table_schema='wfo' and table_name='wfo_employee_document' and column_name='document_type_id') then
    raise exception '01: 02 still references the catalogue; tear down 02 first. Nothing changed.';
  end if;
end $$;
drop table if exists wfo.wfo_document_type;
commit;
notify pgrst, 'reload schema';
