-- ═══════════════════════════════════════════════════════════════════════════════
-- VERIFY 20260930239100 — MFIN project lifecycle status. Read-only.
-- One row per check: check | PASS/FAIL | detail
-- ═══════════════════════════════════════════════════════════════════════════════
with chk as (
  select 'L01 every project has a stage' c,
         not exists (select 1 from mfin.project where lifecycle_status_code is null) ok,
         (select count(*) from mfin.project)::text || ' project(s)' d
  union all
  select 'L02 status agrees with the stage everywhere',
         not exists (select 1 from mfin.project where status <> mfin.fn_mfin_project_status_for_stage(lifecycle_status_code)),
         coalesce((select string_agg(lifecycle_status_code || '=' || n, ', ' order by lifecycle_status_code)
                   from (select lifecycle_status_code, count(*) n from mfin.project group by 1) s), 'no projects')
  union all
  select 'L03 trigger enabled, CHECK validated',
         exists (select 1 from pg_trigger where tgname = 'trg_mfin_project_lifecycle' and tgrelid = 'mfin.project'::regclass and tgenabled = 'O')
         and exists (select 1 from pg_constraint where conname = 'project_lifecycle_status_chk' and conrelid = 'mfin.project'::regclass and convalidated), ''
  union all
  select 'L04 mapping: APPROVED / PLANNED / ACTIVE are the only usable stages',
         (select string_agg(value_code, ',' order by display_order) from mfin.fn_mfin_oob_code_value_spec()
           where list_code = 'PROJECT_STATUS' and mfin.fn_mfin_project_status_for_stage(value_code) = 'ACTIVE') = 'APPROVED,PLANNED,ACTIVE', ''
  union all
  select 'L05 trigger function is not callable by clients',
         not has_function_privilege('authenticated', 'mfin.fn_mfin_project_lifecycle()', 'EXECUTE')
         and not has_function_privilege('anon', 'mfin.fn_mfin_project_lifecycle()', 'EXECUTE'), ''
)
select c as check, case when ok then 'PASS' else 'FAIL' end as result, d as detail from chk order by c;
