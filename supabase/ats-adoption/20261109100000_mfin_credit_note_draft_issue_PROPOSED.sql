-- 20261109100000 — MFIN credit notes stay DRAFT until someone ISSUES them. PROPOSED, NOT APPLIED.
--
-- Owner decision (2026-11-09): a new credit note (customer credit note or vendor credit) is saved as Draft and does NOT
-- touch the ledger. It is posted when a person issues it (the "Issue" action). No duplicate ledger entries.
--
-- TODAY (migration 20260930233000): the create functions insert status_code 'DRAFT', but the deferred constraint triggers
-- trg_mfin_post_ar_credit_note / trg_mfin_post_ap_credit_note call fn_mfin_post_credit_note at COMMIT, so every credit note
-- is POSTED the moment it is saved. The invoice's settlement also counts every non-void credit note, Draft included.
--
-- THIS FILE:
--   1. drops the two on-commit posting triggers (fn_mfin_post_credit_note itself is kept and reused);
--   2. invoice settlement (fn_mfin_recompute_ar/ap_invoice_settlement) counts POSTED credit notes only, so a Draft does not
--      reduce what the customer owes / what is owed to the vendor (the subledger keeps agreeing with the ledger);
--   3. voiding a Draft just marks it VOID — no journal is posted and reversed (today a void of an unposted note posts it
--      first and then reverses it);
--   4. adds mfin.fn_mfin_issue_credit_note(p_payload jsonb) — {kind: 'AR'|'AP', creditNoteId}. It re-checks the
--      organization, the forced-password-change guard and the UPDATE privilege on MFIN_MI_INVOICE / MFIN_MO_INVOICE (the
--      same privilege void uses), re-checks the invoice still has that much outstanding, then posts through
--      fn_mfin_post_credit_note — which already returns the existing journal if one exists, so issuing twice cannot post
--      twice — and recomputes the invoice.
-- The three patched functions are changed by anchored text replacement on their LIVE bodies (pg_get_functiondef), each anchor
-- required exactly once; nothing else in them changes. Credit notes already POSTED stay as they are.
-- Rollback: rollbacks/20261109100000_..._rollback.sql. Verify: 20261109100000_..._VERIFY.sql. Test: tests/mfin_credit_note_draft_issue_pglite.mjs

begin;

do $pre$
declare v_def text; v_drafts int;
begin
  foreach v_def in array array['mfin.fn_mfin_recompute_ar_invoice_settlement(uuid)', 'mfin.fn_mfin_recompute_ap_invoice_settlement(uuid)',
                               'mfin.fn_mfin_void_credit_note(jsonb)', 'mfin.fn_mfin_post_credit_note(text,uuid)'] loop
    if to_regprocedure(v_def) is null then raise exception 'CREDIT_NOTE_ISSUE_DRIFT: % is missing. Nothing was changed.', v_def; end if;
  end loop;
  if to_regprocedure('mfin.fn_mfin_issue_credit_note(jsonb)') is not null then
    raise exception 'CREDIT_NOTE_ISSUE_ALREADY_APPLIED: mfin.fn_mfin_issue_credit_note exists. Nothing was changed.';
  end if;
  v_def := pg_get_functiondef('mfin.fn_mfin_recompute_ar_invoice_settlement(uuid)'::regprocedure);
  if (length(v_def) - length(replace(v_def, 'cn.status = ''ACTIVE'' and cn.status_code <> ''VOID''', ''))) / length('cn.status = ''ACTIVE'' and cn.status_code <> ''VOID''') <> 1 then
    raise exception 'CREDIT_NOTE_ISSUE_DRIFT: AR settlement no longer counts credit notes as expected. Nothing was changed.';
  end if;
  v_def := pg_get_functiondef('mfin.fn_mfin_recompute_ap_invoice_settlement(uuid)'::regprocedure);
  if (length(v_def) - length(replace(v_def, 'cn.status = ''ACTIVE'' and cn.status_code <> ''VOID''', ''))) / length('cn.status = ''ACTIVE'' and cn.status_code <> ''VOID''') <> 1 then
    raise exception 'CREDIT_NOTE_ISSUE_DRIFT: AP settlement no longer counts credit notes as expected. Nothing was changed.';
  end if;
  v_def := pg_get_functiondef('mfin.fn_mfin_void_credit_note(jsonb)'::regprocedure);
  if position('perform mfin.fn_mfin_post_credit_note(v_kind || ''_CREDIT_NOTE'', v_id);' in v_def) = 0 then
    raise exception 'CREDIT_NOTE_ISSUE_DRIFT: the void function no longer posts an unposted note first. Nothing was changed.';
  end if;
  select count(*) into v_drafts from (
    select 1 from mfin.ar_credit_note where status = 'ACTIVE' and status_code = 'DRAFT'
    union all select 1 from mfin.ap_credit_note where status = 'ACTIVE' and status_code = 'DRAFT') d;
  raise notice 'Credit notes currently DRAFT (expected 0, every one was auto-posted): %. They will now wait to be issued.', v_drafts;
end $pre$;

-- 1. no posting at commit
drop trigger if exists trg_mfin_post_ar_credit_note on mfin.ar_credit_note;
drop trigger if exists trg_mfin_post_ap_credit_note on mfin.ap_credit_note;

-- 2 and 3. patch the live bodies
do $patch$
declare v_def text; v_fn text;
begin
  foreach v_fn in array array['mfin.fn_mfin_recompute_ar_invoice_settlement(uuid)', 'mfin.fn_mfin_recompute_ap_invoice_settlement(uuid)'] loop
    v_def := pg_get_functiondef(v_fn::regprocedure);
    execute replace(v_def, 'cn.status = ''ACTIVE'' and cn.status_code <> ''VOID''',
                    'cn.status = ''ACTIVE'' and cn.status_code = ''POSTED'' /* CREDIT_NOTE_ISSUE 20261109100000: drafts do not settle */');
  end loop;
  v_def := pg_get_functiondef('mfin.fn_mfin_void_credit_note(jsonb)'::regprocedure);
  execute replace(v_def, 'perform mfin.fn_mfin_post_credit_note(v_kind || ''_CREDIT_NOTE'', v_id);',
                  'null; /* CREDIT_NOTE_ISSUE 20261109100000: a DRAFT is voided without posting it (was: perform mfin.fn_mfin_post_credit_note(v_kind || ''_CREDIT_NOTE'', v_id);) */');
end $patch$;

-- 4. Issue
create function mfin.fn_mfin_issue_credit_note(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_kind text; v_id uuid; v_org bigint; h record; v_out numeric; v_je uuid; v_inv_number text;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['kind','creditNoteId'], 'The issue request');
  v_kind := upper(coalesce(p_payload->>'kind', ''));
  if v_kind not in ('AR','AP') then raise exception 'kind must be AR or AP.' using errcode = 'invalid_parameter_value'; end if;
  if auth.uid() is null then raise exception 'Not authenticated.' using errcode = '28000'; end if;
  if admin.fn_session_must_change_password() is true then raise exception 'Password change required.' using errcode = '42501'; end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.' using errcode = '42501'; end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array[case when v_kind = 'AR' then 'MFIN_MI_INVOICE' else 'MFIN_MO_INVOICE' end], 'UPDATE') then
    raise exception 'You do not have permission to issue credit notes in this organization.' using errcode = '42501';
  end if;
  v_id := nullif(p_payload->>'creditNoteId', '')::uuid;

  if v_kind = 'AR' then
    select cn.id, cn.organization_id, cn.status, cn.status_code, cn.credit_note_number, cn.total_txn_amount, cn.ar_invoice_id inv
      into h from mfin.ar_credit_note cn where cn.id = v_id for update;
  else
    select cn.id, cn.organization_id, cn.status, cn.status_code, cn.credit_note_number, cn.total_txn_amount, cn.ap_invoice_id inv
      into h from mfin.ap_credit_note cn where cn.id = v_id for update;
  end if;
  if h.id is null or h.organization_id <> v_org then
    raise exception 'That credit note does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if h.status <> 'ACTIVE' or h.status_code = 'VOID' then raise exception 'Credit note % is void; it cannot be issued.', h.credit_note_number using errcode = 'invalid_parameter_value'; end if;
  if h.status_code = 'POSTED' then raise exception 'Credit note % is already issued.', h.credit_note_number using errcode = 'invalid_parameter_value'; end if;

  -- The invoice must still have this much outstanding NOW (payments or other credits may have landed since the draft).
  if v_kind = 'AR' then
    select i.total_txn_amount - i.paid_txn_amount - i.credited_txn_amount, i.invoice_number into v_out, v_inv_number
      from mfin.ar_invoice i where i.id = h.inv for update;
  else
    select i.total_txn_amount - i.paid_txn_amount - i.credited_txn_amount, i.internal_document_number into v_out, v_inv_number
      from mfin.ap_invoice i where i.id = h.inv for update;
  end if;
  if h.total_txn_amount > v_out then
    raise exception 'Credit note % (%) is more than % still has outstanding (%). Void it or create a smaller one.',
      h.credit_note_number, h.total_txn_amount, v_inv_number, v_out using errcode = 'invalid_parameter_value';
  end if;

  v_je := mfin.fn_mfin_post_credit_note(v_kind || '_CREDIT_NOTE', v_id);   -- returns the existing journal if already posted
  if v_je is null then raise exception 'Credit note % has nothing to post.', h.credit_note_number using errcode = 'invalid_parameter_value'; end if;
  if v_kind = 'AR' then perform mfin.fn_mfin_recompute_ar_invoice_settlement(h.inv);
  else perform mfin.fn_mfin_recompute_ap_invoice_settlement(h.inv); end if;
  return jsonb_build_object('creditNoteId', v_id, 'statusCode', 'POSTED', 'journalEntryId', v_je);
end $$;
revoke all on function mfin.fn_mfin_issue_credit_note(jsonb) from public, anon;
grant execute on function mfin.fn_mfin_issue_credit_note(jsonb) to authenticated;

do $post$
begin
  if exists (select 1 from pg_trigger where tgname in ('trg_mfin_post_ar_credit_note', 'trg_mfin_post_ap_credit_note')) then
    raise exception 'CREDIT_NOTE_ISSUE_POSTCHECK: an on-commit posting trigger is still there. Rolled back.';
  end if;
  if pg_get_functiondef('mfin.fn_mfin_recompute_ar_invoice_settlement(uuid)'::regprocedure) not like '%CREDIT_NOTE_ISSUE 20261109100000%'
     or pg_get_functiondef('mfin.fn_mfin_recompute_ap_invoice_settlement(uuid)'::regprocedure) not like '%CREDIT_NOTE_ISSUE 20261109100000%'
     or pg_get_functiondef('mfin.fn_mfin_void_credit_note(jsonb)'::regprocedure) not like '%CREDIT_NOTE_ISSUE 20261109100000%' then
    raise exception 'CREDIT_NOTE_ISSUE_POSTCHECK: a patched function is missing its marker. Rolled back.';
  end if;
  if has_function_privilege('anon', 'mfin.fn_mfin_issue_credit_note(jsonb)', 'EXECUTE')
     or not has_function_privilege('authenticated', 'mfin.fn_mfin_issue_credit_note(jsonb)', 'EXECUTE') then
    raise exception 'CREDIT_NOTE_ISSUE_POSTCHECK: execute grants are wrong. Rolled back.';
  end if;
end $post$;

notify pgrst, 'reload schema';
commit;
