-- Rollback for mfin_c14c_01_old_import_open_ar_duplicates_PROPOSED.sql
--
-- Puts the old open-ar duplicate line back into mfin.fn_mfin_import_run_core (the reverse of C14c's one
-- substitution), so its body md5 is f61d6b75ba004274262b1d598fc033b8 again. The old import path then misses
-- other-case and "(dated …)" duplicates again; C14's staged path still catches them. No data is touched.
-- Roll this back BEFORE C14's rollback (and before any re-apply of C14).
begin;

do $$
declare v_md5 text;
begin
  select md5(p.prosrc) into v_md5 from pg_proc p where p.oid = 'mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'::regprocedure;
  if v_md5 is distinct from 'd22a3751951f783f201861ba5da83e3f' then
    raise exception 'C14c rollback refused: fn_mfin_import_run_core is not the C14c body (md5 %). Nothing was changed.', coalesce(v_md5, 'missing');
  end if;
  if to_regprocedure('mfin.fn_mfin_import_center_core_patch()') is null then
    raise exception 'C14c rollback refused: C14''s fn_mfin_import_center_core_patch is gone, so the line to restore cannot be read. Nothing was changed.';
  end if;
end $$;

do $$
declare v_def text; v_old text; v_new text; v_n int;
begin
  select old_text, new_text into v_old, v_new from mfin.fn_mfin_import_center_core_patch() where ord = 4;
  v_def := pg_get_functiondef('mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'::regprocedure);
  v_n := (length(v_def) - length(replace(v_def, v_new, ''))) / length(v_new);
  if v_n <> 1 then raise exception 'C14c rollback: the fixed line occurs % time(s), expected once.', v_n; end if;
  execute replace(v_def, v_new, v_old);
end $$;
revoke all on function mfin.fn_mfin_import_run_core(text, text, jsonb, boolean) from public, anon, authenticated;

do $$
begin
  if (select md5(p.prosrc) from pg_proc p where p.oid = 'mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'::regprocedure)
     is distinct from 'f61d6b75ba004274262b1d598fc033b8' then
    raise exception 'Rollback incomplete: fn_mfin_import_run_core is not the pre-C14c body.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
