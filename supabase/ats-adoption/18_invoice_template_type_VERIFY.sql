-- Read-only.
select column_name, data_type, column_default, is_nullable from information_schema.columns
 where table_schema = 'mfin' and table_name = 'invoice_template' and column_name = 'template_type';
select template_type, layout_code, count(*) from mfin.invoice_template group by 1, 2 order by 1, 2;   -- all INVOICE / CLASSIC today
select conname, pg_get_constraintdef(oid) from pg_constraint where conrelid = 'mfin.invoice_template'::regclass and conname like 'invoice_template_%check';
select indexdef from pg_indexes where schemaname = 'mfin' and tablename = 'invoice_template' and indexname = 'ux_invoice_template_default';
select p.proname,
       position('template_type = ''INVOICE''' in pg_get_functiondef(p.oid)) > 0 as patched
from pg_proc p where p.pronamespace = 'mfin'::regnamespace
  and p.proname in ('fn_mfin_build_ar_invoice_render_model', 'fn_mfin_save_recurring_invoice_schedule', 'fn_mfin_rip_generate') order by 1;
-- Expect patched = true for the first two, false for fn_mfin_rip_generate (unchanged by design).
