-- Druthion One -- fix a real, live-blocking defect found immediately after deploying
-- 20260930362000: deleting Druthion Operations or TTD LTD (or any organization with a
-- organization_role_publication_backfill_log row) failed outright with a raw, unhandled
-- foreign-key violation, surfaced to the browser as the generic "Unable to delete this
-- organization. Please try again."
--
-- ⚠️ NOT YET APPLIED AT THE TIME THIS FILE WAS WRITTEN. Reproduced first, live, in a transaction
--    that rolled back immediately after (never committed):
--
--   23503: update or delete on table "organization" violates foreign key constraint
--   "organization_role_publication_backfill_log_organization_id_fkey" on table
--   "organization_role_publication_backfill_log"
--
-- ============================================================================================
-- ROOT CAUSE
-- ============================================================================================
-- admin.organization_role_publication_backfill_log (20260930361000 -- the role-publication
-- backfill applied earlier in this same engagement) carries:
--   organization_id bigint not null references admin.organization(organization_id)
-- with no ON DELETE action (default RESTRICT). admin.fn_delete_organization_cascade
-- (20260930210000, corrected once already by 20260930362000) was written before this table
-- existed and was never updated to delete from it -- the exact same class of gap 20260930362000
-- itself exists to close, just for a table that postdates every earlier version of this function
-- rather than one that predates it. Confirmed live: Druthion Platform Operations (the provider,
-- 4 rows -- moot, the provider can never be deleted anyway), Druthion Operations (3 rows) and
-- TTD LTD (1 row) all carry entries from that backfill, which is exactly why both of the
-- organizations reported as failing have one.
--
-- ============================================================================================
-- THE FIX
-- ============================================================================================
-- One additional DELETE, in the SAME place this function already deletes its other
-- organization-scoped audit/provenance tables (admin.organization_status_audit, right above it):
-- admin.organization_role_publication_backfill_log where organization_id = any(v_org_ids). This is
-- pure migration provenance (which organizations a specific backfill touched, and how), never
-- business data or a compliance-relevant audit trail -- safe to remove alongside the organization
-- it describes, exactly like its neighboring audit deletes.
--
-- CREATE OR REPLACE is safe here -- the signature and scalar jsonb return are unchanged. This is a
-- NEW, additive migration -- 20260930362000 is already applied live and is not amended.
--
-- Reversible: supabase/rollbacks/20260930363000_organization_cascade_deletion_backfill_log_fk_fix_rollback.sql

begin;

create temporary table _p363_pre on commit drop as
select p.oid as fn_oid, md5(replace(p.prosrc, E'\r', '')) as body_md5
from pg_proc p where p.oid = to_regprocedure('admin.fn_delete_organization_cascade(bigint,text,text)');

do $preflight$
begin
  if (select count(*) from _p363_pre) <> 1 then
    raise exception '20260930363000 requires admin.fn_delete_organization_cascade(bigint,text,text) to already exist with that exact signature. Nothing was changed.';
  end if;
  if to_regclass('admin.organization_role_publication_backfill_log') is null then
    raise exception '20260930363000 requires 20260930361000 (admin.organization_role_publication_backfill_log). Nothing was changed.';
  end if;
  if (select body_md5 from _p363_pre) <> 'e81bd6c5eff1a8e46a64bf02e9cba9f3' then
    raise exception '20260930363000 requires the exact 20260930362000 pre-image body (md5 e81bd6c5eff1a8e46a64bf02e9cba9f3); found a different body live. Nothing was changed -- this migration was written against a specific known pre-image and refuses to guess.';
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
  -- ⚠️ 20260930363000: admin.organization_role_publication_backfill_log (20260930361000) carries a
  -- NOT NULL FK to admin.organization with no ON DELETE action -- fn_delete_organization_cascade
  -- never learned about it (the table postdates every earlier version of this function), so
  -- deleting any organization with a backfill-log row failed outright with a raw 23503, live,
  -- reproduced for Druthion Operations and TTD LTD in a rolled-back transaction before writing this
  -- fix. Pure migration provenance, never business data or an audit trail worth preserving past the
  -- organization it describes -- deleted alongside it, exactly like the audit tables right above.
  delete from admin.organization_role_publication_backfill_log where organization_id = any(v_org_ids);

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
  '20260930363000: also deletes admin.organization_role_publication_backfill_log rows for the subtree -- a NOT NULL FK to admin.organization with no ON DELETE action, added by 20260930361000 after this function was last written, blocked every deletion of an organization that backfill had touched. Every other line is byte-identical to the live 20260930362000 body.';

do $postcheck$
declare
  v_oid oid := to_regprocedure('admin.fn_delete_organization_cascade(bigint,text,text)');
  v_pre_oid oid;
  v_src text;
begin
  select fn_oid into v_pre_oid from _p363_pre;
  if v_oid is null or v_oid <> v_pre_oid then
    raise exception 'Postcondition failed: fn_delete_organization_cascade oid missing or changed. Rolling back.';
  end if;
  v_src := pg_get_functiondef(v_oid);
  if v_src not like '%delete from admin.organization_role_publication_backfill_log where organization_id = any(v_org_ids)%' then
    raise exception 'Postcondition failed: the new backfill-log delete is missing. Rolling back.';
  end if;
  -- Every safety/authorization line from 20260930362000 must still be present, byte-for-byte.
  if v_src not like '%Only a confirmed System Administrator may permanently delete an organization.%'
     or v_src not like '%Return to Druthion Platform Operations before performing a permanent deletion.%'
     or v_src not like '%Druthion Platform Operations cannot be deleted.%'
     or v_src not like '%not admin.fn_user_holds_admin_role(au)%'
     or v_src not like '%not exists (select 1 from wfo.wfo_employee where auth_user_id = au)%' then
    raise exception 'Postcondition failed: an existing 20260930362000 guard was lost. Rolling back.';
  end if;
  if has_function_privilege('anon', 'admin.fn_delete_organization_cascade(bigint,text,text)', 'EXECUTE') then
    raise exception 'Postcondition failed: an unintended role can execute fn_delete_organization_cascade.';
  end if;
  raise notice '20260930363000 postconditions passed. admin.organization_role_publication_backfill_log rows for the deleted subtree are now removed as part of the same cascade; every 20260930362000 guarantee is unchanged.';
end $postcheck$;

commit;

notify pgrst, 'reload schema';
