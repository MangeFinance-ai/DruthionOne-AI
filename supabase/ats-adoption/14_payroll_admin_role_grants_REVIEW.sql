-- ⛔ SUPERSEDED by 17_payroll_roles_REVIEW.sql (30 Oct 2026). DO NOT RUN THIS FILE.
-- The owner's decision: one payroll role, PAYROLL_ADMIN, plus ORG_ADMIN with full payroll access, and nobody else
-- (not MFIN_ADMIN, FINAD or HRADMIN). Kept for history only. See docs/PAYROLL-BUILD-BRIEF.md section 5.
-- REVIEW ONLY -- payroll admin interface grants.
--
-- Do not run until MFIN_MONTHLY_PAYROLL has been registered on live under
-- application MFIN / module MFIN_PAYROLL (module_id 26), and an operator has
-- reviewed every role/privilege below. This file is deliberately outside
-- supabase/migrations/ and contains no DDL, RLS, or data-table changes.
--
-- Existing WFO_MY_PAYSLIPS grants are intentionally untouched:
--   EMPLOYEE: READ + DOWNLOAD (already materialized for 19 current holders)
--   WFO_ADMIN: FULL_ACCESS
-- ORG_ADMIN is not granted the self-service employee payslip interface.
--
-- After this file is applied, synchronize existing holders for each affected
-- MFIN role by calling admin.fn_sync_role_holders(role_id) from an authenticated
-- administrator session authorized for every organization holding that role.
-- Verify the active materialized admin.user_role interface rows afterwards.
-- Never edit holder rows directly or use legacy app_user/numeric user ids.

begin;

do $preflight$
declare
  v_code text;
begin
  if not exists (
    select 1
    from admin.application_interface ai
    join admin.application a on a.application_id = ai.application_id
    join admin.application_module m on m.module_id = ai.module_id
    where ai.interface_code = 'MFIN_MONTHLY_PAYROLL'
      and a.application_code = 'MFIN'
      and m.module_code = 'MFIN_PAYROLL'
      and ai.status = true
  ) then
    raise exception 'PAYROLL_GRANT_REVIEW: active MFIN_MONTHLY_PAYROLL interface is missing from MFIN_PAYROLL. Register and verify it first.';
  end if;

  foreach v_code in array array['MFIN_ADMIN', 'FINAD', 'HRADMIN'] loop
    if not exists (select 1 from admin.role where role_code = v_code and status = true) then
      raise exception 'PAYROLL_GRANT_REVIEW: active role_code % is missing; review live role codes before applying.', v_code;
    end if;
  end loop;

  foreach v_code in array array['FULL_ACCESS', 'CREATE', 'READ', 'UPDATE', 'APPROVE', 'PUBLISH', 'DOWNLOAD'] loop
    if not exists (select 1 from admin.privilege where privilege_code = v_code and status = true) then
      raise exception 'PAYROLL_GRANT_REVIEW: active privilege_code % is missing; review live privilege codes before applying.', v_code;
    end if;
  end loop;
end
$preflight$;

with wanted(role_code, privilege_code) as (
  values
    ('MFIN_ADMIN', 'FULL_ACCESS'),
    ('FINAD', 'CREATE'),
    ('FINAD', 'READ'),
    ('FINAD', 'APPROVE'),
    ('FINAD', 'PUBLISH'),
    ('FINAD', 'DOWNLOAD'),
    ('HRADMIN', 'CREATE'),
    ('HRADMIN', 'READ'),
    ('HRADMIN', 'UPDATE')
)
insert into admin.role_interface_privilege
  (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from wanted w
join admin.role r on r.role_code = w.role_code and r.status = true
join admin.application_interface ai on ai.interface_code = 'MFIN_MONTHLY_PAYROLL' and ai.status = true
join admin.application a on a.application_id = ai.application_id and a.application_code = 'MFIN'
join admin.application_module m on m.module_id = ai.module_id and m.module_code = 'MFIN_PAYROLL'
join admin.privilege p on p.privilege_code = w.privilege_code and p.status = true
where not exists (
  select 1 from admin.role_interface_privilege existing
  where existing.role_id = r.role_id
    and existing.interface_id = ai.interface_id
    and existing.privilege_id = p.privilege_id
);

-- Review result before COMMIT. The owner may ROLLBACK instead.
select r.role_code, ai.interface_code, p.privilege_code, rip.effect, rip.status
from admin.role_interface_privilege rip
join admin.role r on r.role_id = rip.role_id
join admin.application_interface ai on ai.interface_id = rip.interface_id
join admin.privilege p on p.privilege_id = rip.privilege_id
where ai.interface_code = 'MFIN_MONTHLY_PAYROLL'
  and r.role_code in ('MFIN_ADMIN', 'FINAD', 'HRADMIN')
order by r.role_code, p.privilege_code;

commit;
