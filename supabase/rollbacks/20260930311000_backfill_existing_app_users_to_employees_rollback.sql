-- Rollback for 20260930311000. Removes only pristine employee rows created by this migration.
-- Edited or referenced employees are preserved together with their audit row.

begin;

do $$
declare
  r record;
  fk record;
  v_has boolean;
  v_dependency text;
begin
  if to_regclass('wfo.wfo_employee_backfill_log') is null then return; end if;

  for r in
    select employee_id, organization_id, auth_user_id, backfilled_at
    from wfo.wfo_employee_backfill_log
    where migration = '20260930311000'
    order by backfilled_at, employee_id
  loop
    if not exists (
      select 1 from wfo.wfo_employee e
      where e.employee_id = r.employee_id and e.organization_id = r.organization_id
        and e.auth_user_id is not distinct from r.auth_user_id
    ) then
      delete from wfo.wfo_employee_backfill_log where employee_id = r.employee_id;
      continue;
    end if;
    if exists (select 1 from wfo.wfo_employee e where e.employee_id = r.employee_id and e.updated_at > r.backfilled_at) then
      raise notice 'Rollback 20260930311000: kept edited employee %.', r.employee_id;
      continue;
    end if;

    v_dependency := null;
    for fk in
      select c.conrelid::regclass::text as tbl, a.attname::text as col
      from pg_constraint c
      cross join lateral unnest(c.conkey, c.confkey) as k(ck, fkk)
      join pg_attribute a on a.attrelid = c.conrelid and a.attnum = k.ck
      join pg_attribute fa on fa.attrelid = c.confrelid and fa.attnum = k.fkk
      where c.contype = 'f'
        and c.confrelid = 'wfo.wfo_employee'::regclass
        and fa.attname = 'employee_id'
        and not (c.conrelid::oid = any (array_remove(array[
          to_regclass('wfo.wfo_employee_job_history')::oid,
          to_regclass('wfo.wfo_employee_manager_history')::oid,
          to_regclass('wfo.wfo_employee_backfill_log')::oid
        ], null)))
    loop
      execute format('select exists (select 1 from %s where %I = $1)', fk.tbl, fk.col) into v_has using r.employee_id;
      if v_has then v_dependency := coalesce(v_dependency || ', ', '') || fk.tbl; end if;
    end loop;
    if v_dependency is not null then
      raise notice 'Rollback 20260930311000: kept referenced employee % (%).', r.employee_id, v_dependency;
      continue;
    end if;

    delete from wfo.wfo_employee_job_history where employee_id = r.employee_id;
    delete from wfo.wfo_employee_manager_history where employee_id = r.employee_id;
    delete from wfo.wfo_employee
    where employee_id = r.employee_id and organization_id = r.organization_id
      and auth_user_id is not distinct from r.auth_user_id;
    delete from wfo.wfo_employee_backfill_log where employee_id = r.employee_id;
  end loop;
end $$;

drop function if exists wfo.fn_backfill_existing_app_users(boolean);

do $$
begin
  if exists (select 1 from wfo.wfo_employee_backfill_log where auth_user_id is null) then
    raise notice 'Rollback 20260930311000: retained the additive legacy_app_user_id/audit shape because a preserved no-login employee still depends on it.';
  else
    drop index if exists wfo.wfo_employee_backfill_log_org_legacy_key;
    alter table wfo.wfo_employee_backfill_log drop column if exists legacy_app_user_id;
    alter table wfo.wfo_employee_backfill_log alter column auth_user_id set not null;
  end if;
end $$;

commit;
