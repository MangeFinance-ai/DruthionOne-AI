-- Rollback for mfin_c14b7c_01_import_true_dates_PROPOSED.sql
-- Restores the four functions byte for byte (each md5-checked back to its pre-C14b-7c body). Changes no data: opening
-- items already imported keep their true dates and posting dates. Roll this back BEFORE C14b-7b and C14b-7a.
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
  if not exists (select 1 from pg_proc where oid = 'mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'::regprocedure and prosrc like '%mfin.import_posting_date%') then
    raise exception 'C14b-7c rollback refused: C14b-7c does not look applied. Nothing was changed.';
  end if;
end $$;

do $$
declare v text;
begin
  v := pg_temp.c14b7_rewrite('mfin.fn_mfin_import_commit(jsonb)'::regprocedure, '7328310900d0506e711eed5fca83665f', jsonb_build_array(
    jsonb_build_object('old', '    perform set_config(''mfin.import_cutover'', coalesce((select r.cutover_date::text from mfin.migration_run r where r.id = j.migration_run_id), ''''), true); v_res := mfin.fn_mfin_import_stage_core(j.import_type, j.file_name, v_norm, false); perform set_config(''mfin.import_cutover'', '''', true);', 'new', '    v_res := mfin.fn_mfin_import_stage_core(j.import_type, j.file_name, v_norm, false);', 'count', 1)), 'C14b-7c rollback');
  if v <> 'd3642ebf01d58c77598d73b0e78e73a6' then raise exception 'C14b-7c rollback: mfin.fn_mfin_import_commit came out as %, not the expected body.', v; end if;
  v := pg_temp.c14b7_rewrite('mfin.fn_mfin_import_stage(jsonb)'::regprocedure, '65ee875b32ce988cca9b4706db96ac46', jsonb_build_array(
    jsonb_build_object('old', '    perform set_config(''mfin.import_cutover'', coalesce((select r.cutover_date::text from mfin.migration_run r where r.id = (v_params->>''migrationRunId'')::uuid), ''''), true); v_res := mfin.fn_mfin_import_stage_core(v_type, v_file, v_norm, true); perform set_config(''mfin.import_cutover'', '''', true);', 'new', '    v_res := mfin.fn_mfin_import_stage_core(v_type, v_file, v_norm, true);', 'count', 1)), 'C14b-7c rollback');
  if v <> '343a003557c7573b31a8bb6f2271776f' then raise exception 'C14b-7c rollback: mfin.fn_mfin_import_stage came out as %, not the expected body.', v; end if;
  v := pg_temp.c14b7_rewrite('mfin.fn_mfin_import_stage_core(text,text,jsonb,boolean)'::regprocedure, '31a9010ed039760cac023d60da808ab1', jsonb_build_array(
    jsonb_build_object('old', '        if nullif(current_setting(''mfin.import_cutover'', true), '''') is not null then v_gl_date := current_setting(''mfin.import_cutover'', true)::date; select ap.id, ap.status_code into v_period, v_period_code from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and ap.status = ''ACTIVE'' where ab.id = v_book and v_gl_date between ap.start_date and ap.end_date limit 1; if v_inv_date > v_gl_date then v_issues := v_issues || mfin.fn_mfin_import_issue(''INVALID_VALUE'', ''invoiceDate'', format(''Dated %s, after the migration run''''s cut-over date %s: an opening item must be dated on or before the cut-over.'', v_inv_date, v_gl_date)); end if; end if; if v_period is null then', 'new', '        if v_period is null then', 'count', 1),
    jsonb_build_object('old', 'perform set_config(''mfin.import_posting_date'', '''', true); perform mfin.fn_mfin_post_document(''AP_INVOICE'', v_new);', 'new', 'perform mfin.fn_mfin_post_document(''AP_INVOICE'', v_new);', 'count', 1),
    jsonb_build_object('old', 'perform set_config(''mfin.import_posting_date'', '''', true); perform mfin.fn_mfin_post_document(''AR_INVOICE'', v_new);', 'new', 'perform mfin.fn_mfin_post_document(''AR_INVOICE'', v_new);', 'count', 1),
    jsonb_build_object('old', 'perform set_config(''mfin.import_posting_date'', v_gl_date::text, true); v_new := mfin.fn_mfin_create_ap_invoice(', 'new', 'v_new := mfin.fn_mfin_create_ap_invoice(', 'count', 1),
    jsonb_build_object('old', 'perform set_config(''mfin.import_posting_date'', v_gl_date::text, true); v_new := mfin.fn_mfin_create_ar_invoice(', 'new', 'v_new := mfin.fn_mfin_create_ar_invoice(', 'count', 1),
    jsonb_build_object('old', '''invoiceDate'', v_inv_date, ''dueDate'', v_due,', 'new', '''invoiceDate'', v_gl_date, ''dueDate'', greatest(v_due, v_gl_date),', 'count', 2)), 'C14b-7c rollback');
  if v <> 'd8bec0284b4a500f8fc837847c95a13d' then raise exception 'C14b-7c rollback: mfin.fn_mfin_import_stage_core came out as %, not the expected body.', v; end if;
  v := pg_temp.c14b7_rewrite('mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'::regprocedure, 'ff6b3fac7fcf430f5de4d74d120b0fc1', jsonb_build_array(
    jsonb_build_object('old', 'perform set_config(''mfin.import_posting_date'', '''', true); perform mfin.fn_mfin_post_document(''AP_INVOICE'', v_new);', 'new', 'perform mfin.fn_mfin_post_document(''AP_INVOICE'', v_new);', 'count', 1),
    jsonb_build_object('old', 'perform set_config(''mfin.import_posting_date'', '''', true); perform mfin.fn_mfin_post_document(''AR_INVOICE'', v_new);', 'new', 'perform mfin.fn_mfin_post_document(''AR_INVOICE'', v_new);', 'count', 1),
    jsonb_build_object('old', 'perform set_config(''mfin.import_posting_date'', v_gl_date::text, true); v_new := mfin.fn_mfin_create_ap_invoice(', 'new', 'v_new := mfin.fn_mfin_create_ap_invoice(', 'count', 1),
    jsonb_build_object('old', 'perform set_config(''mfin.import_posting_date'', v_gl_date::text, true); v_new := mfin.fn_mfin_create_ar_invoice(', 'new', 'v_new := mfin.fn_mfin_create_ar_invoice(', 'count', 1),
    jsonb_build_object('old', '''invoiceDate'', v_inv_date, ''dueDate'', v_due,', 'new', '''invoiceDate'', v_gl_date, ''dueDate'', greatest(v_due, v_gl_date),', 'count', 2)), 'C14b-7c rollback');
  if v <> 'd22a3751951f783f201861ba5da83e3f' then raise exception 'C14b-7c rollback: mfin.fn_mfin_import_run_core came out as %, not the expected body.', v; end if;
end $$;

drop function pg_temp.c14b7_rewrite(regprocedure, text, jsonb, text);
notify pgrst, 'reload schema';

commit;
