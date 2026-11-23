-- Rollback for 20261009100000_pilot_identity_integrity_bridge.sql (AGENTS.md: every migration has its rollback under supabase/rollbacks/).
-- Removes ONLY what that bridge created, as recorded by the bridge itself in app_audit.bridge_created_20261009100000. It never removes an Auth UUID column, foreign key or index that existed
-- before the bridge (app_audit.bridge_snapshot_20261009100000) or that a LATER migration added (neither is in the created list). Drops are plain (no CASCADE): a dependent object makes
-- the drop fail and the whole rollback roll back, so run it before the later UUID-native stages depend on these objects.
-- Original nullability is restored only where the snapshot says a key WAS nullable; a key that was already NOT NULL (all three, on the pilot) is left NOT NULL.
begin;
do $r$
declare x record;
begin
  if to_regclass('app_audit.bridge_snapshot_20261009100000') is null or to_regclass('app_audit.bridge_created_20261009100000') is null then
    raise exception 'ROLLBACK PRECONDITION: the bridge snapshot/created tables are missing. Nothing was changed.';
  end if;
  -- foreign keys first, then indexes, then columns (a column cannot go while its constraint exists)
  for x in select c.schema_name, c.table_name, c.obj_name from app_audit.bridge_created_20261009100000 c
            where c.kind = 'constraint' and exists (select 1 from pg_constraint k where k.conname = c.obj_name and k.conrelid = to_regclass(c.table_name)) loop
    execute format('alter table %s drop constraint %I', x.table_name, x.obj_name);
  end loop;
  for x in select c.schema_name, c.obj_name from app_audit.bridge_created_20261009100000 c where c.kind = 'index' and to_regclass(format('%I.%I', c.schema_name, c.obj_name)) is not null loop
    execute format('drop index %I.%I', x.schema_name, x.obj_name);
  end loop;
  for x in select c.schema_name, c.table_name, c.obj_name from app_audit.bridge_created_20261009100000 c
            where c.kind = 'column' and exists (select 1 from information_schema.columns i where i.table_schema = c.schema_name and i.table_name = c.table_name and i.column_name = c.obj_name) loop
    execute format('alter table %I.%I drop column %I', x.schema_name, x.table_name, x.obj_name);
  end loop;
  for x in select s.schema_name, s.table_name from app_audit.bridge_snapshot_20261009100000 s where s.kind = 'nullable' and s.obj_name = 'YES' loop
    execute format('alter table %I.%I alter column auth_user_id drop not null', x.schema_name, x.table_name);
  end loop;
  drop table app_audit.bridge_created_20261009100000;
  drop table app_audit.bridge_snapshot_20261009100000;
end $r$;
notify pgrst, 'reload schema';
commit;
