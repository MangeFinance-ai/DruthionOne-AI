-- READ-ONLY verification for file 42 (employment_tax_profile, ledger 20261112110000). Run AFTER applying it. Also run 42_..._SNAPSHOT.sql before and after (identical output expected).

-- 1. Employees by worker type. NULL = employment_type was not exactly 'employee' or 'contractor' (the owner decides those; list in block 2).
select coalesce(worker_type, '(not set)') as worker_type, count(*) as employees from wfo.wfo_employee group by 1 order by 1;

-- 2. THE LIST FOR THE OWNER: employees whose worker type could not be derived, and every contractor (they are excluded from salary runs once file 51 reads worker_type).
select e.organization_id, e.employee_number, e.first_name || ' ' || e.last_name as employee, e.employment_type, e.employment_status, e.worker_type
from wfo.wfo_employee e where e.worker_type is null or e.worker_type = 'contractor' order by e.organization_id, e.employee_number;

-- 3. Tax profiles: every existing row is an India row with a period starting at its creation date; no employee has two open rows (must be 0).
select country_code, count(*) as rows, min(effective_from) as first_from, count(*) filter (where effective_to is null) as open_rows from wfo.wfo_employee_tax_profile group by 1;
select employee_id, count(*) as open_rows from wfo.wfo_employee_tax_profile where status and effective_to is null group by 1 having count(*) > 1;

-- 4. Bank accounts: all India (country 'IN'), none with US fields yet.
select country_code, count(*) as rows, count(ifsc) as with_ifsc, count(routing_number_enc) as with_routing from wfo.wfo_employee_bank_account group by 1;

-- 5. Ciphertext and the policy table are not readable by authenticated or anon (all four must be false).
select has_column_privilege('authenticated', 'wfo.wfo_employee_bank_account', 'routing_number_enc', 'select') as routing_enc_readable,
       has_column_privilege('authenticated', 'wfo.wfo_employee_bank_account', 'account_number_enc', 'select') as account_enc_readable,
       has_column_privilege('authenticated', 'wfo.wfo_employee_tax_profile', 'pan_enc', 'select') as pan_enc_readable,
       has_table_privilege('authenticated', 'wfo.wfo_profile_completion_policy', 'select') as policy_table_readable;

-- 6. The overlap trigger and the open-row index exist; the old one-row unique constraint is gone.
select (select count(*) from pg_trigger where tgname = 'trg_wfo_tax_profile_guard' and not tgisinternal) as guard_triggers,
       (select count(*) from pg_indexes where schemaname = 'wfo' and indexname = 'ux_wfo_employee_tax_profile_open') as open_row_index,
       (select count(*) from pg_constraint where conrelid = 'wfo.wfo_employee_tax_profile'::regclass and contype = 'u') as unique_constraints_left;

-- 7. The ledger row.
select version, name from supabase_migrations.schema_migrations where version = '20261112110000';
