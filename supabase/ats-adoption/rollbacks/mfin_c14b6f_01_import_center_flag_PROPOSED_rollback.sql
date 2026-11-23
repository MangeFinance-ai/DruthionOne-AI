-- Rollback for mfin_c14b6f_01_import_center_flag_PROPOSED.sql
-- Points MFIN_ADM_IMPORT back at the old screen ('mfin.administration.import').
-- ⚠️ REFUSES WHILE C14b-6 IS APPLIED: the old screen calls fn_mfin_import_run, which C14b-6 revokes, so it could only fail.
--    Roll C14b-6 back first.
begin;

do $$
begin
  if (select component_key from admin.application_interface where interface_code = 'MFIN_ADM_IMPORT' and status) is distinct from 'mfin.administration.import_center' then
    raise exception 'C14b-6f rollback refused: the flag is not set (not applied?). Nothing was changed.';
  end if;
  if to_regprocedure('mfin.fn_mfin_import_run(text,text,jsonb,boolean)') is not null
     and not has_function_privilege('authenticated', 'mfin.fn_mfin_import_run(text,text,jsonb,boolean)', 'execute') then
    raise exception 'C14b-6f rollback refused: C14b-6 is applied (fn_mfin_import_run is revoked), so the old screen could not work. Roll C14b-6 back first. Nothing was changed.';
  end if;
end $$;

update admin.application_interface set component_key = 'mfin.administration.import'
where interface_code = 'MFIN_ADM_IMPORT' and status and component_key = 'mfin.administration.import_center';

do $$
begin
  if (select component_key from admin.application_interface where interface_code = 'MFIN_ADM_IMPORT' and status) <> 'mfin.administration.import' then
    raise exception 'Rollback incomplete.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
