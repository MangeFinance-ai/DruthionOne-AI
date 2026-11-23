-- Rollback for mfin_c2b_01_role_application_mfin_APPLIED.sql (C2b, applied to production by hand).
--
-- Removes the admin.role_application rows that authorize ACCOUNTANT, CONTROLLER, OWNER and AUDITOR
-- for the MFIN application. All four are C2b's: C2b exists because C2 never created any (its own
-- header), and C2b inserted only rows that were missing.
--
-- ⚠️ REFUSES WHILE ANY USER HOLDS ONE OF THE FOUR ROLES. admin.fn_validate_user_role_assignment
-- rejects an active admin.user_role row whose role is not authorized for its application, so
-- removing these rows under live assignments would leave assignments that can no longer be saved
-- or re-activated. Any admin.user_role row (active or not) for the four roles stops this file;
-- remove or reassign those first, deliberately.
--
-- Not touched: the roles themselves, their organization enablement and their
-- role_interface_privilege grants (C2's, and later files' such as C4, C9 and C10).
begin;

do $$
declare v_app bigint; v_assigned bigint;
begin
  select application_id into v_app from admin.application where application_code = 'MFIN';
  if v_app is null then raise exception 'C2b rollback refused: MFIN application not found. Nothing was changed.'; end if;

  select count(*) into v_assigned
  from admin.user_role ur join admin.role r on r.role_id = ur.role_id
  where r.role_code::text in ('ACCOUNTANT', 'CONTROLLER', 'OWNER', 'AUDITOR');
  if v_assigned > 0 then
    raise exception 'C2b rollback refused: % admin.user_role row(s) use ACCOUNTANT, CONTROLLER, OWNER or AUDITOR. Nothing was changed.', v_assigned;
  end if;
end $$;

delete from admin.role_application ra
using admin.role r, admin.application a
where ra.role_id = r.role_id and ra.application_id = a.application_id
  and a.application_code = 'MFIN'
  and r.role_code::text in ('ACCOUNTANT', 'CONTROLLER', 'OWNER', 'AUDITOR');

do $$
begin
  if exists (select 1 from admin.role_application ra
             join admin.role r on r.role_id = ra.role_id
             join admin.application a on a.application_id = ra.application_id and a.application_code = 'MFIN'
             where r.role_code::text in ('ACCOUNTANT', 'CONTROLLER', 'OWNER', 'AUDITOR')) then
    raise exception 'Rollback incomplete: a C2b role_application row remains.';
  end if;
  raise notice 'C2b rolled back: ACCOUNTANT, CONTROLLER, OWNER and AUDITOR are no longer authorized for MFIN.';
end $$;

commit;
