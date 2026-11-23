-- WFO-012 / 01 -- Document type catalogue (what a document IS).
-- NOT APPLIED. Run manually in the order given in docs/wfo012/SQL_APPLY_ORDER.md.
-- Rollback: supabase/wfo012/rollbacks/01_wfo_document_type_rollback.sql
--
-- Why a new table: the live catalog has no WFO document-type list. wfo_employee_document.document_type
-- is free text restricted by a CHECK to two resume codes; admin.document.document_type_code is MFIN's
-- finance-document vocabulary with no sensitivity/purpose. admin.code_value cannot carry sensitivity or
-- a controlled tax/identity purpose, which the addendum (sections 5A and 7) requires.
--
-- Deliberately ABSENT: any "is_mandatory" or "is_taxable" flag. Whether a document is required is a
-- contextual requirement (file 03), never a property of the type. One Passport type, not one per country:
-- issuing country lives on the submission (file 02).
begin;

create table wfo.wfo_document_type (
  document_type_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id) on delete restrict,
  type_code text not null check (type_code ~ '^[A-Z][A-Z0-9_]{1,63}$'),
  display_name text not null check (btrim(display_name) <> ''),
  description text,
  category_code text not null check (category_code in
    ('IDENTITY','TAX','WORK_AUTHORIZATION','EDUCATION','CLEARANCE','AGREEMENT','PAYROLL','RESUME','GENERAL')),
  -- Controlled purpose: only a type whose purpose is TAX_IDENTIFICATION can ever satisfy a tax-evidence
  -- requirement. A checkbox on an upload cannot promote an arbitrary document (addendum section 7).
  purpose_code text check (purpose_code in
    ('IDENTITY_EVIDENCE','TAX_IDENTIFICATION','WORK_AUTHORIZATION','EDUCATION_EVIDENCE','CLEARANCE_EVIDENCE','SIGNED_AGREEMENT')),
  sensitivity_code text not null default 'INTERNAL' check (sensitivity_code in ('INTERNAL','CONFIDENTIAL','RESTRICTED')),
  requires_expiry boolean not null default false,
  requires_issuing_country boolean not null default false,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  created_by bigint references admin.app_user(user_id) on delete restrict,
  updated_at timestamptz not null default now(),
  updated_by bigint references admin.app_user(user_id) on delete restrict,
  unique (organization_id, type_code),
  unique (organization_id, document_type_id)
);

grant select, insert, update on wfo.wfo_document_type to authenticated;
grant all on wfo.wfo_document_type to service_role;
alter table wfo.wfo_document_type enable row level security;

-- Same two restrictive guards every wfo table carries (copied from the live wfo.wfo_task policies).
create policy active_organization_only on wfo.wfo_document_type as restrictive for all to authenticated
  using (organization_id = (select admin.fn_caller_organization_id()))
  with check (organization_id = (select admin.fn_caller_organization_id()));
create policy must_change_password_guard on wfo.wfo_document_type as restrictive for all to authenticated
  using ((select admin.fn_session_must_change_password()) is not true)
  with check ((select admin.fn_session_must_change_password()) is not true);

-- Anyone who must see a checklist needs the type names; no file content is exposed by this table.
create policy wfo_document_type_select on wfo.wfo_document_type for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id,
    array['WFO_CFG_PROCESS_TEMPLATE','WFO_HR_LIFECYCLE','WFO_HR_DOC_COMPLIANCE','WFO_MY_PROFILE'], 'READ'));
create policy wfo_document_type_insert on wfo.wfo_document_type for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_PROCESS_TEMPLATE'], 'CREATE'));
create policy wfo_document_type_update on wfo.wfo_document_type for update to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_PROCESS_TEMPLATE'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_PROCESS_TEMPLATE'], 'UPDATE'));
-- No DELETE: retire with is_active = false so historical submissions keep resolving.

-- type_code is immutable once created: requirements and snapshots reference it.
create trigger trg_wfo_document_type_stamp_audit before insert or update on wfo.wfo_document_type
  for each row execute function wfo.fn_wfo_operations_stamp_audit('type_code');

commit;
notify pgrst, 'reload schema';
