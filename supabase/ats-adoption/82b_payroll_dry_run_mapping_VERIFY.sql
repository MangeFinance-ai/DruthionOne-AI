-- VERIFY for file 82b. READ-ONLY. ONE row; paste the single cell.
-- Expected: ledger 1, exactly 3 active rows (SALARY_EXPENSE 6000, PAYROLL_PAYABLE 2200, STATUTORY_LIABILITY TDS_192 2140), every row created_by the nil uuid with the seed note, no function changed.
select jsonb_build_object(
 'ledger', (select count(*) from supabase_migrations.schema_migrations where version = '20261119076700'),
 'mappings', (select jsonb_agg(jsonb_build_object('role', m.role_code, 'code', m.statutory_code, 'account', a.account_code, 'name', a.account_name, 'status', m.status, 'seed', m.note = 'file 82b seed: DTSPVTLTD dry run', 'nil_actor', m.created_by = '00000000-0000-0000-0000-000000000000') order by m.role_code)
     from mfin.payroll_account_map m join mfin.account a on a.id = m.account_id where m.legal_entity_id = '637b7c29-c58e-4e46-b433-46f1be77ba14' and m.status = 'ACTIVE'),
 'other_entities_mapped', (select count(*) from mfin.payroll_account_map where legal_entity_id <> '637b7c29-c58e-4e46-b433-46f1be77ba14'),
 'file76_postings', (select count(*) from mfin.payroll_run_posting)
) as verify82b;
