CREATE OR REPLACE FUNCTION admin.fn_delete_organization_cascade(p_organization_id bigint, p_confirmation text, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller_active_org bigint;
  v_provider bigint;
  v_org admin.organization%rowtype;
  v_org_ids bigint[];
  v_role_ids bigint[];
  v_auth_user_ids uuid[];
  v_counts jsonb := '{}'::jsonb;
  v_rc integer;
  v_manifest_id bigint;
begin
  if auth.uid() is null or not admin.fn_auth_account_usable(auth.uid()) then
    raise exception 'No active account was found for the current session.';
  end if;
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may permanently delete an organization.';
  end if;
  v_provider := admin.fn_provider_organization_id();
  select active_organization_id into v_caller_active_org
  from admin.user_context where auth_user_id = auth.uid();
  if v_provider is null or v_caller_active_org is distinct from v_provider then
    raise exception 'Return to Druthion Platform Operations before performing a permanent deletion.';
  end if;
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
  with recursive subtree as (
    select organization_id from admin.organization where organization_id = p_organization_id
    union all
    select o.organization_id from subtree s join admin.organization o on o.parent_organization_id = s.organization_id
  )
  select array_agg(organization_id) into v_org_ids from subtree;
  update admin.organization set deletion_pending = true where organization_id = any(v_org_ids);
  select array_agg(role_id) into v_role_ids from admin.role where organization_id = any(v_org_ids);
  -- The Auth identities this deletion can orphan: everyone with a membership or an employee record in the subtree who holds NOTHING outside it and is not the System Administrator.
  select array_agg(distinct x.auth_user_id) into v_auth_user_ids
  from (select uo.auth_user_id from admin.user_organization uo where uo.organization_id = any(v_org_ids)
        union select e.auth_user_id from wfo.wfo_employee e where e.organization_id = any(v_org_ids) and e.auth_user_id is not null) x
  where not exists (select 1 from admin.user_organization u2 where u2.auth_user_id = x.auth_user_id and u2.organization_id <> all(v_org_ids))
    and not exists (select 1 from admin.user_role r2 where r2.auth_user_id = x.auth_user_id and r2.organization_id <> all(v_org_ids))
    and not exists (select 1 from wfo.wfo_employee e2 where e2.auth_user_id = x.auth_user_id and e2.organization_id <> all(v_org_ids))
    and not admin.fn_user_holds_admin_role(x.auth_user_id);
  v_counts := v_counts || jsonb_build_object(
    'app_audit_event', (select count(*) from app_audit.event where organization_id = any(v_org_ids)),
    'app_audit_access_change_audit', (select count(*) from app_audit.access_change_audit where organization_id = any(v_org_ids)),
    'app_audit_impersonation_audit', (select count(*) from app_audit.impersonation_audit where organization_id = any(v_org_ids)),
    'app_audit_user_login_session', (select count(*) from app_audit.user_login_session where organization_id = any(v_org_ids) or auth_user_id = any(v_auth_user_ids)),
    'admin_access_change_audit', (select count(*) from admin.access_change_audit where organization_id = any(v_org_ids))
  );
  delete from app_audit.event where organization_id = any(v_org_ids);
  delete from app_audit.access_change_audit where organization_id = any(v_org_ids);
  delete from app_audit.impersonation_audit where organization_id = any(v_org_ids);
  delete from app_audit.user_login_session where organization_id = any(v_org_ids) or auth_user_id = any(v_auth_user_ids);
  delete from admin.access_change_audit where organization_id = any(v_org_ids);
  delete from admin.organization_status_audit where organization_id = any(v_org_ids);
  delete from admin.organization_role_publication_backfill_log where organization_id = any(v_org_ids);
  update app_audit.password_admin_audit set target_auth_user_id = null where target_auth_user_id = any(v_auth_user_ids);
  update app_audit.password_admin_audit set actor_auth_user_id = null where actor_auth_user_id = any(v_auth_user_ids);
  update app_audit.installation_state set completed_by_auth_user_id = null where completed_by_auth_user_id = any(v_auth_user_ids);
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
  -- ⚠️ ATS (re-stated by 20261007165000): the seven wfo_ats_* tables (20261002022033) carry NOT NULL FKs to
  -- admin.organization with no ON DELETE action, and opening/application/scorecard also reference
  -- wfo_employee, wfo_department and wfo_job -- so they must go BEFORE those parents below, or any
  -- organization with recruiting data fails to delete with a raw 23503. Children first.
  v_counts := v_counts || jsonb_build_object(
    'wfo_ats_opening', (select count(*) from wfo.wfo_ats_opening where organization_id = any(v_org_ids)),
    'wfo_ats_candidate', (select count(*) from wfo.wfo_ats_candidate where organization_id = any(v_org_ids)),
    'wfo_ats_application', (select count(*) from wfo.wfo_ats_application where organization_id = any(v_org_ids)),
    'wfo_ats_offer', (select count(*) from wfo.wfo_ats_offer where organization_id = any(v_org_ids))
  );
  delete from wfo.wfo_ats_scorecard           where organization_id = any(v_org_ids);
  delete from wfo.wfo_ats_interview           where organization_id = any(v_org_ids);
  delete from wfo.wfo_ats_offer               where organization_id = any(v_org_ids);
  delete from wfo.wfo_ats_stage_history       where organization_id = any(v_org_ids);
  delete from wfo.wfo_ats_application         where organization_id = any(v_org_ids);
  delete from wfo.wfo_ats_candidate           where organization_id = any(v_org_ids);
  delete from wfo.wfo_ats_opening             where organization_id = any(v_org_ids);
  select count(*) into v_rc from wfo.wfo_employee where organization_id = any(v_org_ids);
  v_counts := v_counts || jsonb_build_object('wfo_employee', v_rc);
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
  execute 'alter table mfin.document_sequence disable trigger trg_mfin_guard_document_sequence';
  delete from mfin.document_sequence where organization_id = any(v_org_ids);
  execute 'alter table mfin.document_sequence enable trigger trg_mfin_guard_document_sequence';
  delete from mfin.customer where organization_id = any(v_org_ids);
  delete from mfin.vendor where organization_id = any(v_org_ids);
  delete from mfin.project where organization_id = any(v_org_ids);
  delete from mfin.posting_batch where organization_id = any(v_org_ids);
  delete from mfin.account a using mfin.chart_of_accounts c
    where a.chart_of_accounts_id = c.id and c.organization_id = any(v_org_ids);
  execute 'alter table mfin.accounting_period disable trigger trg_mfin_guard_accounting_period';
  delete from mfin.accounting_period ap using mfin.fiscal_year fy, mfin.fiscal_calendar fc
    where ap.fiscal_year_id = fy.id and fy.fiscal_calendar_id = fc.id and fc.organization_id = any(v_org_ids);
  execute 'alter table mfin.accounting_period enable trigger trg_mfin_guard_accounting_period';
  delete from mfin.accounting_book where organization_id = any(v_org_ids);
  delete from mfin.chart_of_accounts where organization_id = any(v_org_ids);
  delete from mfin.fiscal_year fy using mfin.fiscal_calendar fc
    where fy.fiscal_calendar_id = fc.id and fc.organization_id = any(v_org_ids);
  delete from mfin.fiscal_calendar where organization_id = any(v_org_ids);
  delete from mfin.legal_entity_currency lc using mfin.legal_entity le
    where lc.legal_entity_id = le.id and le.organization_id = any(v_org_ids);
  delete from mfin.payment_term where organization_id = any(v_org_ids);
  delete from mfin.tax_rate tr using mfin.tax_category tc, mfin.tax_regime treg
    where tr.tax_category_id = tc.id and tc.tax_regime_id = treg.id and treg.organization_id = any(v_org_ids);
  delete from mfin.tax_category tc using mfin.tax_regime treg
    where tc.tax_regime_id = treg.id and treg.organization_id = any(v_org_ids);
  delete from mfin.tax_jurisdiction tj using mfin.tax_regime treg
    where tj.tax_regime_id = treg.id and treg.organization_id = any(v_org_ids);
  delete from mfin.tax_regime where organization_id = any(v_org_ids);
  delete from mfin.legal_entity where organization_id = any(v_org_ids);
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
  select coalesce(array_length(v_auth_user_ids, 1), 0) into v_rc;
  v_counts := v_counts || jsonb_build_object('login', v_rc);
  delete from admin.user_activation_event where auth_user_id = any(v_auth_user_ids);
  delete from admin.user_invitation where auth_user_id = any(v_auth_user_ids);
  update admin.user_invitation set created_by_auth_user_id = null where created_by_auth_user_id = any(v_auth_user_ids);
  delete from admin.user_context where auth_user_id = any(v_auth_user_ids);
  update admin.user_context set active_organization_id = null, active_application_id = null where active_organization_id = any(v_org_ids);
  delete from admin.user_organization where organization_id = any(v_org_ids);
  update admin.organization set created_by_auth_user_id = null where created_by_auth_user_id = any(v_auth_user_ids);
  update admin.organization set updated_by_auth_user_id = null where updated_by_auth_user_id = any(v_auth_user_ids);
  update admin.organization_theme_settings set updated_by_auth_user_id = null where updated_by_auth_user_id = any(v_auth_user_ids);
  update admin.role set created_by_auth_user_id = null where created_by_auth_user_id = any(v_auth_user_ids);
  update admin.role set updated_by_auth_user_id = null where updated_by_auth_user_id = any(v_auth_user_ids);
  update admin.role_interface_privilege set created_by_auth_user_id = null where created_by_auth_user_id = any(v_auth_user_ids);
  update admin.role_interface_privilege set updated_by_auth_user_id = null where updated_by_auth_user_id = any(v_auth_user_ids);
  update admin.themes set created_by_auth_user_id = null where created_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_department set created_by_auth_user_id = null where created_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_department set updated_by_auth_user_id = null where updated_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_job set created_by_auth_user_id = null where created_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_job set updated_by_auth_user_id = null where updated_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_project set created_by_auth_user_id = null where created_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_project set updated_by_auth_user_id = null where updated_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_skill set created_by_auth_user_id = null where created_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_skill set updated_by_auth_user_id = null where updated_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_knowledge_article set created_by_auth_user_id = null where created_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_knowledge_article set updated_by_auth_user_id = null where updated_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_requirement set created_by_auth_user_id = null where created_by_auth_user_id = any(v_auth_user_ids);
  update wfo.wfo_requirement set updated_by_auth_user_id = null where updated_by_auth_user_id = any(v_auth_user_ids);
  delete from admin.organization
  where organization_id = any(v_org_ids)
    and organization_id <> p_organization_id;
  delete from admin.organization where organization_id = p_organization_id;
  if v_auth_user_ids is not null then
    select array_agg(au) into v_auth_user_ids
    from unnest(v_auth_user_ids) as au
    where not exists (select 1 from admin.user_organization where auth_user_id = au)
      and not exists (select 1 from admin.user_role where auth_user_id = au)
      and not exists (select 1 from wfo.wfo_employee where auth_user_id = au)
      and not admin.fn_user_holds_admin_role(au);
  end if;
  insert into admin.organization_deletion_manifest
    (organization_id, organization_code, organization_name, parent_organization_id,
     actor_auth_user_id, reason, descendant_organization_ids, deletion_counts, auth_cleanup_status)
  values
    (v_org.organization_id, v_org.organization_code, v_org.organization_name, v_org.parent_organization_id,
     auth.uid(), p_reason, v_org_ids, v_counts, '[]'::jsonb)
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
$function$
