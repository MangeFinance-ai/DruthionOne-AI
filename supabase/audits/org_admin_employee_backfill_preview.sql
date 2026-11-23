-- DRY RUN of migration 20260930310000: who WOULD get an employee record, who would not and why. Writes nothing.
--
-- Run it BEFORE applying the migration on a database that has 230000 ... 300000 applied (and 310000's function created but not yet run), or any time after.
-- The migration itself runs the same function once with p_dry_run = false; `true` is the default, so a bare call is always a preview.
--
-- Read the result like this:
--   would_create   an eligible administrator with no employee: the migration will create one. `derived` shows where every field comes from;
--                  needs_review = true means a REQUIRED field had to be defaulted (a human should look).
--   has_employee   already an employee of that organization: untouched.
--   needs_review   a record exists that might be the same person but is not linked to this login, or the only record is terminated: NOTHING is written.
--   excluded       not an employee by rule -- `reason` says which rule (workforce_not_provisioned, not_primary_organization, account_not_active,
--                  marked_non_employee, organization_not_active, not_an_active_member, no_auth_user).
--
-- To keep a technical / service account out BEFORE applying, mark it on the Auth user (no schema change):
--   update auth.users set raw_app_meta_data = raw_app_meta_data || '{"non_employee": true}' where id = '<auth uuid>';
--
-- Before 230000 is applied the function does not exist yet; use supabase/audits/legacy_profile_table_inventory_2026-09-26.sql, section 7, instead.

select auth_user_id, organization_id, outcome, reason, needs_review, employee_number, derived - 'roles' as derived, derived -> 'roles' as administrator_roles
from wfo.fn_backfill_organization_administrators(true)
order by organization_id, outcome, auth_user_id;

select outcome, reason, count(*) as pairs
from wfo.fn_backfill_organization_administrators(true)
group by outcome, reason
order by outcome, reason;
