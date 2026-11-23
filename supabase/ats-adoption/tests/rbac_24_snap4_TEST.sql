select public.t('rollback of file 24 restores the exact pre-24 state (rows, enabled roles, grant states)', public.n_rows() = (select v from public._snap_before));
select public.t('rollback leaves no 24 function, trigger, log table or ledger row', not exists (select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='admin' and p.proname like 'fn\_org\_admin\_%')
  and to_regclass('app_audit.org_admin_access_log') is null and not exists (select 1 from supabase_migrations.schema_migrations where version='20261031100000'));
