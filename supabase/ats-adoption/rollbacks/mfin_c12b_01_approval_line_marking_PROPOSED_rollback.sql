-- Rollback for mfin_c12b_01_approval_line_marking_PROPOSED.sql
--
-- Restores C12's fn_mfin_bank_recon_approve (1c2ed7d6..., WITH its defect: approval fails on
-- the live bank_statement_line_match_ck as soon as a line is matched) and
-- fn_mfin_bank_recon_set_exception (f0eed6a7...), C12's disposition constraint (with
-- NSF_RETURN and ERROR_BANK), and drops fn_mfin_bank_recon_mark_statement.
-- Lines already marked MATCHED and statements already RECONCILED by C12b approvals stay as
-- they are (they belong to approved, locked reconciliations).
-- If the SQL Editor offers "Run and enable RLS", choose "Run without RLS".
begin;

do $$
declare v_bad text;
begin
  select string_agg(x.f, ', ') into v_bad
  from (select f, want, (select md5(p.prosrc) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = f) as got
        from (values ('fn_mfin_bank_recon_approve', '3cb9ac62391812ca51d31cfc46dc43e1'),
                     ('fn_mfin_bank_recon_set_exception', '1f0cb29c5595bfd2541bf646b14321cf')) as w(f, want)) x
  where x.got is distinct from x.want;
  if v_bad is not null then raise exception 'C12b rollback refused: not the C12b bodies: %. Nothing was changed.', v_bad; end if;
end $$;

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

  -- Lines of THIS statement with a CONFIRMED match here -> MATCHED, while they are still editable.
  update mfin.bank_statement_line bsl set status = 'MATCHED', updated_by = v_actor
  where bsl.statement_id = v_r.statement_id
    and exists (select 1 from mfin.bank_reconciliation_match m where m.reconciliation_id = v_r.id and m.status = 'CONFIRMED'
                and m.statement_line_id = bsl.id);
  get diagnostics v_lines = row_count;

  update mfin.bank_reconciliation
     set status = 'APPROVED', approved_by = v_actor, approved_at = v_now, snapshot = v_snapshot, snapshot_sha256 = v_hash,
         version = version + 1, updated_at = v_now, updated_by = v_actor
   where id = v_r.id;

  insert into mfin.bank_reconciliation_event (organization_id, reconciliation_id, action, actor, payload)
  values (v_org, v_r.id, 'APPROVED', v_actor, jsonb_build_object('version', v_r.version + 1, 'snapshotSha256', v_hash, 'linesMarkedMatched', v_lines));
  perform mfin.fn_mfin_log_audit_event('BANK_RECON_APPROVED', 'bank_reconciliation', v_r.id, jsonb_build_object('snapshotSha256', v_hash));
  return jsonb_build_object('reconciliationId', v_r.id, 'status', 'APPROVED', 'version', v_r.version + 1, 'approvedAt', v_now,
                            'snapshotSha256', v_hash, 'linesMarkedMatched', v_lines);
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
  if v_disp not in ('TIMING', 'ADJUSTMENT_JOURNAL', 'NSF_REVERSAL', 'UNIDENTIFIED', 'DUPLICATE', 'ERROR_AT_SOURCE',
                    'BANK_CHARGE', 'INTEREST', 'NSF_RETURN', 'ERROR_BANK') then
    raise exception 'Unknown disposition %. Use BANK_CHARGE, INTEREST, NSF_RETURN, UNIDENTIFIED, TIMING, ERROR_BANK, ADJUSTMENT_JOURNAL, NSF_REVERSAL, DUPLICATE or ERROR_AT_SOURCE.', v_disp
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

drop function mfin.fn_mfin_bank_recon_mark_statement(uuid, uuid);

alter table mfin.bank_reconciliation_match drop constraint bank_reconciliation_match_disposition_check;
alter table mfin.bank_reconciliation_match add constraint bank_reconciliation_match_disposition_check check (
  disposition in ('TIMING', 'ADJUSTMENT_JOURNAL', 'NSF_REVERSAL', 'UNIDENTIFIED', 'DUPLICATE', 'ERROR_AT_SOURCE',
                  'BANK_CHARGE', 'INTEREST', 'NSF_RETURN', 'ERROR_BANK'));

do $$
declare v_bad text;
begin
  select string_agg(x.f, ', ') into v_bad
  from (select f, want, (select md5(p.prosrc) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = f) as got
        from (values ('fn_mfin_bank_recon_approve', '1c2ed7d6ed158a8464f385be1a99dc7e'),
                     ('fn_mfin_bank_recon_set_exception', 'f0eed6a760e59d2cc88ee4b4e61cc194')) as w(f, want)) x
  where x.got is distinct from x.want;
  if v_bad is not null then raise exception 'Rollback incomplete: bodies not restored: %.', v_bad; end if;
end $$;

notify pgrst, 'reload schema';

commit;
