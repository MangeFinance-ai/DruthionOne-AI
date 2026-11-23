-- Rollback for mfin_c13_01_reports_PROPOSED.sql
-- Drops the two C13 functions. fn_mfin_run_report was never changed. REPORT_EXPORTED audit
-- events already written stay (the audit trail is insert-only).
-- If the SQL Editor offers "Run and enable RLS", choose "Run without RLS".
begin;

drop function if exists mfin.fn_mfin_report_export(text, jsonb);
drop function if exists mfin.fn_mfin_bank_recon_report(jsonb);

do $$
begin
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin'
             and p.proname in ('fn_mfin_bank_recon_report', 'fn_mfin_report_export')) then
    raise exception 'Rollback incomplete: a C13 function remains.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
