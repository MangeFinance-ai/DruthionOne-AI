-- MFIN B1 — read-only list of a reconciliation's matches.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_b1_01_recon_matches_read_PROPOSED_rollback.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- The Bank Reconciliation screen (B1) has to show what was matched. The live
-- C11–C12b functions expose that list in exactly one place: the return value
-- of fn_mfin_bank_recon_auto_match — a WRITE that needs UPDATE on
-- MFIN_ACC_BANK_RECON. fn_mfin_bank_recon_summary (READ) lists only the
-- UNMATCHED lines. Consequences without this file:
--   * a Controller (READ + APPROVE, no UPDATE) reviewing a SUBMITTED
--     reconciliation cannot see a single confirmed match — maker-checker
--     review is blind;
--   * an Auditor (READ) cannot see matches at all;
--   * reloading the page would need a write just to render a list.
--
-- This adds ONE stable, read-only SECURITY DEFINER function with the same
-- guards as fn_mfin_bank_recon_summary (fn_mfin_read_org on
-- MFIN_ACC_BANK_RECON + must-change-password + same-org reconciliation),
-- returning every SUGGESTED / CONFIRMED / EXCEPTION match with its bank line,
-- book line or pre-start item, so both panes can render. REJECTED matches
-- are omitted (they are history, not state). Nothing existing is changed.
--
-- ⚠️ PROPOSED. The owner reviews it and applies it in the Supabase SQL Editor.
--
-- PART 1  Preflight: refuses if the function already exists, or if a
--         dependency (summary function, read helper, view, tables) is missing.
-- PART 2  mfin.fn_mfin_bank_recon_matches(uuid).
-- PART 3  Grants: execute to authenticated only; revoked from public, anon.
-- PART 4  Postcheck + reload.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
begin
  if to_regprocedure('mfin.fn_mfin_bank_recon_matches(uuid)') is not null then
    raise exception 'B1 preflight: mfin.fn_mfin_bank_recon_matches(uuid) already exists. Refusing to replace it blind.';
  end if;
  if to_regprocedure('mfin.fn_mfin_bank_recon_summary(uuid)') is null then
    raise exception 'B1 preflight: mfin.fn_mfin_bank_recon_summary(uuid) is missing — apply C11/C12 first.';
  end if;
  if to_regprocedure('mfin.fn_mfin_read_org(text)') is null then
    raise exception 'B1 preflight: mfin.fn_mfin_read_org(text) is missing.';
  end if;
  if to_regprocedure('admin.fn_display_name_for(uuid,bigint)') is null then
    raise exception 'B1 preflight: admin.fn_display_name_for(uuid, bigint) is missing.';
  end if;
  if to_regclass('mfin.v_bank_gl_line') is null
     or to_regclass('mfin.bank_reconciliation_match') is null
     or to_regclass('mfin.bank_reconciliation_prestart_item') is null then
    raise exception 'B1 preflight: a reconciliation table or v_bank_gl_line is missing — apply P7A/C12 first.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — The read.
-- ============================================================================
create function mfin.fn_mfin_bank_recon_matches(p_reconciliation_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_r mfin.bank_reconciliation;
  v_items jsonb;
begin
  -- Authenticated, active app user, active organization, READ on MFIN_ACC_BANK_RECON.
  -- Identical to fn_mfin_bank_recon_summary: a caller who can read the summary
  -- can read this, and no one else.
  v_org := mfin.fn_mfin_read_org('MFIN_ACC_BANK_RECON');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;

  select * into v_r from mfin.bank_reconciliation where id = p_reconciliation_id;
  if v_r.id is null or v_r.organization_id <> v_org then
    raise exception 'That reconciliation does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'matchId', m.id,
           'status', m.status,
           'method', m.method,
           'ruleCode', m.rule_code,
           'confidence', m.confidence,
           'statementAmount', m.statement_amount,
           'glAmount', m.gl_amount,
           'disposition', m.disposition,
           'exceptionNote', m.exception_note,
           'confirmedAt', m.confirmed_at,
           'confirmedBy', case when m.confirmed_by is not null then admin.fn_display_name_for(m.confirmed_by, m.organization_id) end,
           'statementLine', case when bsl.id is not null then jsonb_build_object(
               'statementLineId', bsl.id, 'statementId', bsl.statement_id, 'lineNumber', bsl.line_number,
               'date', bsl.posting_date, 'amount', bsl.amount, 'reference', bsl.reference,
               'description', bsl.description) end,
           'glLine', case when g.journal_entry_line_id is not null then jsonb_build_object(
               'glLineId', g.journal_entry_line_id, 'journalEntryId', g.journal_entry_id,
               'journalNumber', g.journal_number, 'date', g.posting_date, 'amount', g.signed_amount,
               'reference', g.reference, 'documentNumber', g.document_number) end,
           'prestartItem', case when p.id is not null then jsonb_build_object(
               'prestartItemId', p.id, 'date', p.item_date, 'amount', p.amount,
               'reference', p.reference, 'note', p.note) end)
         order by case m.status when 'SUGGESTED' then 0 when 'CONFIRMED' then 1 else 2 end,
                  bsl.posting_date, bsl.line_number, m.id), '[]'::jsonb)
    into v_items
  from mfin.bank_reconciliation_match m
  left join mfin.bank_statement_line bsl
         on bsl.id = m.statement_line_id and bsl.organization_id = v_org
  left join mfin.v_bank_gl_line g
         on g.journal_entry_line_id = m.gl_line_id and g.organization_id = v_org
  left join mfin.bank_reconciliation_prestart_item p
         on p.id = m.prestart_item_id and p.organization_id = v_org
  where m.reconciliation_id = v_r.id
    and m.organization_id = v_org
    and m.status in ('SUGGESTED', 'CONFIRMED', 'EXCEPTION');

  return jsonb_build_object(
    'reconciliationId', v_r.id,
    'status', v_r.status,
    'version', v_r.version,
    'matches', v_items);
end;
$function$;

comment on function mfin.fn_mfin_bank_recon_matches(uuid) is
  'B1: read-only list of a reconciliation''s SUGGESTED / CONFIRMED / EXCEPTION matches with both sides attached. READ on MFIN_ACC_BANK_RECON, same guards as fn_mfin_bank_recon_summary. Exists so READ-only reviewers (Controller, Auditor) can see matches without the UPDATE-gated auto-match write.';

-- ============================================================================
-- PART 3 — Grants.
-- ============================================================================
revoke all on function mfin.fn_mfin_bank_recon_matches(uuid) from public, anon;
grant execute on function mfin.fn_mfin_bank_recon_matches(uuid) to authenticated;

-- ============================================================================
-- PART 4 — Postcheck + reload.
-- ============================================================================
do $$
begin
  if to_regprocedure('mfin.fn_mfin_bank_recon_matches(uuid)') is null then
    raise exception 'B1 postcheck: function was not created.';
  end if;
  if not has_function_privilege('authenticated', 'mfin.fn_mfin_bank_recon_matches(uuid)', 'execute') then
    raise exception 'B1 postcheck: authenticated cannot execute the function.';
  end if;
  if has_function_privilege('anon', 'mfin.fn_mfin_bank_recon_matches(uuid)', 'execute') then
    raise exception 'B1 postcheck: anon can execute the function — grants are wrong.';
  end if;
  if not (select prosecdef from pg_proc where oid = 'mfin.fn_mfin_bank_recon_matches(uuid)'::regprocedure) then
    raise exception 'B1 postcheck: function is not SECURITY DEFINER.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;

-- ============================================================================
-- VERIFY (read-only, run separately after applying)
-- ============================================================================
-- select proname, provolatile, prosecdef, proconfig
--   from pg_proc where oid = 'mfin.fn_mfin_bank_recon_matches(uuid)'::regprocedure;
--   -- expect: provolatile 's', prosecdef t, search_path=mfin, admin, pg_temp
-- select has_function_privilege('authenticated', 'mfin.fn_mfin_bank_recon_matches(uuid)', 'execute'); -- t
-- select has_function_privilege('anon',          'mfin.fn_mfin_bank_recon_matches(uuid)', 'execute'); -- f
-- In the SQL editor (no session) a call raises 'Not authenticated.' (28000) — that is the guard working.
