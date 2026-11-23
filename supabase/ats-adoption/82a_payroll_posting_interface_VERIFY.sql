-- VERIFY for file 82a. READ-ONLY. Run AFTER applying; it returns ONE row (paste the single cell).
-- Expected: ledger 1; interface present with route /mfin/payroll/posting, component_key mfin.payroll.posting, display_order 12,
--   application_id 4, module_id 26, parent_interface_id null, status true; mfin_admin_privileges = ["APPROVE","DELETE","READ"]
--   plus whatever the auto-enablement trigger added (DOWNLOAD, EXPORT, FULL_ACCESS, IMPORT, PUBLISH -- read it, do not assume it);
--   other_roles_with_any_grant empty; user_role_rows_on_this_interface 0; file76_fn_grants_unchanged lists all five functions
--   (still authenticated-only, as in 76_payroll_ledger_posting_VERIFY.sql); payroll_payments_interface_still_absent 0.
select jsonb_build_object(
 'ledger', (select count(*) from supabase_migrations.schema_migrations where version = '20261119076500'),
 'interface', (select jsonb_build_object('interface_id', interface_id, 'interface_code', interface_code, 'interface_type', interface_type,
      'application_id', application_id, 'module_id', module_id, 'parent_interface_id', parent_interface_id, 'route', route,
      'component_key', component_key, 'is_navigable', is_navigable, 'display_order', display_order, 'status', status)
    from admin.application_interface where interface_code = 'MFIN_PAYROLL_POSTING'),
 'mfin_admin_privileges', (select jsonb_agg(p.privilege_code order by p.privilege_code)
    from admin.role_interface_privilege rip join admin.role r on r.role_id = rip.role_id and r.role_code = 'MFIN_ADMIN'
    join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_PAYROLL_POSTING'
    join admin.privilege p on p.privilege_id = rip.privilege_id where rip.status and rip.effect = 'ALLOW'),
 'other_roles_with_any_grant', (select jsonb_agg(distinct r.role_code order by r.role_code)
    from admin.role_interface_privilege rip join admin.role r on r.role_id = rip.role_id
    join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_PAYROLL_POSTING'
    where rip.status and rip.effect = 'ALLOW' and r.role_code <> 'MFIN_ADMIN'),
 'user_role_rows_on_this_interface', (select count(*) from admin.user_role ur join admin.application_interface ai on ai.interface_id = ur.interface_id and ai.interface_code = 'MFIN_PAYROLL_POSTING'),
 'file76_fn_grants_unchanged', (select jsonb_agg(f order by f) from unnest(array[
      'fn_mfin_payroll_post_preview(uuid,date,boolean)', 'fn_mfin_payroll_post_run(uuid,date,text)', 'fn_mfin_payroll_reverse_posting(uuid,date,text)',
      'fn_mfin_payroll_exclude_run(uuid,text)', 'fn_mfin_payroll_integration_errors(bigint,date)']) f
    where has_function_privilege('authenticated', 'mfin.' || f, 'execute')),
 'payroll_payments_interface_still_absent', (select count(*) from admin.application_interface where interface_code = 'MFIN_PAYROLL_PAYMENTS')
) as verify82a;
