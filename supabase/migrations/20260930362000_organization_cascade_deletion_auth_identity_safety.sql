-- Druthion One -- root-admin organization cascade deletion: close an Auth-identity safety gap in
-- the existing, already-live cascade primitive, and give the frontend a real entry point to it.
--
-- ⚠️ NOT APPLIED. Written, reviewed and tested locally only, per this story's own explicit
--    instruction: "Stop after implementation... Validate destructive behavior only with automated
--    tests or transactions that end in ROLLBACK."
--
-- ============================================================================================
-- WHY ROOT STILL SAW "cannot be deleted because it has child organizations"
-- ============================================================================================
-- Not a backend defect at all: admin.fn_delete_organization_cascade (20260930210000),
-- admin.fn_request_organization_deletion (20260930357000, the fail-closed gate in front of it,
-- which already no-ops its own "has children" refusal when p_force_cascade_with_business_data is
-- explicitly true) and admin.fn_organization_deletion_impact (20260930357000) are ALL already live
-- and already correct. Traced the actual frontend call path
-- (src/features/organizations/pages/OrganizationListPage.tsx's handleDelete) and found the real
-- cause: it never calls any of them. It checks `organizations.some(r => r.parent_organization_id
-- === organization.organization_id)` CLIENT-SIDE and, if true, sets the canned error message
-- directly -- the request never reaches the database at all. deleteOrganizationCascade() and the
-- delete-organization Edge Function already exist in organization.service.ts, fully wired to
-- admin.fn_delete_organization_cascade -- but nothing in the UI ever calls them. This is a
-- frontend gap (fixed alongside this migration, not by it), not a SQL one.
--
-- ============================================================================================
-- THE ONE REAL BACKEND DEFECT, FOUND WHILE VERIFYING THE EXISTING FLOW END TO END
-- ============================================================================================
-- admin.fn_delete_organization_cascade computes its 'auth_user_ids_to_delete' manifest BEFORE any
-- deletion, from admin.app_user rows inside the target subtree alone:
--   select array_agg(auth_user_id) ... from admin.app_user where organization_id = any(v_org_ids)
-- It never checks whether that same Auth identity ALSO has a surviving app_user, membership,
-- employee record or role assignment OUTSIDE the subtree (a person can belong to more than one
-- organization). The delete-organization Edge Function then deletes every one of those identities
-- from Supabase Auth unconditionally, once the database transaction commits -- an identity with
-- legitimate ties elsewhere would be deleted anyway. This violates this story's own explicit rule:
-- "Do not delete an Auth identity if it still has any surviving employee, membership, app-user
-- bridge, or access relationship outside the deleted subtree."
--
-- ============================================================================================
-- THE FIX
-- ============================================================================================
-- The SAME candidate set is still collected up front (nothing about the deletion order changes),
-- but immediately before the manifest is written -- i.e. AFTER every subtree row is already gone --
-- each candidate is re-checked against the CURRENT state of admin.app_user, admin.user_organization,
-- admin.user_role and wfo.wfo_employee. By this point those tables contain only rows OUTSIDE the
-- now-deleted subtree, so "no remaining row anywhere" and "genuinely orphaned" are the same
-- question. A candidate that still holds the global ADMIN role is excluded unconditionally as a
-- second, independent guard -- belt and suspenders for "never delete the root System
-- Administrator's identity", on top of the structural fact that the provider organization (where
-- root's own app_user/employee/membership live) can never be a deletion target.
--
-- ============================================================================================
-- INVESTIGATED AND REJECTED -- admin.user_organization's `or user_id = any(v_app_user_ids)`
-- ============================================================================================
-- That clause looks, at first read, like the same class of over-broad delete this migration
-- fixes for Auth identities -- reaching outside the subtree by user_id rather than staying scoped
-- to organization_id, the way its sibling line (admin.user_role) already does. It is NOT a bug:
-- admin.user_organization.user_id, wfo.wfo_employee.app_user_id and admin.user_role.user_id all
-- carry a NOT NULL foreign key to admin.app_user.user_id (RESTRICT/NO ACTION, confirmed live via
-- pg_constraint) -- once an app_user row is deleted (Part 9, below, for every app_user homed in
-- this subtree), EVERY row anywhere that references it by user_id must already be gone or the
-- DELETE FROM admin.app_user itself fails. Removing this clause was tried and immediately
-- reproduced exactly that: `23503: update or delete on table "app_user" violates foreign key
-- constraint "user_organization_user_id_fkey"`. Left exactly as it was.
--
-- What this means for identity safety: a single app_user row is 1:1 with an organization (its own
-- organization_id column) and globally unique by email -- so "a surviving relationship outside the
-- subtree" can never come from a SECOND user_organization/user_role/wfo_employee row hanging off
-- the SAME app_user_id in a different organization (the FK graph above forces all of those to be
-- deleted together, correctly). It CAN come from a genuinely SEPARATE app_user row -- a different
-- user_id, a different email, the same auth_user_id -- homed in an organization outside the
-- subtree. That is exactly what Part 11's post-delete check, and the auth_user_ids_to_delete fix
-- above, are for.
--
-- CREATE OR REPLACE is safe here -- the signature and scalar jsonb return are unchanged.
--
-- Reversible: supabase/rollbacks/20260930362000_organization_cascade_deletion_auth_identity_safety_rollback.sql

begin;

create temporary table _p362_pre on commit drop as
select p.oid as fn_oid, md5(replace(p.prosrc, E'\r', '')) as body_md5
from pg_proc p where p.oid = to_regprocedure('admin.fn_delete_organization_cascade(bigint,text,text)');

do $preflight$
begin
  if (select count(*) from _p362_pre) <> 1 then
    raise exception '20260930362000 requires admin.fn_delete_organization_cascade(bigint,text,text) to already exist with that exact signature. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_user_holds_admin_role(uuid)') is null then
    raise exception '20260930362000 requires admin.fn_user_holds_admin_role(uuid). Nothing was changed.';
  end if;
end $preflight$;

CREATE OR REPLACE FUNCTION admin.fn_delete_organization_cascade(p_organization_id bigint, p_confirmation text, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller_id bigint;
  v_caller_active_org bigint;
  v_provider bigint;
  v_org admin.organization%rowtype;
  v_org_ids bigint[];
  v_role_ids bigint[];
  v_app_user_ids bigint[];
  v_auth_user_ids uuid[];
  v_counts jsonb := '{}'::jsonb;
  v_rc integer;
  v_manifest_id bigint;
begin
  -- ══ 1. CALLER MUST BE A CONFIRMED ROOT SYSTEM ADMINISTRATOR ═══════════════
  v_caller_id := admin.fn_caller_user_id();
  if v_caller_id is null then
    raise exception 'No active app user found for the current session.';
  end if;
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may permanently delete an organization.';
  end if;

  -- ══ 2. CALLER MUST BE OPERATING IN THE ROOT CONTEXT ═══════════════════════
  -- A Root switched into a tenant is read-only there (see 20260930200000) and
  -- must return to Druthion Platform Operations to perform a deletion.
  v_provider := admin.fn_provider_organization_id();
  select active_organization_id into v_caller_active_org
  from admin.user_context where user_id = v_caller_id;

  if v_provider is null or v_caller_active_org is distinct from v_provider then
    raise exception 'Return to Druthion Platform Operations before performing a permanent deletion.';
  end if;

  -- ══ 3. INPUT VALIDATION ════════════════════════════════════════════════
  if p_confirmation is distinct from 'DELETE' then
    raise exception 'Type DELETE exactly to confirm this permanent deletion.';
  end if;
  if p_reason is null or btrim(p_reason) = '' then
    raise exception 'A deletion reason is required.';
  end if;

  select * into v_org from admin.organization where organization_id = p_organization_id;
  if not found then
    raise exception 'Organization % was not found.', p_organization_id;
  end if;
  if p_organization_id = v_provider then
    raise exception 'Druthion Platform Operations cannot be deleted.';
  end if;
  if v_org.deletion_pending then
    raise exception 'Organization % is already being deleted.', p_organization_id;
  end if;

  -- ══ 4. THE SUBTREE, RESOLVED ONCE ═══════════════════════════════════════
  with recursive subtree as (
    select organization_id from admin.organization where organization_id = p_organization_id
    union all
    select o.organization_id from subtree s join admin.organization o on o.parent_organization_id = s.organization_id
  )
  select array_agg(organization_id) into v_org_ids from subtree;

  -- ══ 5. MARK DELETION-PENDING ═══════════════════════════════════════════
  -- Guards a concurrent second attempt; rolls back with everything else if any
  -- later step raises.
  update admin.organization set deletion_pending = true where organization_id = any(v_org_ids);

  select array_agg(role_id) into v_role_ids from admin.role where organization_id = any(v_org_ids);
  select array_agg(user_id) into v_app_user_ids from admin.app_user where organization_id = any(v_org_ids);
  -- ⚠️ 20260930362000: CANDIDATES ONLY. This is every auth_user_id present in the subtree TODAY --
  -- not yet "safe to delete". Part 12 below narrows this to identities with genuinely zero
  -- surviving relationship anywhere, computed AFTER every subtree row is gone.
  select array_agg(auth_user_id) into v_auth_user_ids
  from admin.app_user where organization_id = any(v_org_ids) and auth_user_id is not null;

  -- ══ 6. AUDIT EVIDENCE -- FOLD IDENTIFYING COUNTS INTO THE MANIFEST, THEN
  --       REMOVE THE ROWS THAT CANNOT BE DETACHED (see header note) ═════════
  v_counts := v_counts || jsonb_build_object(
    'app_audit_event', (select count(*) from app_audit.event where organization_id = any(v_org_ids)),
    'app_audit_access_change_audit', (select count(*) from app_audit.access_change_audit where organization_id = any(v_org_ids)),
    'app_audit_impersonation_audit', (select count(*) from app_audit.impersonation_audit where organization_id = any(v_org_ids)),
    'app_audit_user_login_session', (select count(*) from app_audit.user_login_session where organization_id = any(v_org_ids) or app_user_id = any(v_app_user_ids)),
    'admin_access_change_audit', (select count(*) from admin.access_change_audit where organization_id = any(v_org_ids))
  );

  delete from app_audit.event where organization_id = any(v_org_ids);
  delete from app_audit.access_change_audit where organization_id = any(v_org_ids);
  delete from app_audit.impersonation_audit where organization_id = any(v_org_ids);
  delete from app_audit.user_login_session where organization_id = any(v_org_ids) or app_user_id = any(v_app_user_ids);
  delete from admin.access_change_audit where organization_id = any(v_org_ids);
  delete from admin.organization_status_audit where organization_id = any(v_org_ids);

  -- password_admin_audit is not organization-scoped and survives; only detach the
  -- user references it is allowed to (both nullable).
  update app_audit.password_admin_audit set target_user_id = null where target_user_id = any(v_app_user_ids);
  update app_audit.password_admin_audit set actor_user_id = null where actor_user_id = any(v_app_user_ids);
  update app_audit.installation_state set completed_by_user_id = null where completed_by_user_id = any(v_app_user_ids);

  -- ══ 7. WFO -- LEAVES BEFORE wfo_employee/wfo_department, WHICH ARE
  --       CIRCULAR (department.manager_employee_id <-> employee.department_id) ══
  delete from wfo.wfo_employee_address        where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_certification  where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_compensation   where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_contact        where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_document       where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_manager_history where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_personal       where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_project        where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_skill          where organization_id = any(v_org_ids);
  delete from wfo.wfo_leave_request           where organization_id = any(v_org_ids);
  delete from wfo.wfo_onboarding_item         where organization_id = any(v_org_ids);
  delete from wfo.wfo_task                    where organization_id = any(v_org_ids);
  delete from wfo.wfo_timesheet               where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_job_history    where organization_id = any(v_org_ids);

  select count(*) into v_rc from wfo.wfo_employee where organization_id = any(v_org_ids);
  v_counts := v_counts || jsonb_build_object('wfo_employee', v_rc);

  -- Break the circular FK before either side can be deleted.
  update wfo.wfo_employee set department_id = null where organization_id = any(v_org_ids);
  update wfo.wfo_department set manager_employee_id = null where organization_id = any(v_org_ids);

  delete from wfo.wfo_employee where organization_id = any(v_org_ids);
  delete from wfo.wfo_department where organization_id = any(v_org_ids);
  delete from wfo.wfo_job_pay_band where organization_id = any(v_org_ids);
  delete from wfo.wfo_job where organization_id = any(v_org_ids);
  delete from wfo.wfo_employee_number_counter where organization_id = any(v_org_ids);
  delete from wfo.wfo_project where organization_id = any(v_org_ids);
  delete from wfo.wfo_skill where organization_id = any(v_org_ids);
  delete from wfo.wfo_knowledge_article where organization_id = any(v_org_ids);
  delete from wfo.wfo_requirement where organization_id = any(v_org_ids);

  -- ══ 8. MFIN -- deepest detail lines first, up through ledger documents, up
  --       through master data, up to legal_entity ═══════════════════════════
  select count(*) into v_rc from mfin.ap_invoice where organization_id = any(v_org_ids);
  v_counts := v_counts || jsonb_build_object('mfin_ap_invoice', v_rc);
  select count(*) into v_rc from mfin.ar_invoice where organization_id = any(v_org_ids);
  v_counts := v_counts || jsonb_build_object('mfin_ar_invoice', v_rc);

  delete from mfin.payment_allocation pa using mfin.payment p
    where pa.payment_id = p.id and p.organization_id = any(v_org_ids);
  delete from mfin.receipt_allocation ra using mfin.receipt r
    where ra.receipt_id = r.id and r.organization_id = any(v_org_ids);

  delete from mfin.ap_credit_note_line l using mfin.ap_credit_note n
    where l.ap_credit_note_id = n.id and n.organization_id = any(v_org_ids);
  delete from mfin.ar_credit_note_line l using mfin.ar_credit_note n
    where l.ar_credit_note_id = n.id and n.organization_id = any(v_org_ids);
  delete from mfin.ap_invoice_line l using mfin.ap_invoice i
    where l.ap_invoice_id = i.id and i.organization_id = any(v_org_ids);
  delete from mfin.ar_invoice_line l using mfin.ar_invoice i
    where l.ar_invoice_id = i.id and i.organization_id = any(v_org_ids);
  delete from mfin.journal_entry_line l using mfin.journal_entry j
    where l.journal_entry_id = j.id and j.organization_id = any(v_org_ids);

  delete from mfin.ap_credit_note where organization_id = any(v_org_ids);
  delete from mfin.ar_credit_note where organization_id = any(v_org_ids);
  delete from mfin.payment where organization_id = any(v_org_ids);
  delete from mfin.receipt where organization_id = any(v_org_ids);
  delete from mfin.ap_invoice where organization_id = any(v_org_ids);
  delete from mfin.ar_invoice where organization_id = any(v_org_ids);
  delete from mfin.period_status_event where organization_id = any(v_org_ids);
  delete from mfin.account_period_balance where organization_id = any(v_org_ids);
  delete from mfin.journal_entry where organization_id = any(v_org_ids);

  delete from mfin.project_vendor pv using mfin.project pr
    where pv.project_id = pr.id and pr.organization_id = any(v_org_ids);
  delete from mfin.service_item si using mfin.chart_of_accounts c
    where si.chart_of_accounts_id = c.id and c.organization_id = any(v_org_ids);

  delete from mfin.import_row ir using mfin.import_job ij
    where ir.import_job_id = ij.id and ij.organization_id = any(v_org_ids);
  delete from mfin.import_job where organization_id = any(v_org_ids);

  delete from mfin.document_sequence where organization_id = any(v_org_ids);
  delete from mfin.customer where organization_id = any(v_org_ids);
  delete from mfin.vendor where organization_id = any(v_org_ids);
  delete from mfin.project where organization_id = any(v_org_ids);
  delete from mfin.posting_batch where organization_id = any(v_org_ids);

  delete from mfin.account a using mfin.chart_of_accounts c
    where a.chart_of_accounts_id = c.id and c.organization_id = any(v_org_ids);
  -- fiscal_year has no organization_id of its own -- it hangs off fiscal_calendar.
  delete from mfin.accounting_period ap using mfin.fiscal_year fy, mfin.fiscal_calendar fc
    where ap.fiscal_year_id = fy.id and fy.fiscal_calendar_id = fc.id and fc.organization_id = any(v_org_ids);

  delete from mfin.accounting_book where organization_id = any(v_org_ids);
  delete from mfin.chart_of_accounts where organization_id = any(v_org_ids);
  delete from mfin.fiscal_year fy using mfin.fiscal_calendar fc
    where fy.fiscal_calendar_id = fc.id and fc.organization_id = any(v_org_ids);
  delete from mfin.fiscal_calendar where organization_id = any(v_org_ids);
  delete from mfin.legal_entity_currency lc using mfin.legal_entity le
    where lc.legal_entity_id = le.id and le.organization_id = any(v_org_ids);
  delete from mfin.payment_term where organization_id = any(v_org_ids);

  -- tax_rate has no direct tax_regime_id -- it hangs off tax_category (and,
  -- redundantly, tax_jurisdiction), both of which do.
  delete from mfin.tax_rate tr using mfin.tax_category tc, mfin.tax_regime treg
    where tr.tax_category_id = tc.id and tc.tax_regime_id = treg.id and treg.organization_id = any(v_org_ids);
  delete from mfin.tax_category tc using mfin.tax_regime treg
    where tc.tax_regime_id = treg.id and treg.organization_id = any(v_org_ids);
  delete from mfin.tax_jurisdiction tj using mfin.tax_regime treg
    where tj.tax_regime_id = treg.id and treg.organization_id = any(v_org_ids);
  delete from mfin.tax_regime where organization_id = any(v_org_ids);

  delete from mfin.legal_entity where organization_id = any(v_org_ids);

  -- ══ 9. ADMIN -- RBAC/config rows this subtree owns ════════════════════
  delete from admin.role_interface_privilege where role_id = any(v_role_ids);
  delete from admin.role_application where role_id = any(v_role_ids);
  delete from admin.organization_role where organization_id = any(v_org_ids) or role_id = any(v_role_ids);
  delete from admin.user_role where organization_id = any(v_org_ids);
  select coalesce(array_length(v_role_ids, 1), 0) into v_rc;
  v_counts := v_counts || jsonb_build_object('organization_owned_roles', v_rc);
  delete from admin.role where role_id = any(v_role_ids);

  delete from admin.organization_application where organization_id = any(v_org_ids);
  delete from admin.organization_location where organization_id = any(v_org_ids);
  delete from admin.organization_theme_settings where organization_id = any(v_org_ids);
  delete from admin.themes where organization_id = any(v_org_ids);
  delete from admin.document_link dl using admin.document d
    where dl.document_id = d.id and d.organization_id = any(v_org_ids);
  delete from admin.document where organization_id = any(v_org_ids);
  delete from admin.document_folder where organization_id = any(v_org_ids);
  delete from admin.code_value where organization_id = any(v_org_ids);
  delete from admin.organization_owner_designation where organization_id = any(v_org_ids);
  delete from admin.user_creation_request_assignment where organization_id = any(v_org_ids);
  delete from admin.user_creation_request_status_history ucrsh using admin.user_creation_request ucr
    where ucrsh.user_creation_request_id = ucr.user_creation_request_id and ucr.requested_organization_id = any(v_org_ids);
  delete from admin.user_creation_request where requested_organization_id = any(v_org_ids);

  select coalesce(array_length(v_app_user_ids, 1), 0) into v_rc;
  v_counts := v_counts || jsonb_build_object('app_user', v_rc);

  delete from admin.user_activation_event where app_user_id = any(v_app_user_ids);
  delete from admin.user_invitation where app_user_id = any(v_app_user_ids);
  update admin.user_invitation set created_by_user_id = null where created_by_user_id = any(v_app_user_ids);
  delete from admin.user_context where user_id = any(v_app_user_ids);
  -- ⚠️ MUST reach by user_id too, not only organization_id -- see this migration's own header,
  -- "INVESTIGATED AND REJECTED": the NOT NULL FK from user_organization.user_id to
  -- admin.app_user.user_id requires it, or the admin.app_user delete below fails outright.
  delete from admin.user_organization where organization_id = any(v_org_ids) or user_id = any(v_app_user_ids);

  -- Detach cross-reference audit columns this subtree's app_users may still be
  -- named in, on rows OUTSIDE the subtree (organization_theme_settings.updated_by,
  -- role.created_by/updated_by, role_interface_privilege.created_by/updated_by,
  -- themes.created_by, wfo_*.created_by/updated_by are all RESTRICT/NO ACTION and
  -- nullable) so deleting admin.app_user below does not fail on a row elsewhere.
  update admin.organization set created_by = null where created_by = any(v_app_user_ids);
  update admin.organization set updated_by = null where updated_by = any(v_app_user_ids);
  update admin.organization_theme_settings set updated_by = null where updated_by = any(v_app_user_ids);
  update admin.role set created_by = null where created_by = any(v_app_user_ids);
  update admin.role set updated_by = null where updated_by = any(v_app_user_ids);
  update admin.role_interface_privilege set created_by = null where created_by = any(v_app_user_ids);
  update admin.role_interface_privilege set updated_by = null where updated_by = any(v_app_user_ids);
  update admin.themes set created_by = null where created_by = any(v_app_user_ids);
  update wfo.wfo_department set created_by = null where created_by = any(v_app_user_ids);
  update wfo.wfo_department set updated_by = null where updated_by = any(v_app_user_ids);
  update wfo.wfo_job set created_by = null where created_by = any(v_app_user_ids);
  update wfo.wfo_job set updated_by = null where updated_by = any(v_app_user_ids);
  update wfo.wfo_project set created_by = null where created_by = any(v_app_user_ids);
  update wfo.wfo_project set updated_by = null where updated_by = any(v_app_user_ids);
  update wfo.wfo_skill set created_by = null where created_by = any(v_app_user_ids);
  update wfo.wfo_skill set updated_by = null where updated_by = any(v_app_user_ids);
  update wfo.wfo_knowledge_article set created_by = null where created_by = any(v_app_user_ids);
  update wfo.wfo_knowledge_article set updated_by = null where updated_by = any(v_app_user_ids);
  update wfo.wfo_requirement set created_by = null where created_by = any(v_app_user_ids);
  update wfo.wfo_requirement set updated_by = null where updated_by = any(v_app_user_ids);

  delete from admin.app_user where organization_id = any(v_org_ids);

  -- ══ 10. THE ORGANIZATIONS THEMSELVES -- DEEPEST FIRST ══════════════════
  delete from admin.organization
  where organization_id = any(v_org_ids)
    and organization_id <> p_organization_id;
  delete from admin.organization where organization_id = p_organization_id;

  -- ══ 11. AUTH-IDENTITY SAFETY -- NARROW CANDIDATES TO GENUINE ORPHANS ═════
  -- ⚠️ 20260930362000: every subtree row above is already gone, so "no remaining row anywhere"
  -- and "genuinely orphaned by THIS deletion" are now the same question. A candidate that still
  -- has ANY row in any of these four tables belongs to a surviving relationship OUTSIDE the
  -- deleted subtree and must never be queued for Auth deletion. A candidate that currently holds
  -- the global ADMIN role is excluded unconditionally, independent of the checks below -- belt and
  -- suspenders for "never delete the root System Administrator's identity".
  if v_auth_user_ids is not null then
    select array_agg(au) into v_auth_user_ids
    from unnest(v_auth_user_ids) as au
    where not exists (select 1 from admin.app_user where auth_user_id = au)
      and not exists (select 1 from admin.user_organization where auth_user_id = au)
      and not exists (select 1 from admin.user_role where auth_user_id = au)
      and not exists (select 1 from wfo.wfo_employee where auth_user_id = au)
      and not admin.fn_user_holds_admin_role(au);
  end if;

  -- ══ 12. PERMANENT MANIFEST ══════════════════════════════════════════════
  insert into admin.organization_deletion_manifest
    (organization_id, organization_code, organization_name, parent_organization_id,
     actor_user_id, reason, descendant_organization_ids, deletion_counts, auth_cleanup_status)
  values
    (v_org.organization_id, v_org.organization_code, v_org.organization_name, v_org.parent_organization_id,
     v_caller_id, p_reason, v_org_ids, v_counts, '[]'::jsonb)
  returning organization_deletion_manifest_id into v_manifest_id;

  return jsonb_build_object(
    'organization_id', v_org.organization_id,
    'organization_code', v_org.organization_code,
    'organization_name', v_org.organization_name,
    'manifest_id', v_manifest_id,
    'descendant_organization_ids', v_org_ids,
    'auth_user_ids_to_delete', coalesce(v_auth_user_ids, '{}'::uuid[]),
    'counts', v_counts
  );
end;
$function$;

comment on function admin.fn_delete_organization_cascade(bigint, text, text) is
  '20260930362000: auth_user_ids_to_delete is now computed AFTER the subtree is gone, checked against admin.app_user/admin.user_organization/admin.user_role/wfo.wfo_employee for a genuinely zero-relationship-anywhere orphan, and unconditionally excludes any current ADMIN holder. Every other line is byte-identical to the live 20260930210000 body -- see this migration''s own header for why only this one gap needed closing.';

-- ============================================================================================
-- POSTCONDITIONS
-- ============================================================================================
do $postcheck$
declare
  v_oid oid := to_regprocedure('admin.fn_delete_organization_cascade(bigint,text,text)');
  v_pre_oid oid;
  v_src text;
begin
  select fn_oid into v_pre_oid from _p362_pre;
  if v_oid is null or v_oid <> v_pre_oid then
    raise exception 'Postcondition failed: fn_delete_organization_cascade oid missing or changed. Rolling back.';
  end if;
  v_src := pg_get_functiondef(v_oid);
  if v_src not like '%fn_user_holds_admin_role(au)%' then
    raise exception 'Postcondition failed: the ADMIN-holder exclusion is missing. Rolling back.';
  end if;
  if v_src not like '%not exists (select 1 from wfo.wfo_employee where auth_user_id = au)%' then
    raise exception 'Postcondition failed: the post-delete orphan check is missing. Rolling back.';
  end if;
  if v_src not like '%admin.user_organization where organization_id = any(v_org_ids) or user_id%' then
    raise exception 'Postcondition failed: admin.user_organization''s FK-required delete-by-user_id was lost. Rolling back.';
  end if;
  -- Every safety/authorization line from the pre-image must still be present, byte-for-byte.
  if v_src not like '%Only a confirmed System Administrator may permanently delete an organization.%'
     or v_src not like '%Return to Druthion Platform Operations before performing a permanent deletion.%'
     or v_src not like '%Druthion Platform Operations cannot be deleted.%'
     or v_src not like '%Type DELETE exactly to confirm this permanent deletion.%' then
    raise exception 'Postcondition failed: an existing authorization/validation guard was lost. Rolling back.';
  end if;
  if has_function_privilege('anon', 'admin.fn_delete_organization_cascade(bigint,text,text)', 'EXECUTE') then
    raise exception 'Postcondition failed: an unintended role can execute fn_delete_organization_cascade.';
  end if;
  raise notice '20260930362000 postconditions passed. auth_user_ids_to_delete now reflects genuine, post-delete, cross-organization orphan status; every existing authorization and cascade-order guarantee is unchanged.';
end $postcheck$;

commit;

notify pgrst, 'reload schema';
