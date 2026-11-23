-- Druthion One / MFin C14b-7c — opening items keep their true invoice and due dates; they POST on the GL date.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c14b7c_01_import_true_dates_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c14b7c_01_import_true_dates_VERIFY.sql
-- Rolled-back test: supabase/ats-adoption/mfin_c14b7c_01_import_true_dates_TEST.sql
--
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. Applies after C14b-7a and C14b-7b.
-- ⚠️ Changes four functions, each rebuilt from its live definition at a pinned md5:
--      mfin.fn_mfin_import_run_core      d22a3751951f783f201861ba5da83e3f  (production, confirmed by the C14c TEST; CRLF)
--      mfin.fn_mfin_import_stage_core    d8bec0284b4a500f8fc837847c95a13d  (C14's derived copy of it; CRLF)
--      mfin.fn_mfin_import_stage         343a003557c7573b31a8bb6f2271776f  (C14b-3)
--      mfin.fn_mfin_import_commit        d3642ebf01d58c77598d73b0e78e73a6  (C14b-3)
--    The last three are this project's own applied files, md5s computed on the production-shaped stack: VERIFY query 0
--    shows production's values first; the preflight refuses on any difference.
--
-- ============================================================================
-- WHAT (owner design, option a; the old "substitution 5")
-- ============================================================================
--   Both importers — the old fn_mfin_import_run (via its core) and C14's staged copy — wrote an opening invoice / bill
--   with invoice_date = its GL date and due_date = greatest(due, GL date): an item dated before MFin's first period was
--   re-dated to that period's first day and its due date clamped, so it aged from the wrong day. Now:
--     · invoiceDate / dueDate sent to fn_mfin_create_ar/ap_invoice are the SOURCE's own dates (the clamp is gone);
--     · the GL date travels as the posting date: the importer sets mfin.import_posting_date before each create and
--       CLEARS it right after (C14b-7a's trigger also consumes it as it reads it), so it applies to that one row only;
--       the trigger puts it on the row (only inside the import context) — the journal, the period checks and
--       ageing inclusion follow the posting date (C14b-7a), voids and credits too (C14b-7b);
--     · in a migration run (staged path only) the GL date is the run's CUT-OVER date: fn_mfin_import_stage and
--       fn_mfin_import_commit pass the run's cut-over to the staged core (mfin.import_cutover, transaction-local), which
--       posts every opening item of the run on it, in the cut-over date's period, and refuses an item dated AFTER the
--       cut-over by name. Outside a run: the invoice date, or MFin's first period start for an older item (as before).
--   The due >= invoice-date rule stays, on the true dates (the core already checks it, and the header guard). The line
--   text "Opening balance — <ref> (dated <date>)" is unchanged, so C14 / C14c duplicate detection is unchanged.
--   Substitutions (each required exactly as often as stated; result md5 asserted):
--     core and staged core: the two create-call date pairs (2), the posting date before each create (1 + 1), and its
--                           clearing before each posting call, right after the create (1 + 1);
--     staged core only:     the cut-over block, before "if v_period is null then" (1);
--     stage / commit:       set and clear mfin.import_cutover around the staged-core call (1 each).
--
-- DECISIONS (flagged)
--   D1  Only the staged path knows migration runs; the old path keeps its first-period rule. C14b-6 retires the old path.
--   D2  An opening item dated after the run's cut-over is a row error (INVALID_VALUE on invoiceDate), not a silent re-date.
--   D3  Existing opening items are not rewritten (see C14b-7a D2).
--
-- Schema: mfin. Transactional.

begin;

create or replace function pg_temp.c14b7_rewrite(p_fn regprocedure, p_md5 text, p_subs jsonb, p_label text)
returns text
language plpgsql
as $$
declare v_def text; v_src text; s jsonb; v_n int;
begin
  select prosrc into v_src from pg_proc where oid = p_fn;
  if md5(v_src) <> p_md5 then
    raise exception '% (drift): % body md5 is %, expected %. Nothing was changed.', p_label, p_fn, md5(v_src), p_md5;
  end if;
  v_def := pg_get_functiondef(p_fn);
  for s in select * from jsonb_array_elements(p_subs) loop
    v_n := (length(v_def) - length(replace(v_def, s->>'old', ''))) / length(s->>'old');
    if v_n <> (s->>'count')::int then
      raise exception '% (drift): in %, "%" occurs % time(s), expected %. Nothing was changed.', p_label, p_fn, s->>'old', v_n, s->>'count';
    end if;
    v_def := replace(v_def, s->>'old', s->>'new');
  end loop;
  execute v_def;
  select md5(prosrc) into v_src from pg_proc where oid = p_fn;
  return v_src;
end $$;

do $$
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'ar_invoice' and column_name = 'posting_date')
     or not exists (select 1 from pg_proc where oid = 'mfin.fn_mfin_void_ar_invoice(jsonb)'::regprocedure and prosrc like '%i.posting_date%') then
    raise exception 'C14b-7c preflight: C14b-7a and C14b-7b must be applied first. Nothing was changed.';
  end if;
  if exists (select 1 from pg_proc where oid = 'mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'::regprocedure and prosrc like '%mfin.import_posting_date%') then
    raise exception 'C14b-7c preflight: already applied. Nothing was changed.';
  end if;
  if to_regclass('mfin.migration_run') is null then raise exception 'C14b-7c preflight: C14b-4 (migration runs) is not applied. Nothing was changed.'; end if;
end $$;

do $$
declare v text;
begin
  v := pg_temp.c14b7_rewrite('mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'::regprocedure, 'd22a3751951f783f201861ba5da83e3f', jsonb_build_array(
    jsonb_build_object('old', '''invoiceDate'', v_gl_date, ''dueDate'', greatest(v_due, v_gl_date),', 'new', '''invoiceDate'', v_inv_date, ''dueDate'', v_due,', 'count', 2),
    jsonb_build_object('old', 'v_new := mfin.fn_mfin_create_ar_invoice(', 'new', 'perform set_config(''mfin.import_posting_date'', v_gl_date::text, true); v_new := mfin.fn_mfin_create_ar_invoice(', 'count', 1),
    jsonb_build_object('old', 'v_new := mfin.fn_mfin_create_ap_invoice(', 'new', 'perform set_config(''mfin.import_posting_date'', v_gl_date::text, true); v_new := mfin.fn_mfin_create_ap_invoice(', 'count', 1),
    jsonb_build_object('old', 'perform mfin.fn_mfin_post_document(''AR_INVOICE'', v_new);', 'new', 'perform set_config(''mfin.import_posting_date'', '''', true); perform mfin.fn_mfin_post_document(''AR_INVOICE'', v_new);', 'count', 1),
    jsonb_build_object('old', 'perform mfin.fn_mfin_post_document(''AP_INVOICE'', v_new);', 'new', 'perform set_config(''mfin.import_posting_date'', '''', true); perform mfin.fn_mfin_post_document(''AP_INVOICE'', v_new);', 'count', 1)), 'C14b-7c');
  if v <> 'ff6b3fac7fcf430f5de4d74d120b0fc1' then raise exception 'C14b-7c: mfin.fn_mfin_import_run_core came out as %, not the expected body.', v; end if;
  v := pg_temp.c14b7_rewrite('mfin.fn_mfin_import_stage_core(text,text,jsonb,boolean)'::regprocedure, 'd8bec0284b4a500f8fc837847c95a13d', jsonb_build_array(
    jsonb_build_object('old', '''invoiceDate'', v_gl_date, ''dueDate'', greatest(v_due, v_gl_date),', 'new', '''invoiceDate'', v_inv_date, ''dueDate'', v_due,', 'count', 2),
    jsonb_build_object('old', 'v_new := mfin.fn_mfin_create_ar_invoice(', 'new', 'perform set_config(''mfin.import_posting_date'', v_gl_date::text, true); v_new := mfin.fn_mfin_create_ar_invoice(', 'count', 1),
    jsonb_build_object('old', 'v_new := mfin.fn_mfin_create_ap_invoice(', 'new', 'perform set_config(''mfin.import_posting_date'', v_gl_date::text, true); v_new := mfin.fn_mfin_create_ap_invoice(', 'count', 1),
    jsonb_build_object('old', 'perform mfin.fn_mfin_post_document(''AR_INVOICE'', v_new);', 'new', 'perform set_config(''mfin.import_posting_date'', '''', true); perform mfin.fn_mfin_post_document(''AR_INVOICE'', v_new);', 'count', 1),
    jsonb_build_object('old', 'perform mfin.fn_mfin_post_document(''AP_INVOICE'', v_new);', 'new', 'perform set_config(''mfin.import_posting_date'', '''', true); perform mfin.fn_mfin_post_document(''AP_INVOICE'', v_new);', 'count', 1),
    jsonb_build_object('old', '        if v_period is null then', 'new', '        if nullif(current_setting(''mfin.import_cutover'', true), '''') is not null then v_gl_date := current_setting(''mfin.import_cutover'', true)::date; select ap.id, ap.status_code into v_period, v_period_code from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and ap.status = ''ACTIVE'' where ab.id = v_book and v_gl_date between ap.start_date and ap.end_date limit 1; if v_inv_date > v_gl_date then v_issues := v_issues || mfin.fn_mfin_import_issue(''INVALID_VALUE'', ''invoiceDate'', format(''Dated %s, after the migration run''''s cut-over date %s: an opening item must be dated on or before the cut-over.'', v_inv_date, v_gl_date)); end if; end if; if v_period is null then', 'count', 1)), 'C14b-7c');
  if v <> '31a9010ed039760cac023d60da808ab1' then raise exception 'C14b-7c: mfin.fn_mfin_import_stage_core came out as %, not the expected body.', v; end if;
  v := pg_temp.c14b7_rewrite('mfin.fn_mfin_import_stage(jsonb)'::regprocedure, '343a003557c7573b31a8bb6f2271776f', jsonb_build_array(
    jsonb_build_object('old', '    v_res := mfin.fn_mfin_import_stage_core(v_type, v_file, v_norm, true);', 'new', '    perform set_config(''mfin.import_cutover'', coalesce((select r.cutover_date::text from mfin.migration_run r where r.id = (v_params->>''migrationRunId'')::uuid), ''''), true); v_res := mfin.fn_mfin_import_stage_core(v_type, v_file, v_norm, true); perform set_config(''mfin.import_cutover'', '''', true);', 'count', 1)), 'C14b-7c');
  if v <> '65ee875b32ce988cca9b4706db96ac46' then raise exception 'C14b-7c: mfin.fn_mfin_import_stage came out as %, not the expected body.', v; end if;
  v := pg_temp.c14b7_rewrite('mfin.fn_mfin_import_commit(jsonb)'::regprocedure, 'd3642ebf01d58c77598d73b0e78e73a6', jsonb_build_array(
    jsonb_build_object('old', '    v_res := mfin.fn_mfin_import_stage_core(j.import_type, j.file_name, v_norm, false);', 'new', '    perform set_config(''mfin.import_cutover'', coalesce((select r.cutover_date::text from mfin.migration_run r where r.id = j.migration_run_id), ''''), true); v_res := mfin.fn_mfin_import_stage_core(j.import_type, j.file_name, v_norm, false); perform set_config(''mfin.import_cutover'', '''', true);', 'count', 1)), 'C14b-7c');
  if v <> '7328310900d0506e711eed5fca83665f' then raise exception 'C14b-7c: mfin.fn_mfin_import_commit came out as %, not the expected body.', v; end if;
end $$;

drop function pg_temp.c14b7_rewrite(regprocedure, text, jsonb, text);
notify pgrst, 'reload schema';

commit;
