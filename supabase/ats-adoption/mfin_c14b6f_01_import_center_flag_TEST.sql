-- C14b-6f — rolled-back test of the Import Center flag. Paste the whole file into the SQL Editor. NOTHING IS SAVED.
-- STEP 1, as postgres: C14b-6f must be applied (MFIN_ADM_IMPORT opens 'mfin.administration.import_center').
-- STEP 2: the staged functions the screen calls exist and are executable by authenticated. The route and the grants are
-- reported, not checked: this file changes neither (expect route /mfin/administration/import, from 20260925100000).
--   ERROR: C14b-6f TEST PASSED (rolled back, nothing saved). REPORT: {...}
--   ERROR: C14b-6f TEST FAILED: <what>
begin;

do $$
declare r record; v_missing text;
begin
  select * into r from admin.application_interface where interface_code = 'MFIN_ADM_IMPORT' and status;
  if r.component_key is distinct from 'mfin.administration.import_center' then raise exception 'C14b-6f TEST FAILED: C14b-6f is not applied (component_key is %).', r.component_key; end if;
  select string_agg(f, ', ') into v_missing
  from unnest(array['mfin.fn_mfin_import_stage(jsonb)', 'mfin.fn_mfin_import_preview(jsonb)', 'mfin.fn_mfin_import_jobs(jsonb)',
                    'mfin.fn_mfin_import_commit(jsonb)', 'mfin.fn_mfin_import_discard(jsonb)', 'mfin.fn_mfin_import_template(jsonb)',
                    'mfin.fn_mfin_import_presets(jsonb)', 'mfin.fn_mfin_import_mappings(jsonb)', 'mfin.fn_mfin_import_mapping_save(jsonb)',
                    'mfin.fn_mfin_crosswalk_list(jsonb)', 'mfin.fn_mfin_crosswalk_save(jsonb)', 'mfin.fn_mfin_crosswalk_review_queue(jsonb)',
                    'mfin.fn_mfin_migration_get(jsonb)', 'mfin.fn_mfin_migration_start(jsonb)', 'mfin.fn_mfin_migration_update(jsonb)',
                    'mfin.fn_mfin_migration_set_source_tb(jsonb)', 'mfin.fn_mfin_migration_compare(jsonb)',
                    'mfin.fn_mfin_migration_complete(jsonb)', 'mfin.fn_mfin_migration_reopen(jsonb)',
                    'mfin.fn_mfin_opening_balance_status(jsonb)']) f
  where to_regprocedure(f) is null or not has_function_privilege('authenticated', to_regprocedure(f), 'execute');
  if v_missing is not null then raise exception 'C14b-6f TEST FAILED: the screen calls functions authenticated cannot execute: %.', v_missing; end if;
  raise exception 'C14b-6f TEST PASSED (rolled back, nothing saved): MFIN_ADM_IMPORT opens mfin.administration.import_center at route %; all 20 functions the screen calls are executable by authenticated. REPORT: %',
    coalesce(r.route, '(none)'), jsonb_build_object('route', r.route, 'roleGrants', (select count(*) from admin.role_interface_privilege where interface_id = r.interface_id and status));
end $$;

rollback;
