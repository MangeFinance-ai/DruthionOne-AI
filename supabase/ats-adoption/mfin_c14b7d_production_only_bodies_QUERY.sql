-- READ-ONLY. The four functions C14b-7a's VERIFY listed that no repository file defines (see mfin_c14b7d_invoice_date_REVIEW.md):
-- their signature, md5(prosrc), whether the body is stored with CRLF, and the full definition, so they can be reviewed and,
-- if one must read posting_date, rebuilt from that exact md5. Matches any schema, in case one is not in mfin.
-- Run in the Supabase SQL Editor. Expect 4 rows (more if a name is overloaded).
select n.nspname as schema_name, p.oid::regprocedure as fn, md5(p.prosrc) as md5, position(E'\r' in p.prosrc) > 0 as crlf,
       p.prosecdef as security_definer, pg_get_functiondef(p.oid) as definition
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname not in ('pg_catalog', 'information_schema')
  and p.proname in ('fn_mfin_build_ar_invoice_render_model', 'fn_mfin_rip_generate',
                    'fn_mfin_update_recurring_invoice_proposal', 'fn_mfin_post_recurring_invoice_proposal',
                    'build_ar_invoice_render_model', 'rip_generate', 'update_recurring_invoice_proposal', 'post_recurring_invoice_proposal')
order by 2;
