-- PROPOSED -- NOT APPLIED.
-- File 82a: add ONLY the interface MFIN_PAYROLL_POSTING, and grant it to MFIN_ADMIN. This is a narrow slice of the eventual
-- file 82 (docs/payroll-ledger-spec/mfin-payroll-accounting-fix-spec-v1.md section 8.10), pulled forward on its own so the
-- five fn_mfin_payroll_* functions of file 76 stop failing closed (42501 "That record is not in your active organization"
-- / permission-shaped refusal) for MFIN_ADMIN, and the owner can dry-run preview / post / exclude / reverse on a real run
-- from the SQL editor before files 77-81 are written. It does NOT add MFIN_PAYROLL_PAYMENTS, and does NOT add the other
-- roles of spec section 15 (CONTROLLER, FINAD, ACCOUNTANT, AUDITOR, PAYROLL_ADMIN) -- those wait for the owner's answers
-- to Q9 and Q18 and are written into file 82 proper, after the front end is deployed, exactly as the spec says.
-- Ledger version 20261119076500 (name payroll_posting_interface_early). Deliberately sits between file 76 (20261119076000)
-- and the future file 77 (planned 20261119077000) so later files keep ascending ledger versions in their numbered order.
-- Apply AFTER file 76.
-- Creates: one admin.application_interface row --
--   MFIN_PAYROLL_POSTING  "Post to ledger"  PAGE  application 4 (MFIN), module 26 (Payroll), parent none,
--   route /mfin/payroll/posting, component_key mfin.payroll.posting, navigable, display_order 12
--   (between MFIN_MONTHLY_PAYROLL "Pay runs" at 10 and MFIN_PAYROLL_STATUTORY "Taxes and statutory" at 20, per spec 8.10).
-- Grants: admin.role_interface_privilege rows for MFIN_ADMIN only -- READ (fn_mfin_payroll_post_preview, _integration_errors),
--   APPROVE (fn_mfin_payroll_post_run, _exclude_run), DELETE (fn_mfin_payroll_reverse_posting) -- per spec section 15.
--   Explicit rows are inserted even though the files-24/26 global-role auto-enablement trigger is expected to also grant
--   MFIN_ADMIN DOWNLOAD, EXPORT, FULL_ACCESS, IMPORT and PUBLISH on the new row (the pattern file 34 documented and files
--   56g/60g both found necessary): an explicit privilege row makes what the function's fn_mfin_write_org(interface, privilege)
--   check is looking for unmistakable, instead of relying on FULL_ACCESS being read as "all". The postcheck below reports,
--   but does not assume, what the trigger actually did.
-- Component key mfin.payroll.posting has NO registry entry yet (src/features/mfin/mfin-component-registry.ts is untouched by
--   this file) and resolves to null until the front end is built (phase 6 of the spec); a browser that somehow reaches the
--   route renders nothing, it does not get a database error. This file only unblocks the FUNCTIONS, called directly from the
--   SQL editor during the dry run, not from a screen.
-- Does not touch: MFIN_PAYROLL_PAYMENTS, any role other than MFIN_ADMIN, any function, any other table, the front end.
-- Error codes: none raised by the five posting functions as a result of this file; it only writes admin.application_interface
--   and admin.role_interface_privilege rows. The PAY82A_DRIFT / PAY82A_POSTCHECK exceptions below are this file's own guards.
-- Rollback: rollbacks/82a_payroll_posting_interface_PROPOSED_rollback.sql. It refuses while a user_role row references the
--   interface (someone was individually granted it through the app after this file) or while a later ledger version is applied.

begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261119076500') then
    raise exception 'PAY82A_DRIFT: file 82a is already applied. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261119076000') then
    raise exception 'PAY82A_DRIFT: file 76 (payroll_ledger_posting) is not applied. Apply it first. Nothing was changed.';
  end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version > '20261119076000' and version <> '20261119076500') then
    raise exception 'PAY82A_DRIFT: a migration newer than file 76 is already applied; re-baseline this file first. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application where application_id = 4 and application_code = 'MFIN' and status = true) then
    raise exception 'PAY82A_DRIFT: application_id 4 (MFIN) is missing or inactive. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_module where module_id = 26 and application_id = 4 and module_code = 'MFIN_PAYROLL' and status = true) then
    raise exception 'PAY82A_DRIFT: module_id 26 (MFIN_PAYROLL, application 4) is missing or inactive. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'MFIN_MONTHLY_PAYROLL' and module_id = 26 and application_id = 4 and status = true) then
    raise exception 'PAY82A_DRIFT: MFIN_MONTHLY_PAYROLL is missing from module 26. Nothing was changed.';
  end if;
  if exists (select 1 from admin.application_interface where interface_code = 'MFIN_PAYROLL_POSTING') then
    raise exception 'PAY82A_DRIFT: interface_code MFIN_PAYROLL_POSTING already exists. Nothing was changed.';
  end if;
  if exists (select 1 from admin.application_interface where route = '/mfin/payroll/posting') then
    raise exception 'PAY82A_DRIFT: route /mfin/payroll/posting is already used. Nothing was changed.';
  end if;
  if exists (select 1 from admin.application_interface where component_key = 'mfin.payroll.posting') then
    raise exception 'PAY82A_DRIFT: component_key mfin.payroll.posting is already used. Nothing was changed.';
  end if;
  if exists (select 1 from admin.application_interface where application_id = 4 and module_id = 26 and parent_interface_id is null and display_order = 12 and status = true) then
    raise exception 'PAY82A_DRIFT: another Payroll page already has display_order 12. Nothing was changed.';
  end if;
  if (select count(*) from admin.role where role_code = 'MFIN_ADMIN' and status = true) <> 1 then
    raise exception 'PAY82A_DRIFT: role MFIN_ADMIN is missing, inactive or ambiguous. Nothing was changed.';
  end if;
  if (select count(*) from admin.privilege where privilege_code in ('READ', 'APPROVE', 'DELETE') and status = true) <> 3 then
    raise exception 'PAY82A_DRIFT: one of READ, APPROVE, DELETE is missing or inactive. Nothing was changed.';
  end if;
end $preflight$;

insert into admin.application_interface
  (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description,
   status, interface_type, route, component_key, is_navigable, display_order)
values
  (4, 26, null, 'MFIN_PAYROLL_POSTING', 'Post to ledger',
   'Preview, post, exclude and reverse a payroll run''s accrual journal in the general ledger (file 76). The fn_mfin_payroll_* posting functions check this interface and refuse everyone (fail closed) until this row exists.',
   true, 'PAGE', '/mfin/payroll/posting', 'mfin.payroll.posting', true, 12);

-- ===== Explicit MFIN_ADMIN grant: READ, APPROVE, DELETE =====
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r
join admin.application_interface ai on ai.interface_code = 'MFIN_PAYROLL_POSTING' and ai.status
join admin.privilege p on p.privilege_code in ('READ', 'APPROVE', 'DELETE') and p.status
where r.role_code = 'MFIN_ADMIN' and r.status
  and not exists (select 1 from admin.role_interface_privilege x where x.role_id = r.role_id and x.interface_id = ai.interface_id and x.privilege_id = p.privilege_id);

do $postcheck$
declare v_count integer;
begin
  if not exists (select 1 from admin.application_interface where interface_code = 'MFIN_PAYROLL_POSTING' and status = true and application_id = 4 and module_id = 26
                   and interface_type = 'PAGE' and route = '/mfin/payroll/posting' and component_key = 'mfin.payroll.posting' and is_navigable and parent_interface_id is null and display_order = 12) then
    raise exception 'PAY82A_POSTCHECK: the interface row is not as specified. Rolling back.';
  end if;
  select count(distinct p.privilege_code) into v_count
  from admin.role_interface_privilege rip
  join admin.role r on r.role_id = rip.role_id and r.role_code = 'MFIN_ADMIN'
  join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_PAYROLL_POSTING'
  join admin.privilege p on p.privilege_id = rip.privilege_id and p.privilege_code in ('READ', 'APPROVE', 'DELETE')
  where rip.status and rip.effect = 'ALLOW';
  if v_count <> 3 then
    raise exception 'PAY82A_POSTCHECK: MFIN_ADMIN does not hold READ, APPROVE and DELETE on MFIN_PAYROLL_POSTING (found % of 3). Rolling back.', v_count;
  end if;
  if exists (select 1 from admin.role_interface_privilege rip join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_PAYROLL_POSTING'
               join admin.role r on r.role_id = rip.role_id where r.role_code <> 'MFIN_ADMIN' and rip.status and rip.effect = 'ALLOW') then
    raise exception 'PAY82A_POSTCHECK: a role other than MFIN_ADMIN holds a grant on MFIN_PAYROLL_POSTING; this file never asked for that. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';
insert into supabase_migrations.schema_migrations (version, name) values ('20261119076500', 'payroll_posting_interface_early');
commit;
