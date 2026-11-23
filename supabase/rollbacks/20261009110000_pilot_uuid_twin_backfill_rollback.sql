-- Rollback for 20261009110000_pilot_uuid_twin_backfill.sql. Nulls ONLY the twins that backfill filled (recorded in app_audit.twin_backfill_20261009110000), and only where the twin STILL holds the value it wrote
-- (a later edit is never overwritten). Legacy numeric columns are never touched. Normal triggers apply: no session_replication_role / trigger / FK / RLS bypass.
begin;
do $r$
declare c record; v_pk text; v_n bigint; v_total bigint := 0;
begin
  if to_regclass('app_audit.twin_backfill_20261009110000') is null then raise exception 'ROLLBACK PRECONDITION: tracking table missing. Nothing was changed.'; end if;
  for c in select distinct table_name t, legacy_col l, twin_col tw from app_audit.twin_backfill_20261009110000 loop
    select string_agg(format('%L, x.%I', a.attname, a.attname), ', ' order by a.attnum) into v_pk
      from pg_index i join pg_attribute a on a.attrelid = i.indrelid and a.attnum = any (i.indkey) where i.indrelid = c.t::regclass and i.indisprimary;
    execute format('update %s x set %I = null from app_audit.twin_backfill_20261009110000 b where b.table_name = %L and b.twin_col = %L and jsonb_build_object(%s) = b.row_pk and x.%I = b.twin_value', c.t, c.tw, c.t, c.tw, v_pk, c.tw);
    get diagnostics v_n = row_count; v_total := v_total + v_n;
  end loop;
  raise notice 'backfill rollback: % twin value(s) nulled.', v_total;
  drop table app_audit.twin_backfill_20261009110000;
end $r$;
notify pgrst, 'reload schema';
commit;
