-- Rollback for mfin_c16_2_01_org_today_PROPOSED.sql: restores the five functions byte for byte (each md5-checked back to
-- its pre-C16-2 body) and drops mfin.fn_mfin_org_today. Changes no data.
begin;

create or replace function pg_temp.c16_2_rewrite(p_fn regprocedure, p_md5 text, p_subs jsonb, p_label text)
returns text
language plpgsql
as $$
declare v_def text; v_src text; s jsonb; v_n int;
begin
  select prosrc into v_src from pg_proc where oid = p_fn;
  if md5(v_src) <> p_md5 then
    raise exception '% (drift): % body md5 is %, expected %. Nothing was changed.', p_label, p_fn, md5(v_src), p_md5;
  end if;
  v_def := pg_get_functiondef(p_fn);
  for s in select * from jsonb_array_elements(p_subs) loop
    v_n := (length(v_def) - length(replace(v_def, s->>'old', ''))) / length(s->>'old');
    if v_n <> (s->>'count')::int then
      raise exception '% (drift): in %, "%" occurs % time(s), expected %. Nothing was changed.', p_label, p_fn, s->>'old', v_n, s->>'count';
    end if;
    v_def := replace(v_def, s->>'old', s->>'new');
  end loop;
  execute v_def;
  select md5(prosrc) into v_src from pg_proc where oid = p_fn;
  return v_src;
end $$;

do $$
declare v text;
begin
  if to_regprocedure('mfin.fn_mfin_org_today(bigint)') is null then
    raise exception 'C16-2 rollback refused: C16-2 does not look applied. Nothing was changed.';
  end if;
  v := pg_temp.c16_2_rewrite('mfin.fn_mfin_run_report(text,jsonb)'::regprocedure, '8701a512b87cda0a27ff06916c97ddf5', jsonb_build_array(
    jsonb_build_object('old', 'mfin.fn_mfin_org_today(v_org)', 'new', 'current_date', 'count', 2)), 'C16-2 rollback');
  if v <> 'c06d4622b0335be9f7fabf8a2393c756' then raise exception 'C16-2 rollback: fn_mfin_run_report came back as %.', v; end if;
  v := pg_temp.c16_2_rewrite('mfin.fn_mfin_report_export(text,jsonb)'::regprocedure, '31aadb83a554b656d28efeeedd12d62e', jsonb_build_array(
    jsonb_build_object('old', 'mfin.fn_mfin_org_today(v_org)', 'new', 'current_date', 'count', 2)), 'C16-2 rollback');
  if v <> '16535e06754b05f1258e4afc143f72ba' then raise exception 'C16-2 rollback: fn_mfin_report_export came back as %.', v; end if;
  v := pg_temp.c16_2_rewrite('mfin.fn_mfin_import_center_job_params(text,jsonb,bigint)'::regprocedure, '47686c19af3fd2bf95418631254737f2', jsonb_build_array(
    jsonb_build_object('old', 'if v_date > mfin.fn_mfin_org_today(p_org) then', 'new', 'if v_date > current_date then', 'count', 1)), 'C16-2 rollback');
  if v <> 'ae74fbfdf44fb74e97e11127ea1aa1af' then raise exception 'C16-2 rollback: fn_mfin_import_center_job_params came back as %.', v; end if;
  v := pg_temp.c16_2_rewrite('mfin.fn_mfin_migration_start(jsonb)'::regprocedure, 'acbb4b7c289316cf48cefadcce63b54c', jsonb_build_array(
    jsonb_build_object('old', 'if v_date > mfin.fn_mfin_org_today(v_org) then', 'new', 'if v_date > current_date then', 'count', 1)), 'C16-2 rollback');
  if v <> 'ff8e0c7c7268dc36b2901c61ce469222' then raise exception 'C16-2 rollback: fn_mfin_migration_start came back as %.', v; end if;
  v := pg_temp.c16_2_rewrite('mfin.fn_mfin_migration_update(jsonb)'::regprocedure, 'd45c133db57def08749a8442fbabc2cc', jsonb_build_array(
    jsonb_build_object('old', 'if v_date > mfin.fn_mfin_org_today(v_org) then', 'new', 'if v_date > current_date then', 'count', 1)), 'C16-2 rollback');
  if v <> '74a6c77634b8e16f1858e3b1911662fd' then raise exception 'C16-2 rollback: fn_mfin_migration_update came back as %.', v; end if;
end $$;

do $$
begin
  if exists (select 1 from pg_proc p where p.pronamespace = 'mfin'::regnamespace and p.prosrc like '%fn_mfin_org_today%') then
    raise exception 'C16-2 rollback refused: another function still calls fn_mfin_org_today. Nothing was changed.';
  end if;
end $$;

drop function mfin.fn_mfin_org_today(bigint);
drop function pg_temp.c16_2_rewrite(regprocedure, text, jsonb, text);
notify pgrst, 'reload schema';

commit;
