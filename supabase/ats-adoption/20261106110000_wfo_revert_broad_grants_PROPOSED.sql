-- 20261106110000 — Revert the broad table grants of the withdrawn 20261106100000_wfo_table_grant_gaps run, keep only what is needed.
--
-- The withdrawn file was applied on 2026-11-06 and granted 40 table privileges in wfo, recorded in admin.grant_gap_fix_log.
-- Several undid deliberate lockdowns:
--   * SELECT on wfo_employee_bank_account / wfo_employee_tax_profile exposed the ciphertext columns (account_number_enc,
--     number_fingerprint, pan_enc) that file 27 limits to column-level SELECT on safe columns only;
--   * UPDATE/DELETE on wfo_payroll_run, wfo_payslip, wfo_employee_compensation, INSERT/UPDATE on bank account and tax profile:
--     these are meant to change only through the payroll / pay functions (owner rule, audit);
--   * UPDATE on wfo_ats_offer replaced the column-level UPDATE grant (terms only);
--   * UPDATE/DELETE on wfo_employee_document: uploaded evidence is immutable.
-- This file:
--   1. revokes EXACTLY the privileges that run recorded as GRANTED (nothing else is touched, so column-level grants that
--      existed before -- bank account / tax profile safe columns, offer terms -- stay as they were);
--   2. grants back what the app needs: SELECT on wfo_employee_compensation (People > Compensation), after checking its RLS,
--      restrictive policies and that every SELECT policy is gated; and the SAFE-column SELECT on bank account / tax profile
--      exactly as file 27 defines it (masked last 4, bank, IFSC, tax regime -- never the ciphertext).
-- It also folds in 20261106100000_wfo_employee_compensation_read_PROPOSED.sql (do not run that one separately).

begin;

do $pre$
begin
  if to_regclass('admin.grant_gap_fix_log') is null then
    raise exception 'admin.grant_gap_fix_log not found: the broad grant file was not applied here. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.grant_gap_fix_log where outcome = 'GRANTED') then
    raise exception 'No GRANTED rows in admin.grant_gap_fix_log. Nothing was changed.';
  end if;
end $pre$;

-- 1. Revoke exactly what the broad run granted.
do $revert$
declare r record; n int := 0;
begin
  for r in select distinct schema_name, table_name, action from admin.grant_gap_fix_log where outcome = 'GRANTED' loop
    execute format('revoke %s on table %I.%I from authenticated', r.action, r.schema_name, r.table_name);
    n := n + 1;
  end loop;
  update admin.grant_gap_fix_log set outcome = 'REVERTED', reason = 'Reverted by 20261106110000' where outcome = 'GRANTED';
  raise notice '% privileges revoked.', n;
end $revert$;

-- 2. The one privilege the app needs.
do $pre2$
begin
  if not exists (select 1 from pg_class where oid = 'wfo.wfo_employee_compensation'::regclass and relrowsecurity) then
    raise exception 'RLS is not enabled on wfo.wfo_employee_compensation. Rolled back.';
  end if;
  if (select count(*) from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_compensation'
        and policyname in ('active_organization_only', 'must_change_password_guard') and permissive = 'RESTRICTIVE') <> 2 then
    raise exception 'Restrictive organization / password policies missing on wfo_employee_compensation. Rolled back.';
  end if;
  if exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_compensation'
               and permissive = 'PERMISSIVE' and cmd in ('SELECT', 'ALL')
               and coalesce(qual, '') !~* '(fn_has_interface_privilege_in_org|fn_wfo_is_own_employee|auth\.uid\(\)|fn_current_employee_id|fn_caller_user_id)') then
    raise exception 'An ungated SELECT policy exists on wfo_employee_compensation. Rolled back.';
  end if;
end $pre2$;
grant select on table wfo.wfo_employee_compensation to authenticated;

-- 3. Bank account / tax profile: SAFE columns only (masked last 4, bank, IFSC, regime), exactly as file 27 defines them.
--    The Compensation screen reads these; the ciphertext columns stay unreadable.
grant select (bank_account_id, organization_id, employee_id, account_holder_name, bank_name, branch, ifsc, account_last4, status, created_at, updated_at, created_by_auth_user_id, updated_by_auth_user_id)
  on wfo.wfo_employee_bank_account to authenticated;
grant select (tax_profile_id, organization_id, employee_id, pan_last4, tax_regime, status, created_at, updated_at, created_by_auth_user_id, updated_by_auth_user_id)
  on wfo.wfo_employee_tax_profile to authenticated;

-- 4. Offers: revoking table-level UPDATE also removed the column-level UPDATE that 20261002022033 granted. Restore exactly
--    those columns (terms only); status and approval fields stay function-only.
grant update (currency_code, base_salary, bonus_amount, equity_summary, start_date, expires_at, document_storage_path, updated_by, updated_at)
  on wfo.wfo_ats_offer to authenticated;

-- Postcheck: the sensitive paths are closed again, the needed read is open.
do $post$
begin
  -- No secret column of either table may be readable (checked only for columns that exist).
  if exists (select 1 from pg_attribute a
              where a.attrelid in (to_regclass('wfo.wfo_employee_bank_account'), to_regclass('wfo.wfo_employee_tax_profile'))
                and a.attnum > 0 and not a.attisdropped
                and a.attname in ('account_number_enc', 'number_fingerprint', 'pan_enc')
                and has_column_privilege('authenticated', a.attrelid, a.attname, 'SELECT')) then
    raise exception 'Postcheck failed: bank account / PAN ciphertext is still readable. Rolled back.';
  end if;
  if has_table_privilege('authenticated', 'wfo.wfo_payroll_run', 'UPDATE') or has_table_privilege('authenticated', 'wfo.wfo_payslip', 'DELETE') then
    raise exception 'Postcheck failed: payroll is still writable through the table API. Rolled back.';
  end if;
  if has_table_privilege('authenticated', 'wfo.wfo_ats_offer', 'UPDATE') or has_column_privilege('authenticated', 'wfo.wfo_ats_offer', 'status', 'UPDATE') then
    raise exception 'Postcheck failed: offer status is writable through the table API. Rolled back.';
  end if;
  if not has_column_privilege('authenticated', 'wfo.wfo_ats_offer', 'base_salary', 'UPDATE') then
    raise exception 'Postcheck failed: offer terms are not editable. Rolled back.';
  end if;
  if not has_table_privilege('authenticated', 'wfo.wfo_employee_compensation', 'SELECT') then
    raise exception 'Postcheck failed: compensation read was not granted. Rolled back.';
  end if;
  if has_table_privilege('authenticated', 'wfo.wfo_employee_compensation', 'INSERT') or has_table_privilege('authenticated', 'wfo.wfo_employee_compensation', 'UPDATE') then
    raise exception 'Postcheck failed: compensation is writable through the table API. Rolled back.';
  end if;
end $post$;

notify pgrst, 'reload schema';
commit;

-- Verify (read-only): what is open now on the tables the broad run touched.
select l.table_name, l.action,
       has_table_privilege('authenticated', format('%I.%I', l.schema_name, l.table_name), l.action) as table_level_now
from (select distinct schema_name, table_name, action from admin.grant_gap_fix_log) l
order by 1, 2;
