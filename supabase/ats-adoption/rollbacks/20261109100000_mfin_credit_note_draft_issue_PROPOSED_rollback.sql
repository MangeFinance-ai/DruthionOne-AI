-- Rollback of 20261109100000. Restores posting at commit, settlement counting every non-void credit note, and the old void.
-- ⚠️ Any credit note still DRAFT when this runs stays DRAFT and unposted (the trigger only fires on new rows): issue or void
--    those first (see the VERIFY count), or post them with mfin.fn_mfin_post_credit_note('AR_CREDIT_NOTE'|'AP_CREDIT_NOTE', id).
begin;
drop function if exists mfin.fn_mfin_issue_credit_note(jsonb);
do $rb$
declare v_def text; v_fn text;
begin
  foreach v_fn in array array['mfin.fn_mfin_recompute_ar_invoice_settlement(uuid)', 'mfin.fn_mfin_recompute_ap_invoice_settlement(uuid)'] loop
    v_def := pg_get_functiondef(v_fn::regprocedure);
    execute replace(v_def, 'cn.status = ''ACTIVE'' and cn.status_code = ''POSTED'' /* CREDIT_NOTE_ISSUE 20261109100000: drafts do not settle */',
                    'cn.status = ''ACTIVE'' and cn.status_code <> ''VOID''');
  end loop;
  v_def := pg_get_functiondef('mfin.fn_mfin_void_credit_note(jsonb)'::regprocedure);
  execute replace(v_def, 'null; /* CREDIT_NOTE_ISSUE 20261109100000: a DRAFT is voided without posting it (was: perform mfin.fn_mfin_post_credit_note(v_kind || ''_CREDIT_NOTE'', v_id);) */',
                  'perform mfin.fn_mfin_post_credit_note(v_kind || ''_CREDIT_NOTE'', v_id);');
end $rb$;
create constraint trigger trg_mfin_post_ar_credit_note after insert on mfin.ar_credit_note
  deferrable initially deferred for each row execute function mfin.fn_mfin_post_credit_note_on_commit('AR_CREDIT_NOTE');
create constraint trigger trg_mfin_post_ap_credit_note after insert on mfin.ap_credit_note
  deferrable initially deferred for each row execute function mfin.fn_mfin_post_credit_note_on_commit('AP_CREDIT_NOTE');
notify pgrst, 'reload schema';
commit;
