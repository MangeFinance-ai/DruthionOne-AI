-- Rollback for mfin_c9_01_vendor_statement_PROPOSED.sql
-- The forward file adds no data and no tables: one function, one interface row, its grants.
begin;

delete from admin.role_interface_privilege rip
using admin.application_interface ai
where ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_MO_STATEMENT';

delete from admin.application_interface where interface_code = 'MFIN_MO_STATEMENT';

drop function if exists mfin.fn_mfin_vendor_statement(uuid, date, date);

do $$
begin
  if exists (select 1 from admin.application_interface where interface_code = 'MFIN_MO_STATEMENT') then
    raise exception 'Rollback incomplete: MFIN_MO_STATEMENT is still registered.';
  end if;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_vendor_statement') then
    raise exception 'Rollback incomplete: mfin.fn_mfin_vendor_statement still exists (another overload?).';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
