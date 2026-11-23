-- Druthion One / MFin — Journal Batch review (JB-01).
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_jb_01_batch_review_PROPOSED_rollback.sql
-- Read-only verify:       supabase/ats-adoption/mfin_jb_01_batch_review_VERIFY.sql
--
-- ⚠️ PROPOSED. NOT APPLIED TO PRODUCTION BY THIS SESSION.
--    The owner approves it, copies it (identically, timestamped) into
--    supabase/migrations/ with its rollback in supabase/rollbacks/, and applies it
--    by pasting it into the Supabase SQL Editor. Never `supabase db push`.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- The review half of "Journal Batch review" is ALREADY in the database:
--   mfin.posting_batch_review     append-only (a trigger refuses UPDATE/DELETE),
--                                 outcome REVIEWED | FLAGGED, FLAGGED needs a note
--   mfin.fn_mfin_review_posting_batch(batch, outcome, note)
--                                 APPROVE on MFIN_ACC_BATCH, same-organization,
--                                 maker-checker (the reviewer may not be the sole
--                                 creator of the batch's journals)
-- No screen calls it, nothing shows a batch's totals against its difference, and
-- the function does not check that the batch actually balances. This file adds
-- exactly what is missing and nothing else. It does NOT:
--   - create a table, or add a status value to posting_batch.status_code
--     (the posting engine writes POSTED and depends on it);
--   - post, re-post, edit, delete or reverse a single journal;
--   - change a role, a grant, or an admin.role_interface_privilege row
--     (APPROVE on MFIN_ACC_BATCH is already held by CONTROLLER only).
--
-- ============================================================================
-- THE LIFECYCLE, MAPPED ONTO WHAT EXISTS (no new state is stored)
-- ============================================================================
--   posting_batch.status_code   stays POSTED. A batch is created posted.
--   review state (derived)      PREPARED  no review row yet
--                               REVIEWED  latest review row says REVIEWED
--                               FLAGGED   latest review row says FLAGGED
--   Reviews are append-only, so the LATEST row is the current state: a flagged
--   batch is answered by a new REVIEWED row after the correction, never by an edit.
--   "Closed" is NOT a stored state either. It is reported as `periodsClosed`:
--   every accounting period the batch touches is no longer OPEN / FUTURE_OPEN
--   (SOFT_CLOSED, or locked). A batch is "closed" for the screen when it is
--   REVIEWED and periodsClosed — both facts already live in the database.
--   "Submitted" is deliberately not modelled for V1: posting is automatic, so
--   there is nothing to submit. Adding it later is one more outcome value.
--
-- ============================================================================
-- BATCHES THAT SPAN MORE THAN ONE ACCOUNTING PERIOD
-- ============================================================================
-- posting_batch has no period column; a period belongs to each JOURNAL
-- (journal_entry.accounting_period_id). Today every batch is one source on one
-- date, so none spans periods (verified: 0 in organization 221), but nothing
-- forbids it. The rule, applied without altering any history:
--   - the summary lists every period the batch touches, each with its own
--     entry count, debit, credit and difference, and sets mixedPeriods = true;
--   - the batch can be marked REVIEWED only if the batch difference is zero AND
--     no journal is unbalanced (which, with every journal balanced, makes every
--     period balance too);
--   - nothing is split, moved or re-dated. A correction is a reversal or an
--     adjusting journal, as it already is.
--
-- ============================================================================
-- BANK GL OPENING / ACTIVITY / CLOSING — exactly what the numbers mean
-- ============================================================================
-- For every bank account of the batch's legal entity that has a GL account:
--   opening  = net (debit - credit) on that GL account, in the batch's book, over
--              ACTIVE journals dated BEFORE the batch's earliest journal date
--   activity = net (debit - credit) on that GL account from THIS batch's journals
--   closing  = opening + activity
-- Other batches posted on the same day are NOT in "closing"; it is the position
-- immediately after this batch, not the end-of-day balance. Totals sum only
-- accounts in the book's functional currency, so currencies are never mixed.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  guarded preflight (named errors on drift, md5 of the two functions
--           it replaces)
--   PART 2  mfin.fn_mfin_batch_review_summary(batch)       NEW, read-only
--   PART 3  mfin.fn_mfin_review_posting_batch(...)         REPLACED, same signature:
--           adds the password guard, refuses REVIEWED on an empty / unbalanced
--           batch, refuses a second REVIEWED in a row, serialises on the batch row
--   PART 4  mfin.fn_mfin_posting_batch_json(batch)         REPLACED, additive keys:
--           difference, reviewState (all existing keys unchanged)
--   PART 5  grants (revoke PUBLIC/anon, execute to authenticated only)
--   PART 6  postcheck
-- Every function: SECURITY DEFINER, search_path fixed, caller organization,
-- must-change-password guard and interface privilege rechecked inside.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare
  v_md5_review text;
  v_md5_json   text;
begin
  if to_regclass('mfin.posting_batch') is null then
    raise exception 'JB01_PREFLIGHT: mfin.posting_batch is missing. Nothing was changed.';
  end if;
  if to_regclass('mfin.posting_batch_review') is null then
    raise exception 'JB01_PREFLIGHT: mfin.posting_batch_review is missing. Nothing was changed.';
  end if;
  if to_regprocedure('mfin.fn_mfin_review_posting_batch(uuid,text,text)') is null then
    raise exception 'JB01_PREFLIGHT: fn_mfin_review_posting_batch(uuid,text,text) is missing. Nothing was changed.';
  end if;
  if to_regprocedure('mfin.fn_mfin_posting_batch_json(uuid)') is null then
    raise exception 'JB01_PREFLIGHT: fn_mfin_posting_batch_json(uuid) is missing. Nothing was changed.';
  end if;
  if to_regprocedure('mfin.fn_mfin_read_org(text)') is null
     or to_regprocedure('mfin.fn_mfin_write_org(text,text)') is null
     or to_regprocedure('mfin.fn_mfin_has_privilege(bigint,text[],text)') is null
     or to_regprocedure('admin.fn_session_must_change_password()') is null
     or to_regprocedure('admin.fn_display_name_for(uuid,bigint)') is null then
    raise exception 'JB01_PREFLIGHT: a required privilege/session helper is missing. Nothing was changed.';
  end if;

  -- Columns this file reads. plpgsql does not check names until a function runs.
  if (select count(*) from information_schema.columns
      where table_schema = 'mfin' and table_name = 'posting_batch_review'
        and column_name in ('id','batch_id','organization_id','outcome','note','rule_applied','reviewed_by','reviewed_at')) <> 8 then
    raise exception 'JB01_PREFLIGHT: mfin.posting_batch_review columns have drifted. Nothing was changed.';
  end if;
  if (select count(*) from information_schema.columns
      where table_schema = 'mfin' and table_name = 'journal_entry'
        and column_name in ('id','organization_id','accounting_book_id','accounting_period_id','posting_batch_id',
                            'journal_number','journal_date','status','created_by')) <> 9 then
    raise exception 'JB01_PREFLIGHT: mfin.journal_entry columns have drifted. Nothing was changed.';
  end if;
  if (select count(*) from information_schema.columns
      where table_schema = 'mfin' and table_name = 'journal_entry_line'
        and column_name in ('journal_entry_id','account_id','debit_amount','credit_amount','status')) <> 5 then
    raise exception 'JB01_PREFLIGHT: mfin.journal_entry_line columns have drifted. Nothing was changed.';
  end if;
  if (select count(*) from information_schema.columns
      where table_schema = 'mfin' and table_name = 'bank_account'
        and column_name in ('id','organization_id','legal_entity_id','account_code','currency_code','gl_account_id','status')) <> 7 then
    raise exception 'JB01_PREFLIGHT: mfin.bank_account columns have drifted. Nothing was changed.';
  end if;
  if (select count(*) from information_schema.columns
      where table_schema = 'mfin' and table_name = 'accounting_period'
        and column_name in ('id','period_name','start_date','end_date','status_code','locked_at')) <> 6 then
    raise exception 'JB01_PREFLIGHT: mfin.accounting_period columns have drifted. Nothing was changed.';
  end if;

  -- The two functions this file REPLACES must still be the ones inspected on 2026-10-25.
  select md5(pg_get_functiondef('mfin.fn_mfin_review_posting_batch(uuid,text,text)'::regprocedure)) into v_md5_review;
  select md5(pg_get_functiondef('mfin.fn_mfin_posting_batch_json(uuid)'::regprocedure))             into v_md5_json;
  if v_md5_review is distinct from 'abec4577541e75f3d89608054d9fa1b7' then
    raise exception 'JB01_DRIFT: fn_mfin_review_posting_batch changed since it was inspected (md5 %). Nothing was changed.', v_md5_review;
  end if;
  if v_md5_json is distinct from '098459f8d2351a08bda448e508df3b2a' then
    raise exception 'JB01_DRIFT: fn_mfin_posting_batch_json changed since it was inspected (md5 %). Nothing was changed.', v_md5_json;
  end if;
end $$;

-- ============================================================================
-- PART 2 — The review summary (read-only).
-- ============================================================================
create or replace function mfin.fn_mfin_batch_review_summary(p_batch_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org          bigint;
  v_actor        uuid := auth.uid();
  b              mfin.posting_batch%rowtype;
  v_entity       uuid;
  v_ccy          text;
  v_count        int;
  v_debit        numeric;
  v_credit       numeric;
  v_unbalanced   int;
  v_min_date     date;
  v_periods      jsonb;
  v_period_count int;
  v_open_periods int;
  v_unbal_rows   jsonb;
  v_bank         jsonb;
  v_bank_open    numeric;
  v_bank_act     numeric;
  v_reviews      jsonb;
  v_state        text;
  v_blockers     jsonb := '[]'::jsonb;
  v_not_by_me    int;
begin
  v_org := mfin.fn_mfin_read_org('MFIN_ACC_BATCH');
  if admin.fn_session_must_change_password() then
    raise exception 'Change your password before using this screen.' using errcode = '42501';
  end if;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'The current session has no matching organization.' using errcode = '42501';
  end if;

  select * into b from mfin.posting_batch pb where pb.id = p_batch_id;
  if not found then return null; end if;
  -- Another organization's batch is indistinguishable from a missing one.
  if b.organization_id <> v_org then return null; end if;

  select ab.legal_entity_id, ab.functional_currency_code into v_entity, v_ccy
  from mfin.accounting_book ab where ab.id = b.accounting_book_id;

  -- Totals and the unbalanced-journal count, over ACTIVE journals and lines only
  -- (the same filter fn_mfin_posting_batch_json uses, so the two always agree).
  with per_journal as (
    select je.id, je.journal_number, je.journal_date,
           coalesce(sum(l.debit_amount), 0)  as dr,
           coalesce(sum(l.credit_amount), 0) as cr
    from mfin.journal_entry je
    left join mfin.journal_entry_line l on l.journal_entry_id = je.id and l.status = 'ACTIVE'
    where je.posting_batch_id = b.id and je.status = 'ACTIVE' and je.organization_id = v_org
    group by je.id, je.journal_number, je.journal_date
  )
  select count(*), coalesce(sum(dr), 0), coalesce(sum(cr), 0),
         count(*) filter (where dr <> cr), min(journal_date),
         coalesce(jsonb_agg(jsonb_build_object('journalId', id, 'journalNumber', journal_number,
                  'debit', dr, 'credit', cr, 'difference', dr - cr) order by journal_number)
                  filter (where dr <> cr), '[]'::jsonb)
    into v_count, v_debit, v_credit, v_unbalanced, v_min_date, v_unbal_rows
  from per_journal;

  -- One row per accounting period the batch touches.
  with per_journal as (
    select je.id, je.accounting_period_id,
           coalesce(sum(l.debit_amount), 0) as dr, coalesce(sum(l.credit_amount), 0) as cr
    from mfin.journal_entry je
    left join mfin.journal_entry_line l on l.journal_entry_id = je.id and l.status = 'ACTIVE'
    where je.posting_batch_id = b.id and je.status = 'ACTIVE' and je.organization_id = v_org
    group by je.id, je.accounting_period_id
  ),
  per_period as (
    select pj.accounting_period_id, count(*) as entry_count, sum(pj.dr) as dr, sum(pj.cr) as cr
    from per_journal pj group by pj.accounting_period_id
  )
  select coalesce(jsonb_agg(jsonb_build_object(
            'periodId', pp.accounting_period_id, 'periodName', ap.period_name,
            'startDate', ap.start_date, 'endDate', ap.end_date, 'statusCode', ap.status_code,
            'locked', ap.locked_at is not null,
            'entryCount', pp.entry_count, 'totalDebit', pp.dr, 'totalCredit', pp.cr,
            'difference', pp.dr - pp.cr) order by ap.start_date), '[]'::jsonb),
         count(*),
         count(*) filter (where ap.status_code in ('OPEN', 'FUTURE_OPEN') and ap.locked_at is null)
    into v_periods, v_period_count, v_open_periods
  from per_period pp left join mfin.accounting_period ap on ap.id = pp.accounting_period_id;

  -- Bank GL opening / activity / closing (see the header for the exact meaning).
  with bank as (
    select ba.id, ba.account_code, ba.currency_code, ba.gl_account_id
    from mfin.bank_account ba
    where ba.organization_id = v_org and ba.legal_entity_id = v_entity and ba.gl_account_id is not null
  ),
  figures as (
    select bk.*,
      coalesce((select sum(l.debit_amount - l.credit_amount)
                from mfin.journal_entry_line l join mfin.journal_entry je on je.id = l.journal_entry_id
                where l.account_id = bk.gl_account_id and l.status = 'ACTIVE' and je.status = 'ACTIVE'
                  and je.organization_id = v_org and je.accounting_book_id = b.accounting_book_id
                  and je.journal_date < coalesce(v_min_date, b.batch_date)), 0) as opening,
      coalesce((select sum(l.debit_amount - l.credit_amount)
                from mfin.journal_entry_line l join mfin.journal_entry je on je.id = l.journal_entry_id
                where l.account_id = bk.gl_account_id and l.status = 'ACTIVE' and je.status = 'ACTIVE'
                  and je.posting_batch_id = b.id), 0) as activity
    from bank bk
  )
  select coalesce(jsonb_agg(jsonb_build_object(
            'bankAccountId', f.id, 'accountCode', f.account_code, 'currency', f.currency_code,
            'glAccountId', f.gl_account_id, 'opening', f.opening, 'activity', f.activity,
            'closing', f.opening + f.activity) order by f.account_code), '[]'::jsonb),
         coalesce(sum(f.opening)  filter (where f.currency_code = v_ccy), 0),
         coalesce(sum(f.activity) filter (where f.currency_code = v_ccy), 0)
    into v_bank, v_bank_open, v_bank_act
  from figures f;

  -- Review history, newest first, with reviewer names. The LATEST row is the state.
  select coalesce(jsonb_agg(jsonb_build_object(
            'id', r.id, 'outcome', r.outcome, 'note', r.note, 'ruleApplied', r.rule_applied,
            'reviewedBy', admin.fn_display_name_for(r.reviewed_by, v_org),
            'reviewedAt', r.reviewed_at) order by r.reviewed_at desc), '[]'::jsonb)
    into v_reviews
  from mfin.posting_batch_review r where r.batch_id = b.id and r.organization_id = v_org;

  select r.outcome into v_state
  from mfin.posting_batch_review r where r.batch_id = b.id and r.organization_id = v_org
  order by r.reviewed_at desc, r.id desc limit 1;
  v_state := coalesce(v_state, 'PREPARED');

  if v_count = 0 then v_blockers := v_blockers || to_jsonb('This batch has no journals to review.'::text); end if;
  if v_unbalanced > 0 then
    v_blockers := v_blockers || to_jsonb(v_unbalanced::text || ' journal(s) do not balance.');
  end if;
  if v_debit <> v_credit then
    v_blockers := v_blockers || to_jsonb('The batch debits and credits differ.'::text);
  end if;

  select count(*) into v_not_by_me from mfin.journal_entry je
  where je.posting_batch_id = b.id and je.status = 'ACTIVE' and je.created_by is distinct from v_actor;

  return jsonb_build_object(
    'batchId', b.id, 'batchNumber', b.batch_number, 'batchDate', b.batch_date,
    'sourceModuleCode', b.source_module_code, 'postingStatus', b.status_code,
    'accountingBookId', b.accounting_book_id, 'currency', v_ccy,
    'entryCount', v_count, 'totalDebit', v_debit, 'totalCredit', v_credit,
    'difference', v_debit - v_credit, 'unbalancedJournalCount', v_unbalanced,
    'unbalancedJournals', v_unbal_rows,
    'periods', v_periods, 'periodCount', v_period_count, 'mixedPeriods', v_period_count > 1,
    'periodsClosed', (v_period_count > 0 and v_open_periods = 0),
    'bank', v_bank, 'bankOpening', v_bank_open, 'bankActivity', v_bank_act,
    'bankClosing', v_bank_open + v_bank_act,
    'reviewState', v_state, 'reviews', v_reviews,
    'readyForReview', (jsonb_array_length(v_blockers) = 0),
    'blockers', v_blockers,
    'callerCanApprove', mfin.fn_mfin_has_privilege(v_org, array['MFIN_ACC_BATCH'], 'APPROVE'),
    'callerCreatedEveryJournal', (v_count > 0 and v_not_by_me = 0)
  );
end;
$function$;

comment on function mfin.fn_mfin_batch_review_summary(uuid) is
  'Journal Batch review summary: totals, difference, unbalanced journals, per-period breakdown, bank GL opening/activity/closing, derived review state and history. Read-only; stores no state.';

-- ============================================================================
-- PART 3 — The review action: same signature, same table, stricter gate.
-- ============================================================================
create or replace function mfin.fn_mfin_review_posting_batch(
  p_batch_id uuid, p_outcome text, p_note text default null
)
returns uuid
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint; v_actor uuid := auth.uid(); v_batch_org bigint; v_outcome text := upper(coalesce(p_outcome, ''));
  v_total_journals int; v_journals_not_by_actor int; v_unbalanced int; v_debit numeric; v_credit numeric;
  v_latest text; v_id uuid;
begin
  v_org := mfin.fn_mfin_write_org('MFIN_ACC_BATCH', 'APPROVE');
  if admin.fn_session_must_change_password() then
    raise exception 'Change your password before using this screen.' using errcode = '42501';
  end if;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'The current session has no matching organization.' using errcode = '42501';
  end if;

  -- Serialise reviews of one batch so two approvers cannot interleave.
  select pb.organization_id into v_batch_org from mfin.posting_batch pb where pb.id = p_batch_id for update;
  if v_batch_org is null then raise exception 'Unknown posting batch.' using errcode = 'foreign_key_violation'; end if;
  if v_batch_org <> v_org then raise exception 'That batch does not belong to the current organization.' using errcode = '42501'; end if;

  if v_outcome not in ('REVIEWED', 'FLAGGED') then
    raise exception 'Outcome must be REVIEWED or FLAGGED.' using errcode = 'invalid_parameter_value';
  end if;
  if v_outcome = 'FLAGGED' and coalesce(btrim(p_note), '') = '' then
    raise exception 'Flagging a batch needs a note explaining why.' using errcode = 'null_value_not_allowed';
  end if;

  with per_journal as (
    select je.id, je.created_by,
           coalesce(sum(l.debit_amount), 0) as dr, coalesce(sum(l.credit_amount), 0) as cr
    from mfin.journal_entry je
    left join mfin.journal_entry_line l on l.journal_entry_id = je.id and l.status = 'ACTIVE'
    where je.posting_batch_id = p_batch_id and je.status = 'ACTIVE' and je.organization_id = v_org
    group by je.id, je.created_by
  )
  select count(*), count(*) filter (where created_by is distinct from v_actor),
         count(*) filter (where dr <> cr), coalesce(sum(dr), 0), coalesce(sum(cr), 0)
    into v_total_journals, v_journals_not_by_actor, v_unbalanced, v_debit, v_credit
  from per_journal;

  if v_total_journals > 0 and v_journals_not_by_actor = 0 then
    raise exception 'You created every journal in this batch. Someone else must review it.' using errcode = '42501';
  end if;

  -- FLAGGED is always allowed: flagging IS the answer to a problem. REVIEWED is not.
  if v_outcome = 'REVIEWED' then
    if v_total_journals = 0 then
      raise exception 'This batch has no journals, so there is nothing to mark reviewed.' using errcode = '23514';
    end if;
    if v_unbalanced > 0 then
      raise exception '% journal(s) in this batch do not balance. Flag the batch instead; correct it with a reversal or an adjusting journal.', v_unbalanced using errcode = '23514';
    end if;
    if v_debit <> v_credit then
      raise exception 'The batch debits and credits differ by %. Flag the batch instead.', (v_debit - v_credit) using errcode = '23514';
    end if;
    select r.outcome into v_latest from mfin.posting_batch_review r
    where r.batch_id = p_batch_id and r.organization_id = v_org order by r.reviewed_at desc, r.id desc limit 1;
    if v_latest = 'REVIEWED' then
      raise exception 'This batch is already marked reviewed.' using errcode = '23505';
    end if;
  end if;

  insert into mfin.posting_batch_review (batch_id, organization_id, outcome, note, rule_applied, reviewed_by)
  values (p_batch_id, v_org, v_outcome, p_note, 'reviewer_not_sole_creator+balanced_batch', v_actor)
  returning id into v_id;

  return v_id;
end;
$function$;

-- ============================================================================
-- PART 4 — The list/detail JSON: ADDITIVE keys only (difference, reviewState).
-- Every key the existing screen and gateway read is reproduced unchanged.
-- ============================================================================
create or replace function mfin.fn_mfin_posting_batch_json(p_id uuid)
returns jsonb
language sql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
  select jsonb_build_object(
    'id', pb.id, 'organizationId', pb.organization_id, 'accountingBookId', pb.accounting_book_id,
    'accountingBookLabel', ab.book_code, 'batchNumber', pb.batch_number, 'batchDate', pb.batch_date,
    'sourceModuleCode', pb.source_module_code, 'status', pb.status_code, 'postedAt', pb.posted_at,
    'postedBy', admin.fn_display_name_for(pb.posted_by, pb.organization_id),
    'entryCount', (select count(*) from mfin.journal_entry je where je.posting_batch_id = pb.id and je.status = 'ACTIVE'),
    'totalDebit', coalesce((select sum(l.debit_amount) from mfin.journal_entry je join mfin.journal_entry_line l on l.journal_entry_id = je.id
                            where je.posting_batch_id = pb.id and je.status = 'ACTIVE' and l.status = 'ACTIVE'), 0),
    'totalCredit', coalesce((select sum(l.credit_amount) from mfin.journal_entry je join mfin.journal_entry_line l on l.journal_entry_id = je.id
                             where je.posting_batch_id = pb.id and je.status = 'ACTIVE' and l.status = 'ACTIVE'), 0),
    'difference', coalesce((select sum(l.debit_amount - l.credit_amount) from mfin.journal_entry je join mfin.journal_entry_line l on l.journal_entry_id = je.id
                            where je.posting_batch_id = pb.id and je.status = 'ACTIVE' and l.status = 'ACTIVE'), 0),
    'reviewState', coalesce((select r.outcome from mfin.posting_batch_review r
                             where r.batch_id = pb.id order by r.reviewed_at desc, r.id desc limit 1), 'PREPARED'))
  from mfin.posting_batch pb left join mfin.accounting_book ab on ab.id = pb.accounting_book_id
  where pb.id = p_id
$function$;

-- ============================================================================
-- PART 5 — Grants. authenticated only; never PUBLIC or anon.
-- ============================================================================
revoke all on function mfin.fn_mfin_batch_review_summary(uuid) from public, anon;
grant execute on function mfin.fn_mfin_batch_review_summary(uuid) to authenticated;

revoke all on function mfin.fn_mfin_review_posting_batch(uuid, text, text) from public, anon;
grant execute on function mfin.fn_mfin_review_posting_batch(uuid, text, text) to authenticated;

revoke all on function mfin.fn_mfin_posting_batch_json(uuid) from public, anon;
grant execute on function mfin.fn_mfin_posting_batch_json(uuid) to authenticated;

-- ============================================================================
-- PART 6 — Postcheck.
-- ============================================================================
do $$
declare v_def text;
begin
  if to_regprocedure('mfin.fn_mfin_batch_review_summary(uuid)') is null then
    raise exception 'JB01_POSTCHECK: the summary function was not created.';
  end if;
  select pg_get_functiondef('mfin.fn_mfin_review_posting_batch(uuid,text,text)'::regprocedure) into v_def;
  if v_def not like '%balanced_batch%' or v_def not like '%fn_session_must_change_password%' then
    raise exception 'JB01_POSTCHECK: the review function does not carry the new gate.';
  end if;
  select pg_get_functiondef('mfin.fn_mfin_posting_batch_json(uuid)'::regprocedure) into v_def;
  if v_def not like '%reviewState%' or v_def not like '%accountingBookLabel%' or v_def not like '%totalCredit%' then
    raise exception 'JB01_POSTCHECK: the batch JSON lost a key.';
  end if;
  if exists (select 1 from information_schema.routine_privileges
             where routine_schema = 'mfin'
               and routine_name in ('fn_mfin_batch_review_summary', 'fn_mfin_review_posting_batch', 'fn_mfin_posting_batch_json')
               and grantee in ('PUBLIC', 'anon') and privilege_type = 'EXECUTE') then
    raise exception 'JB01_POSTCHECK: PUBLIC or anon can still execute a batch-review function.';
  end if;
  raise notice 'JB-01 applied: summary function created, review gate and batch JSON replaced. No table, grant, journal or batch row was changed.';
end $$;

notify pgrst, 'reload schema';

commit;
