-- Rollback for 20260930310000_backfill_organization_administrator_employees.sql.
--
-- WHAT THIS REVERSES: the employee records that migration CREATED -- and only those. The log table wfo.wfo_employee_backfill_log lists exactly which
-- employees they are. For each one, the rollback removes the employee (and the job / manager history rows the insert trigger may have written) ONLY IF
-- it is still exactly as it was created:
--   * the employee row is still there, in the same organization, linked to the same Auth user; and
--   * it has not been edited since (updated_at is not later than the backfill's timestamp); and
--   * nothing references it: no personal / contact / address / skill / certification / document / compensation / project / leave / timesheet / task /
--     onboarding row, and no other employee names it as manager or predecessor (found from the foreign keys themselves, not from a list).
-- An employee that fails any of those is KEPT, reported in a NOTICE, and its log row stays (so the record of how it was derived survives and a later
-- run can finish the job). Nothing else is touched: no role, membership, login or grant was ever written by the migration, and none is removed here.
--
-- IRREVERSIBLE / NOT REVERSED -- read before relying on this file:
--   L1. EMPLOYEE NUMBERS ARE NOT REUSED. The per-organization counter (wfo.wfo_employee_number_counter) advanced when the employees were created and is not
--       wound back; a re-run gets the next number.
--   L2. AN EMPLOYEE THE ROLLBACK KEEPS STAYS. It is a real employee now; deleting it would erase work someone did. Review the NOTICE list.
--   L3. THE LOG TABLE IS DROPPED ONLY WHEN IT IS EMPTY. It is the one table that migration created; with kept employees it stays, and so does the record
--       of what was derived from what.
--
-- Safe to run when the migration was never applied: nothing exists, every step is guarded.

begin;

do $$
declare
  r        record;
  fk       record;
  v_has    boolean;
  v_dep    text;
  v_removed integer := 0;
  v_kept    integer := 0;
  v_gone    integer := 0;
begin
  if to_regclass('wfo.wfo_employee_backfill_log') is null then
    raise notice 'Rollback 20260930310000: the backfill log does not exist; nothing to remove.';
    return;
  end if;

  for r in select l.employee_id, l.organization_id, l.auth_user_id, l.backfilled_at from wfo.wfo_employee_backfill_log l order by l.backfilled_at, l.employee_id loop
    -- Already gone, or no longer this login's record: nothing to delete; forget the log row.
    if not exists (select 1 from wfo.wfo_employee e where e.employee_id = r.employee_id and e.organization_id = r.organization_id and e.auth_user_id = r.auth_user_id) then
      delete from wfo.wfo_employee_backfill_log where employee_id = r.employee_id;
      v_gone := v_gone + 1;
      continue;
    end if;

    -- Edited since it was created?
    if exists (select 1 from wfo.wfo_employee e where e.employee_id = r.employee_id and e.updated_at > r.backfilled_at) then
      raise notice 'Rollback 20260930310000: KEPT employee % (organization %): edited after the backfill.', r.employee_id, r.organization_id;
      v_kept := v_kept + 1;
      continue;
    end if;

    -- Referenced by anything? Every foreign key into wfo_employee, on the employee_id part of the key, except the two history tables the insert trigger fills.
    v_dep := null;
    for fk in
      select c.conrelid::regclass::text as tbl, a.attname::text as col
      from pg_constraint c
      cross join lateral unnest(c.conkey, c.confkey) as k(ck, fkk)
      join pg_attribute a  on a.attrelid  = c.conrelid  and a.attnum  = k.ck
      join pg_attribute fa on fa.attrelid = c.confrelid and fa.attnum = k.fkk
      where c.contype = 'f' and c.confrelid = 'wfo.wfo_employee'::regclass and fa.attname = 'employee_id'
        and not (c.conrelid::oid = any (array_remove(array[to_regclass('wfo.wfo_employee_job_history')::oid, to_regclass('wfo.wfo_employee_manager_history')::oid,
                                                            to_regclass('wfo.wfo_employee_backfill_log')::oid], null)))
    loop
      execute format('select exists (select 1 from %s where %I = $1)', fk.tbl, fk.col) into v_has using r.employee_id;
      if v_has then v_dep := coalesce(v_dep || ', ', '') || fk.tbl; end if;
    end loop;
    if v_dep is not null then
      raise notice 'Rollback 20260930310000: KEPT employee % (organization %): referenced by %.', r.employee_id, r.organization_id, v_dep;
      v_kept := v_kept + 1;
      continue;
    end if;

    -- Pristine: remove the history rows the insert trigger wrote, then the employee, then its log row.
    if to_regclass('wfo.wfo_employee_job_history') is not null then
      delete from wfo.wfo_employee_job_history where employee_id = r.employee_id;
    end if;
    if to_regclass('wfo.wfo_employee_manager_history') is not null then
      delete from wfo.wfo_employee_manager_history where employee_id = r.employee_id;
    end if;
    delete from wfo.wfo_employee where employee_id = r.employee_id and organization_id = r.organization_id and auth_user_id = r.auth_user_id;
    delete from wfo.wfo_employee_backfill_log where employee_id = r.employee_id;
    v_removed := v_removed + 1;
  end loop;

  raise notice 'Rollback 20260930310000: removed % pristine employee(s); kept % (see notices above); % log row(s) had no matching employee.', v_removed, v_kept, v_gone;
end $$;

drop function if exists wfo.fn_backfill_organization_administrators(boolean);

do $$
begin
  if to_regclass('wfo.wfo_employee_backfill_log') is null then
    return;
  end if;
  if (select count(*) from wfo.wfo_employee_backfill_log) = 0 then
    drop table wfo.wfo_employee_backfill_log;
  else
    raise notice 'Rollback 20260930310000: wfo.wfo_employee_backfill_log is kept: it still records the employees that were kept.';
  end if;
end $$;

do $$
begin
  if to_regprocedure('wfo.fn_backfill_organization_administrators(boolean)') is not null then
    raise exception 'Post-condition failed: the backfill function survived the rollback.';
  end if;
end $$;

commit;
