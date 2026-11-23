-- SNAPSHOT for file 82b. READ-ONLY. ONE row; paste the single cell.
-- Expected: file82a_applied 1, file82b_applied 0, newer 0, entity found true, active_mappings 0, every account found 1 with refusal null.
select jsonb_build_object(
 'file82a_applied', (select count(*) from supabase_migrations.schema_migrations where version = '20261119076500'),
 'file82b_applied', (select count(*) from supabase_migrations.schema_migrations where version = '20261119076700'),
 'newer', (select count(*) from supabase_migrations.schema_migrations where version > '20261119076500' and version <> '20261119076700'),
 'entity_found', exists (select 1 from mfin.legal_entity where id = '637b7c29-c58e-4e46-b433-46f1be77ba14' and organization_id = 181 and legal_entity_code = 'DTSPVTLTD' and upper(status) = 'ACTIVE'),
 'active_mappings', (select count(*) from mfin.payroll_account_map where legal_entity_id = '637b7c29-c58e-4e46-b433-46f1be77ba14' and status = 'ACTIVE'),
 'accounts', (select jsonb_agg(jsonb_build_object('role', t.role_code, 'code', t.statutory_code, 'account', t.account_code,
        'found', (select count(*) from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id where c.legal_entity_id = '637b7c29-c58e-4e46-b433-46f1be77ba14' and a.account_code = t.account_code),
        'refusal', mfin.fn_mfin_payroll_account_refusal((select min(a.id::text)::uuid from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id where c.legal_entity_id = '637b7c29-c58e-4e46-b433-46f1be77ba14' and a.account_code = t.account_code), '637b7c29-c58e-4e46-b433-46f1be77ba14', t.role_code)))
     from (values
    ('SALARY_EXPENSE', null, '6000'),
    ('PAYROLL_PAYABLE', null, '2200'),
    ('STATUTORY_LIABILITY', 'TDS_192', '2140')) as t(role_code, statutory_code, account_code))
) as snapshot82b;
