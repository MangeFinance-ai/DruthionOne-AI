-- Rollback for 20261007225000_legacy_numeric_columns_cleanup.sql: re-adds every dropped numeric column, restores its values from the archive, re-creates the indexes and foreign keys,
-- and removes the UUID replacement index. Requires the archive rows and admin.app_user (run the quarantine rollback first).
begin;

do $pre$ begin
  if not exists (select 1 from app_audit.legacy_object_archive where migration = '20261007225000' and kind = 'column') then
    raise exception 'No archive rows for 20261007225000: nothing to restore. Nothing was changed.';
  end if;
  if to_regclass('admin.app_user') is null then
    raise exception 'admin.app_user is not present (quarantined or dropped); roll back the later stages first. Nothing was changed.';
  end if;
end $pre$;

-- Restoring archived values must not fire the audit / protection triggers (they would re-stamp updated_at or refuse system rows): this is a restore of what was there, not a new change.
set local session_replication_role = replica;

do $restore$
declare r record;
begin
  -- 1. columns
  for r in select * from app_audit.legacy_object_archive where migration = '20261007225000' and kind = 'column' order by archive_id loop
    execute r.definition;
  end loop;
  -- 2. values, matched on the archived primary key
  for r in select distinct table_name, column_name, col_type from app_audit.legacy_numeric_column_archive where migration = '20261007225000' loop
    execute format($q$
      update %1$s t set %2$I = a.value::%3$s
      from app_audit.legacy_numeric_column_archive a
      where a.migration = '20261007225000' and a.table_name = %4$L and a.column_name = %5$L
        and not exists (select 1 from jsonb_each_text(a.row_key) k where (to_jsonb(t) ->> k.key) is distinct from k.value)
    $q$, r.table_name, r.column_name, r.col_type, r.table_name, r.column_name);
  end loop;
  -- 3. indexes, then foreign keys
  for r in select * from app_audit.legacy_object_archive where migration = '20261007225000' and kind = 'index' order by archive_id loop
    execute r.definition;
  end loop;
  for r in select * from app_audit.legacy_object_archive where migration = '20261007225000' and kind = 'constraint' order by archive_id loop
    execute format('alter table %s drop constraint if exists %I', split_part(r.identity, ' ', 1), split_part(r.identity, ' ', 2));   -- a CHECK re-stated on the twin by the forward migration
    execute r.definition;
  end loop;
  drop index if exists wfo.wfo_employee_one_current_per_org_auth_user;
  delete from app_audit.legacy_object_archive where migration = '20261007225000';
  delete from app_audit.legacy_numeric_column_archive where migration = '20261007225000';
end $restore$;

do $tidy$ begin
  if not exists (select 1 from app_audit.legacy_numeric_column_archive) then drop table app_audit.legacy_numeric_column_archive; end if;
end $tidy$;

commit;
notify pgrst, 'reload schema';
