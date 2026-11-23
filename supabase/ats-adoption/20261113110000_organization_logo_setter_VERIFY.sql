-- VERIFY for 20261113110000_organization_logo_setter. Read only. Every column should be true; logos_set counts organizations with a logo.
select
  exists (select 1 from supabase_migrations.schema_migrations where version = '20261113110000')                       as ledger_row,
  (select prosecdef from pg_proc where oid = 'admin.fn_set_organization_logo(bigint,text)'::regprocedure)          as security_definer,
  has_function_privilege('authenticated', 'admin.fn_set_organization_logo(bigint,text)', 'execute')                 as authenticated_exec,
  not has_function_privilege('anon', 'admin.fn_set_organization_logo(bigint,text)', 'execute')                      as no_anon_exec,
  (select count(*) from admin.organization where logo_path is not null)                                              as logos_set;
