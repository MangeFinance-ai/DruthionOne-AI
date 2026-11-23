-- Rollback for mfin_c14b2_01_account_crosswalk_PROPOSED.sql
--
-- ⚠️ REFUSES WHILE ANY CROSSWALK ENTRY EXISTS (users' migration decisions), and while C14b-4 (which reads the
-- crosswalk) is applied. Nothing is changed in either case.
-- Removes exactly what C14b-2 added: the table, its three functions, the JSON helper and the two trigger functions.
begin;

do $$
declare v_n bigint;
begin
  if to_regclass('mfin.account_crosswalk') is null then raise exception 'C14b-2 rollback refused: mfin.account_crosswalk not found. Nothing was changed.'; end if;
  if to_regclass('mfin.migration_run') is not null then raise exception 'C14b-2 rollback refused: C14b-4 is applied; roll it back first. Nothing was changed.'; end if;
  execute 'select count(*) from mfin.account_crosswalk' into v_n;
  if v_n > 0 then raise exception 'C14b-2 rollback refused: mfin.account_crosswalk holds % entr(ies). Nothing was changed.', v_n; end if;
end $$;

drop function if exists mfin.fn_mfin_crosswalk_save(jsonb);
drop function if exists mfin.fn_mfin_crosswalk_list(jsonb);
drop function if exists mfin.fn_mfin_crosswalk_review_queue(jsonb);
drop function if exists mfin.fn_mfin_crosswalk_json(uuid);
drop table mfin.account_crosswalk;
drop function if exists mfin.fn_mfin_guard_account_crosswalk();
drop function if exists mfin.fn_mfin_guard_account_crosswalk_no_delete();

do $$
begin
  if to_regclass('mfin.account_crosswalk') is not null
     or exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin'
                and (p.proname like 'fn_mfin_crosswalk%' or p.proname like 'fn_mfin_guard_account_crosswalk%')) then
    raise exception 'Rollback incomplete: a C14b-2 object remains.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
