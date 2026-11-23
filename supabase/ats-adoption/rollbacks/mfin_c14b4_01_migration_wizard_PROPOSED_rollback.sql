-- Rollback for mfin_c14b4_01_migration_wizard_PROPOSED.sql
--
-- ⚠️ REFUSES WHILE ANY MIGRATION RUN EXISTS (its history, source trial balance and the imports linked to it), and while
-- C14b-5 is applied. Nothing is changed in either case.
-- Restores C14b-3's fn_mfin_import_center_job_params byte for byte (copied from mfin_c14b3_01; md5 240ce503… checked),
-- and removes what C14b-4 added: the two tables, the run foreign key on import_stage_job, and its functions.
begin;

do $$
declare v_n bigint;
begin
  if to_regclass('mfin.migration_run') is null then raise exception 'C14b-4 rollback refused: C14b-4 does not look applied. Nothing was changed.'; end if;
  if to_regprocedure('mfin.fn_mfin_migration_complete(jsonb)') is not null then raise exception 'C14b-4 rollback refused: C14b-5 is applied; roll it back first. Nothing was changed.'; end if;
  execute 'select count(*) from mfin.migration_run' into v_n;
  if v_n > 0 then raise exception 'C14b-4 rollback refused: % migration run(s) exist. Nothing was changed.', v_n; end if;
end $$;

create or replace function mfin.fn_mfin_import_center_job_params(p_type text, p_payload jsonb, p_org bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_origin text; v_date date; v_book uuid;
begin
  v_origin := upper(coalesce(nullif(btrim(coalesce(p_payload->>'origin', '')), ''), 'IMPORT_CENTER'));
  if v_origin not in ('IMPORT_CENTER', 'GETTING_STARTED') then
    raise exception 'origin must be IMPORT_CENTER or GETTING_STARTED.' using errcode = 'invalid_parameter_value';
  end if;
  if nullif(p_payload->>'migrationRunId', '') is not null then
    raise exception 'Migration runs are not available yet (C14b-4).' using errcode = 'invalid_parameter_value';
  end if;
  if p_type <> 'opening-tb' then
    if nullif(p_payload->>'asOfDate', '') is not null or nullif(p_payload->>'bookCode', '') is not null then
      raise exception 'asOfDate and bookCode apply to opening-tb only; % rows pick their book themselves.', p_type using errcode = 'invalid_parameter_value';
    end if;
    return jsonb_build_object('origin', v_origin);
  end if;
  v_date := nullif(p_payload->>'asOfDate', '')::date;
  if v_date is null then
    raise exception 'Give the cut-over date (asOfDate): the day the balances are as of.' using errcode = 'null_value_not_allowed';
  end if;
  if v_date > current_date then raise exception 'The cut-over date cannot be in the future.' using errcode = 'invalid_parameter_value'; end if;
  v_book := mfin.fn_mfin_resolve_book(p_org, p_payload->>'bookCode');
  if v_book is null then raise exception 'This organization has no accounting book. Run MFIN setup first.' using errcode = 'P0002'; end if;
  return jsonb_build_object('origin', v_origin, 'asOfDate', v_date, 'bookId', v_book);
end;
$function$;

alter table mfin.import_stage_job drop constraint fk_mfin_import_stage_job_migration_run;
drop index if exists mfin.idx_mfin_import_stage_job_run;
drop function if exists mfin.fn_mfin_migration_start(jsonb);
drop function if exists mfin.fn_mfin_migration_update(jsonb);
drop function if exists mfin.fn_mfin_migration_set_source_tb(jsonb);
drop function if exists mfin.fn_mfin_migration_get(jsonb);
drop function if exists mfin.fn_mfin_migration_compare(jsonb);
drop function if exists mfin.fn_mfin_migration_compare_core(uuid);
drop function if exists mfin.fn_mfin_migration_run_for(uuid, bigint, boolean);
drop function if exists mfin.fn_mfin_migration_run_json(uuid);
drop function if exists mfin.fn_mfin_migration_amount(jsonb, text);
drop table mfin.migration_source_tb_line;
drop table mfin.migration_run;
drop function if exists mfin.fn_mfin_guard_migration_no_delete();

do $$
begin
  if (select md5(prosrc) from pg_proc where oid = 'mfin.fn_mfin_import_center_job_params(text,jsonb,bigint)'::regprocedure) <> '240ce503bc13c1f6c699f03143255d14' then
    raise exception 'Rollback incomplete: fn_mfin_import_center_job_params is not C14b-3''s body.';
  end if;
  if to_regclass('mfin.migration_run') is not null or exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname like 'fn_mfin_migration%') then
    raise exception 'Rollback incomplete: a C14b-4 object remains.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
