-- File 82b: map payroll accounts for ONE entity (DTSPVTLTD, org 181, entity 637b7c29-c58e-4e46-b433-46f1be77ba14) so the first dry run of file 76 can post.
-- Ledger version 20261119076700 (name payroll_dry_run_mapping_dtspvtltd). Apply AFTER 82a (20261119076500). A DATA file: no functions are created or changed.
-- It writes exactly three mappings, through the same guard trigger the Setup screen will use, so a wrong account is refused:
--   SALARY_EXPENSE -> account 6000
--   PAYROLL_PAYABLE -> account 2200
--   STATUTORY_LIABILITY TDS_192 -> account 2140
-- Why direct inserts: fn_mfin_payroll_account_map_save reads the logged-in user (auth.uid) and the SQL editor has none. The rows are written with
-- the nil uuid as created_by and the note 'file 82b seed: DTSPVTLTD dry run', so they are recognisable as a seed. The Setup screen replaces them later (a new save makes the old row INACTIVE).
-- Needed by the November run 92e69960-c04d-46cc-8453-e6059fd4befd: gross 28,000 = Dr 6000; TDS_192 5,040 = Cr 2140; net 22,960 = Cr 2200. Zero PT lines are skipped.
-- Deliberately NOT mapped (no usable account exists yet): other statutory codes, advances, loans, employer-borne lines. A run that needs them is refused with the list.
begin;
do $$
declare v_le uuid := '637b7c29-c58e-4e46-b433-46f1be77ba14'; v_n integer; v_why text; r record;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261119076700') then raise exception 'PAY82B_DRIFT: file 82b is already applied. Nothing was changed.'; end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261119076500') then raise exception 'PAY82B_DRIFT: file 82a is not applied. Apply it first. Nothing was changed.'; end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version > '20261119076500' and version <> '20261119076700') then raise exception 'PAY82B_DRIFT: a migration newer than 82a is already applied; re-baseline this file first. Nothing was changed.'; end if;
  if not exists (select 1 from mfin.legal_entity where id = v_le and organization_id = 181 and legal_entity_code = 'DTSPVTLTD' and upper(status) = 'ACTIVE') then raise exception 'PAY82B_DRIFT: entity DTSPVTLTD (org 181) is not the active entity expected. Nothing was changed.'; end if;
  if exists (select 1 from mfin.payroll_account_map where legal_entity_id = v_le and status = 'ACTIVE') then raise exception 'PAY82B_DRIFT: this entity already has active payroll mappings. Nothing was changed.'; end if;
  for r in select * from (values
    ('SALARY_EXPENSE', null, '6000'),
    ('PAYROLL_PAYABLE', null, '2200'),
    ('STATUTORY_LIABILITY', 'TDS_192', '2140')) as t(role_code, statutory_code, account_code)
  loop
    select count(*) into v_n from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id where c.legal_entity_id = v_le and a.account_code = r.account_code;
    if v_n <> 1 then raise exception 'PAY82B_DRIFT: account % is found % times in the entity chart (expected once). Nothing was changed.', r.account_code, v_n; end if;
    v_why := mfin.fn_mfin_payroll_account_refusal((select a.id from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id where c.legal_entity_id = v_le and a.account_code = r.account_code), v_le, r.role_code);
    if v_why is not null then raise exception 'PAY82B_DRIFT: %. Nothing was changed.', v_why; end if;
  end loop;
end $$;

insert into mfin.payroll_account_map (organization_id, legal_entity_id, role_code, statutory_code, deduction_type, account_id, note, created_by, updated_by)
select 181, '637b7c29-c58e-4e46-b433-46f1be77ba14', t.role_code, t.statutory_code, null, a.id, 'file 82b seed: DTSPVTLTD dry run', '00000000-0000-0000-0000-000000000000', '00000000-0000-0000-0000-000000000000'
from (values
    ('SALARY_EXPENSE', null, '6000'),
    ('PAYROLL_PAYABLE', null, '2200'),
    ('STATUTORY_LIABILITY', 'TDS_192', '2140')) as t(role_code, statutory_code, account_code)
join mfin.account a on a.account_code = t.account_code
join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id and c.legal_entity_id = '637b7c29-c58e-4e46-b433-46f1be77ba14';

do $$
begin
  if (select count(*) from mfin.payroll_account_map where legal_entity_id = '637b7c29-c58e-4e46-b433-46f1be77ba14' and status = 'ACTIVE') <> 3 then raise exception 'PAY82B_POSTCHECK: expected exactly 3 active mappings.'; end if;
end $$;

insert into supabase_migrations.schema_migrations (version, name) values ('20261119076700', 'payroll_dry_run_mapping_dtspvtltd');
notify pgrst, 'reload schema';
commit;
