-- Druthion One / MFin — C12b: approval line marking fix, RECONCILED statements, disposition cleanup.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c12b_01_approval_line_marking_PROPOSED_rollback.sql
--
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. It writes no journal.
--
-- ============================================================================
-- THE DEFECT (found by the owner's rolled-back recon test, approving as a CONTROLLER)
-- ============================================================================
-- C12's fn_mfin_bank_recon_approve set bank_statement_line.status = 'MATCHED' and nothing else.
-- The live table carries (not in the repo):
--   bank_statement_line_match_ck: (status = 'MATCHED' and exactly one of matched_payment_id,
--     matched_receipt_id, matched_journal_entry_id) or (status <> 'MATCHED' and none of them)
-- so every approval with a confirmed match failed with 23514. The constraint is NOT changed.
--
-- ============================================================================
-- THE FIX
-- ============================================================================
-- Approval now calls mfin.fn_mfin_bank_recon_mark_statement (internal), which, for each line of
-- the reconciliation's statement with a CONFIRMED match on a GL line, sets status = 'MATCHED' and
-- exactly one document column, from the GL line's journal through the same source relationships
-- mfin.v_bank_gl_line uses:
--   journal source_document_type 'AR_RECEIPT' (with a source id) -> matched_receipt_id = source_document_id
--   'AP_PAYMENT' (with a source id)                              -> matched_payment_id = source_document_id
--   anything else                                                -> matched_journal_entry_id = journal_entry_id
-- and the other two to NULL, so the constraint holds.
--   - A line CONFIRMED against a PRE-START item (C12) has no receipt, payment or journal to name,
--     so it cannot be MATCHED under that constraint: it stays as it is (normally UNMATCHED). The
--     reconciliation's CONFIRMED match is the record. Reported as linesMatchedToPrestart.
--   - A line documented by an EXCEPTION stays UNMATCHED (the owner's preference, agreed): the
--     reconciliation's exception record is the authority. IGNORED is the statement screen's own
--     state and is never set by the reconciliation.
-- Every other path was checked: line status is set ONLY here. Unmatch, exceptions, pre-start
-- items, submit and reject change reconciliation/match rows only, and C12 freezes match rows from
-- SUBMIT on, so nothing can unmatch a line after approval has marked it. Nothing clears a line's
-- status, so the "none of them unless MATCHED" half of the constraint is never at risk.
--
-- RECONCILED: the statement row gets status = 'RECONCILED' when EVERY line of the statement has a
-- CONFIRMED match or an EXCEPTION in this reconciliation; otherwise it is left as it is. A line of
-- this statement that is only cleared in a later reconciliation (carried forward) leaves the
-- statement un-RECONCILED: by then it is locked by this approval. Preflight refuses if a status
-- check on mfin.bank_statement would reject 'RECONCILED'.
--
-- Disposition cleanup: NSF_RETURN and ERROR_BANK removed (they duplicated NSF_REVERSAL and
-- ERROR_AT_SOURCE); the set is TIMING, ADJUSTMENT_JOURNAL, NSF_REVERSAL, UNIDENTIFIED, DUPLICATE,
-- ERROR_AT_SOURCE, BANK_CHARGE, INTEREST. Preflight refuses if any row already uses a removed value.
--
-- Changed bodies (fingerprint-pinned; the rollback restores both exactly):
--   fn_mfin_bank_recon_approve        C12 1c2ed7d6ed158a8464f385be1a99dc7e -> C12b 3cb9ac62391812ca51d31cfc46dc43e1
--   fn_mfin_bank_recon_set_exception  C12 f0eed6a760e59d2cc88ee4b4e61cc194 -> C12b 1f0cb29c5595bfd2541bf646b14321cf
--
-- Closing check (PART 5) PROVES the approval marking on live data without calling anything that
-- reads auth.uid(): inside a subtransaction that is always rolled back it builds a DRAFT
-- reconciliation of a real fixture statement (C8z, else C8), confirms each line against its
-- same-date same-amount bank-GL line (or documents it with an exception), runs the very helper
-- approval runs, and checks every MATCHED line names exactly the right document, the live
-- bank_statement_line_match_ck held, and the statement became RECONCILED.
--
-- Schema: mfin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_bad text; v_def text;
begin
  select string_agg(x.f || ' (' || coalesce(x.got, 'missing') || ')', ', ') into v_bad
  from (select f, want, (select md5(p.prosrc) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = f) as got
        from (values ('fn_mfin_bank_recon_approve', '1c2ed7d6ed158a8464f385be1a99dc7e'),
                     ('fn_mfin_bank_recon_set_exception', 'f0eed6a760e59d2cc88ee4b4e61cc194')) as w(f, want)) x
  where x.got is distinct from x.want;
  if v_bad is not null then raise exception 'C12b preflight (drift): not the C12 bodies: %. Nothing was changed.', v_bad; end if;

  select pg_get_constraintdef(c.oid) into v_def from pg_constraint c
  where c.conrelid = 'mfin.bank_reconciliation_match'::regclass and c.conname = 'bank_reconciliation_match_disposition_check';
  if v_def is distinct from 'CHECK ((disposition = ANY (ARRAY[''TIMING''::text, ''ADJUSTMENT_JOURNAL''::text, ''NSF_REVERSAL''::text, ''UNIDENTIFIED''::text, ''DUPLICATE''::text, ''ERROR_AT_SOURCE''::text, ''BANK_CHARGE''::text, ''INTEREST''::text, ''NSF_RETURN''::text, ''ERROR_BANK''::text])))' then
    raise exception 'C12b preflight (drift): bank_reconciliation_match_disposition_check is %. Nothing was changed.', coalesce(v_def, 'missing');
  end if;
  if exists (select 1 from mfin.bank_reconciliation_match where disposition in ('NSF_RETURN', 'ERROR_BANK')) then
    raise exception 'C12b preflight: exceptions already use NSF_RETURN or ERROR_BANK; re-document them (NSF_REVERSAL / ERROR_AT_SOURCE) first. Nothing was changed.';
  end if;

  select string_agg(c, ', ') into v_bad
  from unnest(array['matched_payment_id', 'matched_receipt_id', 'matched_journal_entry_id', 'updated_by', 'status']) c
  where not exists (select 1 from information_schema.columns ic where ic.table_schema = 'mfin' and ic.table_name = 'bank_statement_line' and ic.column_name = c);
  if v_bad is not null then raise exception 'C12b preflight (schema drift): bank_statement_line lacks %. Nothing was changed.', v_bad; end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'bank_statement' and column_name = 'updated_by') then
    raise exception 'C12b preflight (schema drift): bank_statement.updated_by not found. Nothing was changed.';
  end if;
  if exists (select 1 from pg_constraint c where c.conrelid = 'mfin.bank_statement'::regclass and c.contype = 'c'
             and pg_get_constraintdef(c.oid) ilike '%status%' and pg_get_constraintdef(c.oid) not ilike '%RECONCILED%') then
    raise exception 'C12b preflight: a check constraint on bank_statement.status does not allow RECONCILED: %. Nothing was changed.',
      (select string_agg(pg_get_constraintdef(c.oid), '; ') from pg_constraint c where c.conrelid = 'mfin.bank_statement'::regclass
       and c.contype = 'c' and pg_get_constraintdef(c.oid) ilike '%status%');
  end if;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_bank_recon_mark_statement') then
    raise exception 'C12b preflight: already applied. Nothing was changed.';
  end if;

  perform set_config('c12b.journal_baseline',
    (select count(*) from mfin.journal_entry)::text || '/' || (select count(*) from mfin.journal_entry_line)::text, true);
end $$;

-- ============================================================================
-- PART 2 — The marking helper (internal; approval is its only caller).
-- ============================================================================
create or replace function mfin.fn_mfin_bank_recon_mark_statement(p_reconciliation_id uuid, p_actor uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_r mfin.bank_reconciliation;
  v_lines int := 0;
  v_prestart int := 0;
  v_open int := 0;
  v_reconciled boolean := false;
begin
  select * into v_r from mfin.bank_reconciliation where id = p_reconciliation_id;
  if v_r.id is null then raise exception 'Unknown reconciliation.' using errcode = 'foreign_key_violation'; end if;

  -- MATCHED + exactly one document, from the GL line's journal source (v_bank_gl_line's relationships).
  update mfin.bank_statement_line bsl
     set status = 'MATCHED',
         matched_receipt_id = case when s.kind = 'RECEIPT' then s.doc end,
         matched_payment_id = case when s.kind = 'PAYMENT' then s.doc end,
         matched_journal_entry_id = case when s.kind = 'JOURNAL' then s.doc end,
         updated_by = p_actor
    from (select m.statement_line_id,
                 case when v.source_document_type = 'AR_RECEIPT' and v.source_document_id is not null then 'RECEIPT'
                      when v.source_document_type = 'AP_PAYMENT' and v.source_document_id is not null then 'PAYMENT'
                      else 'JOURNAL' end as kind,
                 case when v.source_document_type in ('AR_RECEIPT', 'AP_PAYMENT') and v.source_document_id is not null then v.source_document_id
                      else v.journal_entry_id end as doc
          from mfin.bank_reconciliation_match m
          join mfin.v_bank_gl_line v on v.journal_entry_line_id = m.gl_line_id and v.bank_account_id = v_r.bank_account_id
                                    and v.organization_id = v_r.organization_id
          where m.reconciliation_id = v_r.id and m.status = 'CONFIRMED' and m.gl_line_id is not null) s
   where bsl.id = s.statement_line_id and bsl.statement_id = v_r.statement_id;
  get diagnostics v_lines = row_count;

  -- Lines confirmed against a pre-start item have no document to name; they are left as they are.
  select count(*) into v_prestart
  from mfin.bank_reconciliation_match m join mfin.bank_statement_line bsl on bsl.id = m.statement_line_id
  where m.reconciliation_id = v_r.id and m.status = 'CONFIRMED' and m.prestart_item_id is not null and bsl.statement_id = v_r.statement_id;

  -- RECONCILED only when every line of the statement is matched or documented here.
  select count(*) into v_open
  from mfin.bank_statement_line bsl
  where bsl.statement_id = v_r.statement_id
    and not exists (select 1 from mfin.bank_reconciliation_match m where m.reconciliation_id = v_r.id
                    and m.statement_line_id = bsl.id and m.status in ('CONFIRMED', 'EXCEPTION'));
  if v_open = 0 then
    update mfin.bank_statement set status = 'RECONCILED', updated_by = p_actor where id = v_r.statement_id;
    v_reconciled := true;
  end if;

  return jsonb_build_object('linesMarkedMatched', v_lines, 'linesMatchedToPrestart', v_prestart,
                            'linesNeitherMatchedNorDocumented', v_open, 'statementReconciled', v_reconciled);
end;
$function$;
-- ⚠️ No caller context of its own: it trusts its caller (approval) for privilege and state.
-- Not granted to anyone.
revoke all on function mfin.fn_mfin_bank_recon_mark_statement(uuid, uuid) from public, anon, authenticated;

-- ============================================================================
-- PART 3 — approve (uses the helper) and set_exception (cleaned list).
-- ============================================================================
create or replace function mfin.fn_mfin_bank_recon_approve(p_reconciliation_id uuid, p_expected_version int default null)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_actor uuid := auth.uid();
  v_r mfin.bank_reconciliation;
  v_sum jsonb;
  v_now timestamptz := now();
  v_snapshot jsonb;
  v_hash text;
  v_lines int;
  v_mark jsonb;
begin
  -- Authenticated, active app user, active organization, READ on MFIN_ACC_BANK_RECON; APPROVE
  -- is checked below, after maker-checker, so a preparer learns the real reason.
  v_org := mfin.fn_mfin_read_org('MFIN_ACC_BANK_RECON');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  v_r := mfin.fn_mfin_bank_recon_lock(p_reconciliation_id, v_org, 'SUBMITTED', p_expected_version);
  if v_actor = v_r.prepared_by or v_actor = v_r.submitted_by then
    raise exception 'RCN-008: You cannot approve a reconciliation you prepared or submitted.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_ACC_BANK_RECON'], 'APPROVE') then
    raise exception 'You do not have permission to approve reconciliations in the current organization.' using errcode = '42501';
  end if;
  v_sum := mfin.fn_mfin_bank_recon_summary(v_r.id);
  if jsonb_array_length(v_sum->'gates') > 0 or (v_sum->>'difference')::numeric <> 0 then
    raise exception 'The reconciliation no longer balances or has a blocking gate (%); reject it back to DRAFT. Difference %.',
      (select string_agg(g->>'code', ', ' order by g->>'code') from jsonb_array_elements(v_sum->'gates') g), v_sum->>'difference'
      using errcode = '23514';
  end if;

  v_snapshot := jsonb_build_object(
    'schema', 'mfin.bank_reconciliation.snapshot.v1',
    'reconciliation', jsonb_build_object(
      'id', v_r.id, 'organizationId', v_r.organization_id, 'legalEntityId', v_r.legal_entity_id,
      'accountingBookId', v_r.accounting_book_id, 'bankAccountId', v_r.bank_account_id, 'statementId', v_r.statement_id,
      'periodStart', v_r.period_start, 'periodEnd', v_r.period_end, 'autoConfirmLevel', v_r.auto_confirm_level,
      'priorReconciliationId', v_r.prior_reconciliation_id, 'version', v_r.version + 1,
      'preparedBy', v_r.prepared_by, 'submittedBy', v_r.submitted_by, 'submittedAt', v_r.submitted_at,
      'approvedBy', v_actor, 'approvedAt', v_now),
    'totals', jsonb_build_object(
      'statementOpening', v_r.statement_opening, 'statementClosing', v_r.statement_closing,
      'glBalance', v_sum->'glBalance', 'outstandingGl', v_sum->'outstandingGl'->'total',
      'unmatchedBank', v_sum->'unmatchedBank'->'total', 'difference', v_sum->'difference'),
    'baseline', v_sum->'baseline',
    'confirmedMatches', coalesce((select jsonb_agg(jsonb_build_object(
        'matchId', m.id, 'statementLineId', m.statement_line_id, 'glLineId', m.gl_line_id, 'prestartItemId', m.prestart_item_id,
        'statementAmount', m.statement_amount, 'glAmount', m.gl_amount, 'method', m.method, 'ruleCode', m.rule_code,
        'confidence', m.confidence, 'confirmedBy', m.confirmed_by, 'confirmedAt', m.confirmed_at) order by m.id)
      from mfin.bank_reconciliation_match m where m.reconciliation_id = v_r.id and m.status = 'CONFIRMED'), '[]'::jsonb),
    'exceptions', coalesce((select jsonb_agg(jsonb_build_object(
        'matchId', m.id, 'statementLineId', m.statement_line_id, 'amount', m.statement_amount, 'disposition', m.disposition,
        'note', m.exception_note, 'linkedJournalEntryId', case when m.source_type = 'JOURNAL' then m.source_id end) order by m.id)
      from mfin.bank_reconciliation_match m where m.reconciliation_id = v_r.id and m.status = 'EXCEPTION'), '[]'::jsonb),
    'prestartItems', coalesce((select jsonb_agg(jsonb_build_object(
        'prestartItemId', p.id, 'date', p.item_date, 'amount', p.amount, 'reference', p.reference, 'note', p.note, 'status', p.status) order by p.id)
      from mfin.bank_reconciliation_prestart_item p where p.reconciliation_id = v_r.id), '[]'::jsonb),
    'outstandingGlItems', v_sum->'outstandingGl'->'items',
    'unmatchedBankItems', v_sum->'unmatchedBank'->'items');
  v_hash := mfin.fn_mfin_recon_snapshot_hash(v_snapshot);

  -- C12b: lines (MATCHED + exactly one matched_* document, as bank_statement_line_match_ck
  -- requires) and the statement (RECONCILED when every line is matched or documented) are
  -- marked by fn_mfin_bank_recon_mark_statement, while they are still editable.
  v_mark := mfin.fn_mfin_bank_recon_mark_statement(v_r.id, v_actor);
  v_lines := (v_mark->>'linesMarkedMatched')::int;

  update mfin.bank_reconciliation
     set status = 'APPROVED', approved_by = v_actor, approved_at = v_now, snapshot = v_snapshot, snapshot_sha256 = v_hash,
         version = version + 1, updated_at = v_now, updated_by = v_actor
   where id = v_r.id;

  insert into mfin.bank_reconciliation_event (organization_id, reconciliation_id, action, actor, payload)
  values (v_org, v_r.id, 'APPROVED', v_actor, jsonb_build_object('version', v_r.version + 1, 'snapshotSha256', v_hash, 'linesMarkedMatched', v_lines,
          'linesMatchedToPrestart', v_mark->'linesMatchedToPrestart', 'statementReconciled', v_mark->'statementReconciled'));
  perform mfin.fn_mfin_log_audit_event('BANK_RECON_APPROVED', 'bank_reconciliation', v_r.id, jsonb_build_object('snapshotSha256', v_hash));
  return jsonb_build_object('reconciliationId', v_r.id, 'status', 'APPROVED', 'version', v_r.version + 1, 'approvedAt', v_now,
                            'snapshotSha256', v_hash, 'linesMarkedMatched', v_lines,
                            'linesMatchedToPrestart', v_mark->'linesMatchedToPrestart', 'statementReconciled', v_mark->'statementReconciled');
end;
$function$;

create or replace function mfin.fn_mfin_bank_recon_set_exception(
  p_reconciliation_id uuid, p_statement_line_id uuid, p_disposition text, p_note text, p_journal_entry_id uuid default null)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_actor uuid := auth.uid();
  v_r mfin.bank_reconciliation;
  v_disp text := upper(btrim(coalesce(p_disposition, '')));
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
  v_line_amt numeric;
  v_existing uuid;
  v_id uuid;
begin
  -- Authenticated, active app user, active organization, UPDATE on MFIN_ACC_BANK_RECON.
  v_org := mfin.fn_mfin_write_org('MFIN_ACC_BANK_RECON', 'UPDATE');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  v_r := mfin.fn_mfin_bank_recon_lock(p_reconciliation_id, v_org, 'DRAFT');
  -- C12b: NSF_RETURN and ERROR_BANK removed (duplicates of NSF_REVERSAL and ERROR_AT_SOURCE).
  if v_disp not in ('TIMING', 'ADJUSTMENT_JOURNAL', 'NSF_REVERSAL', 'UNIDENTIFIED', 'DUPLICATE', 'ERROR_AT_SOURCE',
                    'BANK_CHARGE', 'INTEREST') then
    raise exception 'Unknown disposition %. Use BANK_CHARGE, INTEREST, NSF_REVERSAL, UNIDENTIFIED, TIMING, ERROR_AT_SOURCE, ADJUSTMENT_JOURNAL or DUPLICATE.', v_disp
      using errcode = '23514';
  end if;
  if v_note is null then
    raise exception 'An exception needs a note.' using errcode = 'null_value_not_allowed';
  end if;
  if not mfin.fn_mfin_bank_recon_line_in_pool(v_r, p_statement_line_id) then
    raise exception 'That bank line is not in this reconciliation''s pool.' using errcode = '42501';
  end if;
  if exists (select 1 from mfin.bank_reconciliation_match m where m.statement_line_id = p_statement_line_id and m.status = 'CONFIRMED') then
    raise exception 'That bank line is already matched; an exception is only for an unmatched line.' using errcode = '23514';
  end if;
  select amount into v_line_amt from mfin.bank_statement_line where id = p_statement_line_id;

  if p_journal_entry_id is not null then
    if not exists (select 1 from mfin.journal_entry je where je.id = p_journal_entry_id and je.organization_id = v_org
                   and je.accounting_book_id = v_r.accounting_book_id and je.status_code = 'POSTED') then
      raise exception 'The linked journal must be an existing POSTED journal of this organization and book.' using errcode = 'foreign_key_violation';
    end if;
    if exists (select 1 from mfin.v_bank_gl_line v where v.journal_entry_id = p_journal_entry_id
               and v.bank_account_id = v_r.bank_account_id and v.organization_id = v_org and v.signed_amount = v_line_amt
               and not exists (select 1 from mfin.bank_reconciliation_match m where m.gl_line_id = v.journal_entry_line_id and m.status = 'CONFIRMED')) then
      raise exception 'That journal has an unmatched line on this bank account for the same amount: match the bank line to it instead (fn_mfin_bank_recon_match), so the book side is cleared too.'
        using errcode = '23514';
    end if;
  end if;

  delete from mfin.bank_reconciliation_match m
  where m.reconciliation_id = v_r.id and m.status = 'SUGGESTED' and m.statement_line_id = p_statement_line_id;

  select id into v_existing from mfin.bank_reconciliation_match
  where reconciliation_id = v_r.id and statement_line_id = p_statement_line_id and status = 'EXCEPTION' for update;
  if v_existing is not null then
    update mfin.bank_reconciliation_match
       set disposition = v_disp, exception_note = v_note,
           source_type = case when p_journal_entry_id is not null then 'JOURNAL' end, source_id = p_journal_entry_id,
           updated_at = now(), updated_by = v_actor
     where id = v_existing;
    v_id := v_existing;
  else
    insert into mfin.bank_reconciliation_match (organization_id, reconciliation_id, statement_line_id, gl_line_id, source_type, source_id,
                                                method, rule_code, confidence, status, disposition, exception_note,
                                                statement_amount, created_by, updated_by)
    values (v_org, v_r.id, p_statement_line_id, null, case when p_journal_entry_id is not null then 'JOURNAL' end, p_journal_entry_id,
            'MANUAL', 'MANUAL', 'LOW', 'EXCEPTION', v_disp, v_note, v_line_amt, v_actor, v_actor)
    returning id into v_id;
  end if;

  insert into mfin.bank_reconciliation_event (organization_id, reconciliation_id, action, actor, payload)
  values (v_org, v_r.id, 'EXCEPTION_SET', v_actor, jsonb_build_object('matchId', v_id, 'statementLineId', p_statement_line_id,
          'disposition', v_disp, 'note', v_note, 'linkedJournalEntryId', p_journal_entry_id, 'amount', v_line_amt,
          'replacedExisting', v_existing is not null));
  perform mfin.fn_mfin_log_audit_event('BANK_RECON_EXCEPTION_SET', 'bank_reconciliation', v_r.id,
    jsonb_build_object('matchId', v_id, 'disposition', v_disp));
  return jsonb_build_object('reconciliationId', v_r.id, 'matchId', v_id, 'status', 'EXCEPTION', 'disposition', v_disp);
end;
$function$;

-- ============================================================================
-- PART 4 — Disposition constraint without NSF_RETURN / ERROR_BANK.
-- ============================================================================
alter table mfin.bank_reconciliation_match drop constraint bank_reconciliation_match_disposition_check;
alter table mfin.bank_reconciliation_match add constraint bank_reconciliation_match_disposition_check check (
  disposition in ('TIMING', 'ADJUSTMENT_JOURNAL', 'NSF_REVERSAL', 'UNIDENTIFIED', 'DUPLICATE', 'ERROR_AT_SOURCE', 'BANK_CHARGE', 'INTEREST'));

-- ============================================================================
-- PART 5 — Closing assertions, and the proof on a real fixture statement (rolled back).
-- ============================================================================
do $$
declare v_bad text; v_def text;
begin
  if (select count(*) from mfin.journal_entry)::text || '/' || (select count(*) from mfin.journal_entry_line)::text
     <> current_setting('c12b.journal_baseline') then
    raise exception 'Journal tables changed during C12b.';
  end if;
  select string_agg(x.f || ' (' || coalesce(x.got, 'missing') || ')', ', ') into v_bad
  from (select f, want, (select md5(p.prosrc) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = f) as got
        from (values ('fn_mfin_bank_recon_approve', '3cb9ac62391812ca51d31cfc46dc43e1'),
                     ('fn_mfin_bank_recon_set_exception', '1f0cb29c5595bfd2541bf646b14321cf')) as w(f, want)) x
  where x.got is distinct from x.want;
  if v_bad is not null then raise exception 'Changed bodies are not the C12b versions: %.', v_bad; end if;
  select pg_get_constraintdef(c.oid) into v_def from pg_constraint c
  where c.conrelid = 'mfin.bank_reconciliation_match'::regclass and c.conname = 'bank_reconciliation_match_disposition_check';
  if v_def ilike '%NSF_RETURN%' or v_def ilike '%ERROR_BANK%' or v_def not ilike '%BANK_CHARGE%' or v_def not ilike '%INTEREST%' then
    raise exception 'Disposition check not cleaned: %.', v_def;
  end if;
  if has_function_privilege('authenticated', 'mfin.fn_mfin_bank_recon_mark_statement(uuid, uuid)', 'execute')
     or has_function_privilege('anon', 'mfin.fn_mfin_bank_recon_mark_statement(uuid, uuid)', 'execute')
     or not has_function_privilege('authenticated', 'mfin.fn_mfin_bank_recon_approve(uuid, integer)', 'execute')
     or not has_function_privilege('authenticated', 'mfin.fn_mfin_bank_recon_set_exception(uuid, uuid, text, text, uuid)', 'execute') then
    raise exception 'Execute grants are wrong.';
  end if;
end $$;

do $$
declare
  v_stmt uuid; v_cand uuid; v_st record; v_book uuid; v_r uuid; v_res jsonb; v_bad text; l record; g record;
  v_matched int := 0; v_documented int := 0;
begin
  foreach v_cand in array array['22100000-c8c8-4c8c-8c8c-000000000002', '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0002']::uuid[] loop
    if exists (select 1 from mfin.bank_statement where id = v_cand)
       and not exists (select 1 from mfin.bank_reconciliation where statement_id = v_cand and status in ('DRAFT', 'SUBMITTED', 'APPROVED')) then
      v_stmt := v_cand; exit;
    end if;
  end loop;
  if v_stmt is null then
    raise exception 'C12b closing check: neither fixture statement (C8z, C8) is available without a saved reconciliation, so the approval marking cannot be proven here. Nothing was changed.';
  end if;

  begin
    select bs.*, ba.legal_entity_id as ba_le into v_st from mfin.bank_statement bs join mfin.bank_account ba on ba.id = bs.bank_account_id where bs.id = v_stmt;
    select ab.id into v_book from mfin.accounting_book ab where ab.organization_id = v_st.organization_id and ab.legal_entity_id = v_st.ba_le
      and ab.book_type = 'PRIMARY' and ab.status = 'ACTIVE';
    insert into mfin.bank_reconciliation (organization_id, legal_entity_id, accounting_book_id, bank_account_id, statement_id, period_start, period_end,
                                          status, statement_opening, statement_closing, prepared_by, created_by, updated_by)
    values (v_st.organization_id, v_st.ba_le, v_book, v_st.bank_account_id, v_stmt, v_st.period_from, v_st.period_to,
            'DRAFT', v_st.opening_balance, v_st.closing_balance, v_st.created_by, v_st.created_by, v_st.created_by)
    returning id into v_r;
    for l in select * from mfin.bank_statement_line where statement_id = v_stmt order by line_number loop
      select v.journal_entry_line_id, v.signed_amount into g from mfin.v_bank_gl_line v
      where v.bank_account_id = v_st.bank_account_id and v.organization_id = v_st.organization_id and v.accounting_book_id = v_book
        and v.posting_date = l.posting_date and v.signed_amount = l.amount
        and not exists (select 1 from mfin.bank_reconciliation_match m where m.gl_line_id = v.journal_entry_line_id and m.status = 'CONFIRMED')
      order by v.journal_entry_line_id limit 1;
      if found then
        insert into mfin.bank_reconciliation_match (organization_id, reconciliation_id, statement_line_id, gl_line_id, method, rule_code, confidence,
                                                    status, confirmed_by, confirmed_at, statement_amount, gl_amount, created_by)
        values (v_st.organization_id, v_r, l.id, g.journal_entry_line_id, 'MANUAL', 'MANUAL', 'HIGH', 'CONFIRMED', v_st.created_by, now(),
                l.amount, g.signed_amount, v_st.created_by);
        v_matched := v_matched + 1;
      else
        insert into mfin.bank_reconciliation_match (organization_id, reconciliation_id, statement_line_id, method, rule_code, confidence,
                                                    status, disposition, exception_note, statement_amount, created_by)
        values (v_st.organization_id, v_r, l.id, 'MANUAL', 'MANUAL', 'LOW', 'EXCEPTION', 'UNIDENTIFIED', 'C12b closing check', l.amount, v_st.created_by);
        v_documented := v_documented + 1;
      end if;
    end loop;
    if v_matched = 0 then raise exception 'no line of the fixture statement has a same-date same-amount bank-GL line'; end if;

    v_res := mfin.fn_mfin_bank_recon_mark_statement(v_r, v_st.created_by);

    select string_agg(format('line %s: status %s, payment %s, receipt %s, journal %s, expected %s', bsl.line_number, bsl.status,
                             bsl.matched_payment_id, bsl.matched_receipt_id, bsl.matched_journal_entry_id, x.doc), '; ') into v_bad
    from mfin.bank_statement_line bsl
    join mfin.bank_reconciliation_match m on m.statement_line_id = bsl.id and m.reconciliation_id = v_r
    left join lateral (select case when v.source_document_type in ('AR_RECEIPT', 'AP_PAYMENT') and v.source_document_id is not null
                                   then v.source_document_id else v.journal_entry_id end as doc
                       from mfin.v_bank_gl_line v where v.journal_entry_line_id = m.gl_line_id and v.bank_account_id = v_st.bank_account_id) x on true
    where (m.status = 'CONFIRMED' and (bsl.status <> 'MATCHED' or num_nonnulls(bsl.matched_payment_id, bsl.matched_receipt_id, bsl.matched_journal_entry_id) <> 1
                                       or coalesce(bsl.matched_receipt_id, bsl.matched_payment_id, bsl.matched_journal_entry_id) <> x.doc))
       or (m.status = 'EXCEPTION' and (bsl.status = 'MATCHED' or num_nonnulls(bsl.matched_payment_id, bsl.matched_receipt_id, bsl.matched_journal_entry_id) <> 0));
    if v_bad is not null then raise exception 'lines not marked as required: %', v_bad; end if;
    if (v_res->>'linesMarkedMatched')::int <> v_matched or not (v_res->>'statementReconciled')::boolean
       or (select status from mfin.bank_statement where id = v_stmt) <> 'RECONCILED' then
      raise exception 'helper result % (expected % matched lines and a RECONCILED statement)', v_res, v_matched;
    end if;
    raise exception 'c12b_proof_passed|%|%|%', v_stmt, v_matched, v_documented;
  exception when others then
    if sqlerrm not like 'c12b_proof_passed|%' then
      raise exception 'C12b closing check FAILED (approval marking on statement %): %', v_stmt, sqlerrm;
    end if;
    raise notice 'C12b closing check passed and rolled back: on statement % (%), % matched line(s) became MATCHED naming exactly their document, % documented line(s) stayed unmatched, the statement became RECONCILED, and bank_statement_line_match_ck held.',
      split_part(sqlerrm, '|', 2), case when v_stmt = '22100000-c8c8-4c8c-8c8c-000000000002' then 'C8z' else 'C8' end,
      split_part(sqlerrm, '|', 3), split_part(sqlerrm, '|', 4);
  end;
end $$;

notify pgrst, 'reload schema';

commit;
