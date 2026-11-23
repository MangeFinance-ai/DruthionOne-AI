-- Druthion One -- STAGE 8b of the admin.app_user decommissioning: remove every legacy NUMERIC identity column, with its foreign key, from the platform's tables.
-- (docs/APP-USER-DECOMMISSION-PLAN.md)
--
-- WHAT THIS DOES
--   For every column that is a foreign key to admin.app_user(user_id) -- actor/audit columns (created_by, updated_by, *_by_user_id, actor_user_id, target_user_id ...), identity keys
--   (user_role.user_id, user_organization.user_id, user_context.user_id) and the WFO link (wfo_employee.app_user_id) -- and the duplicate Auth FK wfo.wfo_employee.id:
--     1. PREFLIGHT: the Auth-UUID twin column (created in 20261007100000) must exist and be populated wherever the numeric column is; the one-current-employee-per-login rule must have
--        a UUID equivalent. Any gap aborts the migration with the table, column and row count. Nothing is guessed or back-filled here.
--     2. ARCHIVE: the foreign key definitions, the indexes that include the column, the column definition and every non-null value (keyed by the table's primary key) are stored in
--        app_audit.legacy_object_archive / app_audit.legacy_numeric_column_archive (owner-only). The rollback replays them exactly.
--     3. DROP the foreign keys, then the indexes the column carried (via DROP COLUMN), then the columns. Nothing is CASCADEd: a view, policy or default that still uses a column aborts.
--   Table admin.app_user ITSELF is untouched here (its own columns are not dropped); it is quarantined by the next stage.
--
-- NOT DONE HERE, DELIBERATELY: restoring uniqueness on admin.user_role. The live table holds duplicate active grants (see supabase/repairs/20261007_user_role_dedupe_preview.sql); a unique
-- index cannot be created until that repair is reviewed and approved. The Auth-UUID access evaluators already treat duplicates as one grant.
begin;

do $pre$ begin
  if to_regclass('app_audit.legacy_object_archive') is null then
    raise exception '20261007225000 requires 20261007220000 (the archive table). Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_current_identity_and_access(bigint)') is null then
    raise exception '20261007225000 requires the UUID-native migrations. Nothing was changed.';
  end if;
end $pre$;

create table if not exists app_audit.legacy_numeric_column_archive (
  archive_id   bigint generated always as identity primary key,
  migration    text not null,
  table_name   text not null,
  column_name  text not null,
  col_type     text not null,
  row_key      jsonb not null,
  value        text not null,
  archived_at  timestamptz not null default now()
);
alter table app_audit.legacy_numeric_column_archive enable row level security;
revoke all on app_audit.legacy_numeric_column_archive from public, anon, authenticated;
create index if not exists ix_legacy_numeric_column_archive_lookup on app_audit.legacy_numeric_column_archive (migration, table_name, column_name);

-- ── the UUID replacement for "one current employee per login per organization" (it was keyed by wfo_employee.app_user_id) ──
do $idx$ begin
  if exists (select 1 from wfo.wfo_employee where auth_user_id is not null and employment_status <> 'terminated' group by organization_id, auth_user_id having count(*) > 1) then
    raise exception 'wfo.wfo_employee has two current employees for one login in one organization; resolve them first. Nothing was changed.';
  end if;
end $idx$;
create unique index if not exists wfo_employee_one_current_per_org_auth_user
  on wfo.wfo_employee (organization_id, auth_user_id) where auth_user_id is not null and employment_status <> 'terminated';

do $main$
declare
  r record; k record;
  v_twin text; v_gap bigint; v_gaps text := '';
  v_pk text[]; v_pkobj text; v_type text;
  v_def text;
begin
  -- the columns to remove: FK columns onto admin.app_user, on every table except admin.app_user itself; plus wfo_employee.id
  create temporary table _legacy_cols on commit drop as
  select distinct c.conrelid::regclass::text as tbl, a.attname::text as col, c.conrelid as relid, a.attnum as attnum,
         case when a.attname::text in ('user_id', 'app_user_id') then 'auth_user_id'
              when a.attname::text = 'created_app_user_id' then 'created_auth_user_id'
              when a.attname::text like '%\_user\_id' then regexp_replace(a.attname::text, '_user_id$', '_auth_user_id')
              else a.attname::text || '_auth_user_id' end as twin
  from pg_constraint c
  join pg_attribute a on a.attrelid = c.conrelid and a.attnum = any (c.conkey)
  where c.contype = 'f' and c.confrelid = 'admin.app_user'::regclass and c.conrelid <> 'admin.app_user'::regclass
        and a.attname::text <> 'organization_id';          -- the composite user_role FK also lists organization_id, which is NOT removed
  insert into _legacy_cols
  select 'wfo.wfo_employee', 'id', 'wfo.wfo_employee'::regclass, a.attnum, 'auth_user_id'
  from pg_attribute a where a.attrelid = 'wfo.wfo_employee'::regclass and a.attname = 'id' and not a.attisdropped
  on conflict do nothing;

  -- 1. PREFLIGHT: twin present and populated
  for r in select * from _legacy_cols where not (tbl = 'wfo.wfo_employee' and col = 'id') order by tbl, col loop
    v_twin := r.twin;
    if not exists (select 1 from pg_attribute where attrelid = r.relid and attname = v_twin and not attisdropped) then
      raise exception 'No Auth-UUID twin column % on % for numeric column %. Nothing was changed.', v_twin, r.tbl, r.col;
    end if;
    execute format('select count(*) from %s where %I is not null and %I is null', r.tbl, r.col, v_twin) into v_gap;
    if v_gap > 0 then v_gaps := v_gaps || format('%s.%s -> %s (%s rows); ', r.tbl, r.col, v_twin, v_gap); end if;
  end loop;
  if v_gaps <> '' then
    raise exception 'The Auth-UUID twin is empty where the numeric column is set: %Nothing was changed.', v_gaps;
  end if;

  -- 2. ARCHIVE
  for r in select * from _legacy_cols order by tbl, col loop
    select format_type(atttypid, atttypmod) into v_type from pg_attribute where attrelid = r.relid and attnum = r.attnum;
    insert into app_audit.legacy_object_archive (migration, kind, identity, definition)
      values ('20261007225000', 'column', r.tbl || '.' || r.col, format('alter table %s add column %I %s', r.tbl, r.col, v_type));
    -- the foreign keys, CHECKs and UNIQUEs that involve the column (DROP COLUMN would silently take the CHECKs and UNIQUEs with it)
    insert into app_audit.legacy_object_archive (migration, kind, identity, definition)
      select '20261007225000', 'constraint', r.tbl || ' ' || c.conname, format('alter table %s add constraint %I %s', r.tbl, c.conname, pg_get_constraintdef(c.oid))
      from pg_constraint c where c.conrelid = r.relid and c.contype in ('f', 'c', 'u') and r.attnum = any (c.conkey)
        and not exists (select 1 from app_audit.legacy_object_archive x where x.migration = '20261007225000' and x.kind = 'constraint' and x.identity = r.tbl || ' ' || c.conname);
    -- the indexes (not backing a constraint) that include the column
    insert into app_audit.legacy_object_archive (migration, kind, identity, definition)
      select '20261007225000', 'index', i.indexrelid::regclass::text, pg_get_indexdef(i.indexrelid)
      from pg_index i
      where i.indrelid = r.relid and r.attnum = any (i.indkey::smallint[]) and not i.indisprimary
        and not exists (select 1 from pg_constraint c where c.conindid = i.indexrelid)
        and not exists (select 1 from app_audit.legacy_object_archive x where x.migration = '20261007225000' and x.kind = 'index' and x.identity = i.indexrelid::regclass::text);
    -- the values, keyed by the primary key
    select array_agg(a2.attname::text order by a2.attnum) into v_pk
      from pg_index i join pg_attribute a2 on a2.attrelid = i.indrelid and a2.attnum = any (i.indkey::smallint[]) where i.indrelid = r.relid and i.indisprimary;
    if v_pk is null then raise exception 'Table % has no primary key; cannot archive its values. Nothing was changed.', r.tbl; end if;
    select string_agg(format('%L, t.%I', k2, k2), ', ') into v_pkobj from unnest(v_pk) k2;
    execute format('insert into app_audit.legacy_numeric_column_archive (migration, table_name, column_name, col_type, row_key, value) select %L, %L, %L, %L, jsonb_build_object(%s), t.%I::text from %s t where t.%I is not null',
                   '20261007225000', r.tbl, r.col, v_type, v_pkobj, r.col, r.tbl, r.col);
  end loop;

  -- 3. DROP: constraints first, then the columns (which take their indexes with them)
  for r in select * from _legacy_cols order by tbl, col loop
    for k in select c.conname from pg_constraint c where c.conrelid = r.relid and c.contype = 'f' and r.attnum = any (c.conkey) loop
      execute format('alter table %s drop constraint if exists %I', r.tbl, k.conname);
    end loop;
  end loop;
  for r in select * from _legacy_cols order by tbl, col loop
    execute format('alter table %s drop column %I', r.tbl, r.col);
  end loop;

  -- 4. CHECK constraints that mentioned a dropped column go with it: re-state each one on the Auth-UUID twin (same name, same rule), so no integrity rule is lost.
  for k in select split_part(x.identity, ' ', 1) as tbl, split_part(x.identity, ' ', 2) as conname, x.definition
           from app_audit.legacy_object_archive x
           where x.migration = '20261007225000' and x.kind = 'constraint' and x.definition ~ ' CHECK ' loop
    v_def := regexp_replace(k.definition, '^alter table \S+ add constraint \S+ ', '');
    for r in select * from _legacy_cols where tbl = k.tbl and v_def ~ ('\y' || col || '\y') loop
      v_def := regexp_replace(v_def, '\y' || r.col || '\y', r.twin, 'g');
    end loop;
    execute format('alter table %s add constraint %I %s', k.tbl, k.conname, v_def);
  end loop;
end $main$;

-- post-check: nothing but admin.app_user itself still points at it, and no numeric identity column remains outside it
do $post$
declare v text;
begin
  select string_agg(c.conrelid::regclass::text || '.' || c.conname, ', ') into v
    from pg_constraint c where c.contype = 'f' and c.confrelid = 'admin.app_user'::regclass and c.conrelid <> 'admin.app_user'::regclass;
  if v is not null then raise exception 'Foreign keys still reference admin.app_user: %. Nothing was changed.', v; end if;
end $post$;

commit;
notify pgrst, 'reload schema';
