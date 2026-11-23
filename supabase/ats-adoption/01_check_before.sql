-- Read-only. Run in the Supabase SQL Editor before applying 01_ats_hardening_PROPOSED.sql.
-- Changes nothing: one SELECT, so the SQL Editor shows the whole result.
--
-- One row per fn_ats_* function:
--   *_can_execute       execute privilege for authenticated, anon and PUBLIC
--                       (has_function_privilege counts grants inherited through PUBLIC);
--   cascade_md5         md5 of admin.fn_delete_organization_cascade. File 01 expects
--                       9a1a335ae1418aa19b7a46400bea0235 and refuses to run otherwise;
--   newest_ledger_*     newest migration ledger entry. File 01 records 20261005120000,
--                       which must be later.

select f.sig as function_signature,
       has_function_privilege('authenticated', f.sig, 'EXECUTE') as authenticated_can_execute,
       has_function_privilege('anon', f.sig, 'EXECUTE')          as anon_can_execute,
       has_function_privilege('public', f.sig, 'EXECUTE')        as public_can_execute,
       c.cascade_md5,
       c.cascade_md5 = '9a1a335ae1418aa19b7a46400bea0235'         as cascade_matches_expected,
       l.version as newest_ledger_version,
       l.name    as newest_ledger_name
from unnest(array[
       'wfo.fn_ats_stamp_updated_at()',
       'wfo.fn_ats_validate_record()',
       'wfo.fn_ats_enforce_organization()',
       'wfo.fn_ats_record_stage_change()',
       'wfo.fn_ats_guard_immutable_fields()',
       'wfo.fn_ats_decide_offer(uuid,text,text)']) as f(sig)
cross join (select md5(pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure)) as cascade_md5) c
cross join (select version, name from supabase_migrations.schema_migrations order by version desc limit 1) l
order by f.sig;
