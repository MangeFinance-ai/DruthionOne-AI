-- WFO timesheets / 00 -- PREREQUISITE: the missing APPROVE privilege code. Approved 2026-10-01. NOT APPLIED.
-- Live audit: admin.privilege holds only CREATE, READ, UPDATE, DELETE, FULL_ACCESS. There is no APPROVE, so every function
-- that asks for 'APPROVE' (live WFO-012: fn_publish_process_template, fn_review_employee_document, fn_complete_lifecycle_task;
-- and the timesheet review in 01) can never authorize anyone.
-- This inserts ONLY that vocabulary row. It grants it to no role and does not touch admin.fn_effective_interface_privileges, so
-- FULL_ACCESS still expands to CREATE/READ/UPDATE/DELETE only: approval stays an explicit, separate grant.
-- Idempotent: a second run changes nothing. Stops (changing nothing) if the vocabulary has drifted.
-- 01_wfo_project_timesheet.sql refuses to run until this row exists.
begin;
do $$
declare v_row admin.privilege;
begin
  if (select count(*) from admin.privilege where privilege_code in ('CREATE','READ','UPDATE','DELETE','FULL_ACCESS')) <> 5 then
    raise exception 'Privilege vocabulary drift: CREATE/READ/UPDATE/DELETE/FULL_ACCESS are not all present. Nothing changed.';
  end if;
  if exists (select 1 from admin.privilege where upper(btrim(privilege_code)) = 'APPROVE' and privilege_code <> 'APPROVE') then
    raise exception 'Privilege vocabulary drift: an APPROVE-like code exists with different spelling or spacing. Nothing changed.';
  end if;
  select * into v_row from admin.privilege where privilege_code = 'APPROVE';
  if found then
    if v_row.status is distinct from true then
      raise exception 'Privilege APPROVE exists (privilege_id %) but is inactive. Nothing changed.', v_row.privilege_id;
    end if;
    raise notice 'APPROVE already present (privilege_id %). Nothing changed.', v_row.privilege_id;
    return;
  end if;
  insert into admin.privilege (privilege_code, privilege_name, privilege_description)
  values ('APPROVE', 'Approve', 'Grants the ability to approve or reject submitted records for the interface.');
end $$;
commit;
