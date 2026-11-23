-- READ-ONLY. Run BEFORE C16-1 / C16-2 / C16-3. One row per function they change or depend on, with the md5 each file is pinned to.
-- Every row must say match = true; a false row means production differs from the repository — send the result, and the
-- file is re-pinned to production's body (never applied against a body it was not built from).
select x.used_by, x.fn, md5(p.prosrc) as production_md5, x.pinned_md5, md5(p.prosrc) = x.pinned_md5 as match,
       position(E'\r' in p.prosrc) > 0 as crlf
from (values
  ('C16-1 (runs after it)', 'mfin.fn_mfin_guard_posting_date()',                         'f989761d19982f2ad60268737af90307'),
  ('C16-2 (rebuilt)',       'mfin.fn_mfin_run_report(text,jsonb)',                       'c06d4622b0335be9f7fabf8a2393c756'),
  ('C16-2 (rebuilt)',       'mfin.fn_mfin_report_export(text,jsonb)',                    '16535e06754b05f1258e4afc143f72ba'),
  ('C16-2 (rebuilt)',       'mfin.fn_mfin_import_center_job_params(text,jsonb,bigint)',  'ae74fbfdf44fb74e97e11127ea1aa1af'),
  ('C16-2 (rebuilt)',       'mfin.fn_mfin_migration_start(jsonb)',                       'ff8e0c7c7268dc36b2901c61ce469222'),
  ('C16-2 (rebuilt)',       'mfin.fn_mfin_migration_update(jsonb)',                      '74a6c77634b8e16f1858e3b1911662fd'),
  ('C16-3 (rebuilt)',       'mfin.fn_mfin_guard_migration_lock()',                       '41cfc02e2fe07ece7fc9042b192b430f')
) as x(used_by, fn, pinned_md5)
left join pg_proc p on p.oid = to_regprocedure(x.fn)
order by 1, 2;
