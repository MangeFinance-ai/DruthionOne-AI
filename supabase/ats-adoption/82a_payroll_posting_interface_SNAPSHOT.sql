-- SNAPSHOT for file 82a. READ-ONLY. Run BEFORE applying; it returns ONE row (paste the single cell).
-- Expected: file76_applied 1, this_applied 0, newer 0, app4_active 1, module26_active 1, monthly_payroll_present 1,
--   interface_posting_exists 0, route_used 0, component_key_used 0, display_order_12_used 0, role_mfin_admin 1, privileges_ok 3.
select jsonb_build_object(
 'file76_applied', (select count(*) from supabase_migrations.schema_migrations where version = '20261119076000'),
 'this_applied', (select count(*) from supabase_migrations.schema_migrations where version = '20261119076500'),
 'newer', (select count(*) from supabase_migrations.schema_migrations where version > '20261119076000' and version <> '20261119076500'),
 'app4_active', (select count(*) from admin.application where application_id = 4 and application_code = 'MFIN' and status = true),
 'module26_active', (select count(*) from admin.application_module where module_id = 26 and application_id = 4 and module_code = 'MFIN_PAYROLL' and status = true),
 'monthly_payroll_present', (select count(*) from admin.application_interface where interface_code = 'MFIN_MONTHLY_PAYROLL' and module_id = 26 and application_id = 4 and status = true),
 'payroll_pages_today', (select jsonb_agg(jsonb_build_object('code', interface_code, 'display_order', display_order) order by display_order)
    from admin.application_interface where application_id = 4 and module_id = 26 and parent_interface_id is null and status = true),
 'interface_posting_exists', (select count(*) from admin.application_interface where interface_code = 'MFIN_PAYROLL_POSTING'),
 'route_used', (select count(*) from admin.application_interface where route = '/mfin/payroll/posting'),
 'component_key_used', (select count(*) from admin.application_interface where component_key = 'mfin.payroll.posting'),
 'display_order_12_used', (select count(*) from admin.application_interface where application_id = 4 and module_id = 26 and parent_interface_id is null and display_order = 12 and status = true),
 'role_mfin_admin', (select count(*) from admin.role where role_code = 'MFIN_ADMIN' and status = true),
 'privileges_ok', (select count(*) from admin.privilege where privilege_code in ('READ', 'APPROVE', 'DELETE') and status = true),
 'mfin_admin_grants_on_monthly_payroll_today', (select jsonb_agg(p.privilege_code order by p.privilege_code)
    from admin.role_interface_privilege rip join admin.role r on r.role_id = rip.role_id and r.role_code = 'MFIN_ADMIN'
    join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_MONTHLY_PAYROLL'
    join admin.privilege p on p.privilege_id = rip.privilege_id where rip.status and rip.effect = 'ALLOW')
) as snapshot82a;
