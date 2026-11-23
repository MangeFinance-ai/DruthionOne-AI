-- Druthion One / MFin Build Playbook C11 — bank reconciliation matching engine (P7B, first part).
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c11_01_matching_engine_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c11_01_matching_engine_VERIFY.sql
-- Rolled-back run on the C8 fixture: supabase/ats-adoption/mfin_c11_01_matching_engine_TEST.sql
--
-- ⚠️ SQL EDITOR: if it offers "Run and enable RLS", choose "Run without RLS". This file
--    creates no permanent table (the engine's working tables are session temp tables
--    created at call time), so there is nothing for that dialog to enable.
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
--
-- ============================================================================
-- WHAT THIS IS
-- ============================================================================
-- The first three P7B functions (docs/mfin-playbook/02_Build_Prompts.md, P7B
-- items 1, 3 and 9), on C7's live tables (mfin_p7a_01_bank_reconciliation):
--   fn_mfin_bank_recon_start(bank account, statement, period end [, auto-confirm level])
--       CREATE on MFIN_ACC_BANK_RECON. Creates one DRAFT bank_reconciliation.
--   fn_mfin_bank_recon_auto_match(reconciliation id)
--       UPDATE on MFIN_ACC_BANK_RECON. The deterministic one-to-one engine.
--   fn_mfin_bank_recon_summary(reconciliation id)
--       READ on MFIN_ACC_BANK_RECON. The balance proof.
-- No function here writes, posts or changes a journal (L7); PART 7 asserts the
-- journal tables' row counts are unchanged by this file. No tolerance, no
-- dispositions, no confirm/unconfirm, no submit/approve: those are later P7B items.
--
-- ============================================================================
-- THE ENGINE (locked decisions L3-L6, 01_Program_Charter_and_Locked_Decisions.md)
-- ============================================================================
-- Pools, rebuilt on every run:
--   Bank: lines of this reconciliation's statement, plus lines of EARLIER
--         statements of the same bank account (statement ended before this one
--         began), excluding any line with a CONFIRMED match anywhere.
--   GL:   mfin.v_bank_gl_line rows for this bank account, book and organization
--         with posting_date <= period end, any age, excluding any GL line with a
--         CONFIRMED match anywhere.
-- A candidate pair has exactly equal signed amounts (tolerance 0.00, so same
-- sign). Rules run in order; a rule's unique pairs leave the pool before the
-- next rule runs:
--   R1 HIGH    a shared normalized reference token and |date diff| <= 10
--   R2 HIGH    same date
--   R3 MEDIUM  |date diff| <= 2
--   R4 LOW     description word overlap, any date, or the sole exact-amount
--              candidate both ways (L6: "description or unique amount")
-- A pair is made only if it is unique BOTH ways within the rule. Every other
-- candidate the rule saw is written as SUGGESTED, confidence LOW, and stays in
-- the pool. A unique pair is CONFIRMED when the reconciliation's
-- auto_confirm_level covers its confidence (HIGH_ONLY: HIGH; HIGH_AND_MEDIUM:
-- HIGH and MEDIUM; NONE: nothing), otherwise SUGGESTED at its rule's confidence.
-- R4 is never confirmed.
--
-- Reference tokens (fn_mfin_recon_ref_tokens, P7B item 3): lower-case; split on
-- anything not a letter or digit; keep tokens containing a digit; strip a
-- leading alphabetic prefix, then leading zeros; keep what is >= 4 characters.
-- So 'CHK 10455' gives {10455}; 'PAY000123' and 'INV000123' both give nothing
-- ('123' is too short), so they never collide; 'TESTREF-0001' gives nothing.
-- Bank side: reference + description. GL side: the receipt/payment reference,
-- the document number, and the journal and line descriptions.
--
-- Idempotent (P7B item 3): CONFIRMED rows are never touched (C7's trigger makes
-- them immutable). SUGGESTED rows this engine wrote (method AUTO) are recomputed:
-- a stale one is deleted, an identical one is kept, a new one is inserted. A
-- second run on unchanged data therefore inserts, deletes and logs nothing and
-- returns changed = false. An advisory lock on the bank account serializes runs.
-- C7's partial unique indexes (uq_mfin_recon_match_statement_line_confirmed,
-- uq_mfin_recon_match_gl_line_confirmed) are the final arbiter of "one CONFIRMED
-- match per statement line and per GL line"; PART 1 checks they exist.
--
-- Events: start and every auto-match run that changes something write one
-- bank_reconciliation_event (counts only, never a raw bank description, per
-- C7's comment on that table) and one mfin.audit_event. A run that changes
-- nothing writes neither, so "running twice changes nothing" holds literally.
-- The summary is a read and writes nothing.
--
-- Summary (L9): Difference = statement closing C + unmatched GL U_gl
-- - unmatched bank U_st - GL closing G. Outstanding GL items and unmatched bank
-- items are listed and totalled separately, never netted. submittable here
-- means only "difference is exactly 0.00"; the other submit gates (dispositions,
-- adjustments, continuity) arrive with fn_..._submit.
--
-- ============================================================================
-- ONE CHANGE TO A LIVE C7 OBJECT, FLAGGED
-- ============================================================================
-- C7's fn_mfin_guard_recon_match_alignment only lets a match reference a line
-- of the reconciliation's OWN statement. L4 (and P7B items 2-3) put unmatched
-- lines of earlier statements of the same account in the bank pool, so C7's
-- trigger would reject every carry-forward match. PART 2 replaces the function
-- with C7's body plus exactly one changed check: same bank account, and either
-- this statement or one that ended before it began. Everything else in the body
-- is byte-for-byte C7's. The preflight pins the live body by md5(prosrc)
-- (C7: 422a42a2b592463472d8c4e8c064a435; after this file:
-- 25a939b0d98191a586dfe4f2eb9558b6) and the rollback restores C7's body exactly.
-- fn_mfin_guard_recon_adjustment_alignment keeps C7's own-statement rule
-- (adjustments are not part of C11).
--
-- ============================================================================
-- DECISIONS (flagged for the owner)
-- ============================================================================
--   D1  start validates what the playbook calls RCN-001 (exactly one active
--       PRIMARY book for the entity), RCN-003 (GL account reconciliation_required
--       and not a control account), RCN-004 (opening + sum of lines = closing)
--       and RCN-011 (bank currency = book functional currency), with those codes
--       in the message. RCN-002 (opening = last approved closing, or an
--       attestation) is NOT checked here; it belongs to submit. The codes are
--       not yet rows in mfin.business_error.
--   D2  "Already open" = a DRAFT or SUBMITTED reconciliation for the same bank
--       account and period end. Also refused: any DRAFT/SUBMITTED/APPROVED
--       reconciliation of the same statement (C7's unique index), and an
--       APPROVED one for the account and period end.
--   D3  period end must be on or after the statement's period_to.
--   D4  bank_statement_line.status (UNMATCHED / MATCHED / IGNORED, from the
--       statement screen) is neither read nor written: the reconciliation's own
--       match rows are the record. Syncing it is a later decision.
--
-- Schema: mfin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight. C7 and C8 must be live.
-- ============================================================================
do $$
declare v_missing text; v_md5 text; v_count int;
begin
  -- C7 objects.
  select string_agg(t, ', ') into v_missing
  from unnest(array['bank_reconciliation', 'bank_reconciliation_match', 'bank_reconciliation_adjustment',
                    'bank_reconciliation_event', 'v_bank_gl_line']) t
  where to_regclass('mfin.' || t) is null;
  if v_missing is not null then raise exception 'C11 preflight: C7 object(s) missing: mfin.%. Nothing was changed.', v_missing; end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'MFIN_ACC_BANK_RECON' and status = true) then
    raise exception 'C11 preflight: MFIN_ACC_BANK_RECON (C7) is not registered. Nothing was changed.';
  end if;
  select string_agg(i, ', ') into v_missing
  from unnest(array['uq_mfin_recon_match_statement_line_confirmed', 'uq_mfin_recon_match_gl_line_confirmed']) i
  where not exists (select 1 from pg_indexes x where x.schemaname = 'mfin' and x.indexname = i
                    and x.indexdef ilike 'CREATE UNIQUE INDEX%' and x.indexdef ilike '%WHERE (status = ''CONFIRMED''::text)%');
  if v_missing is not null then raise exception 'C11 preflight: C7 partial unique index(es) missing or changed: %. Nothing was changed.', v_missing; end if;

  select md5(p.prosrc) into v_md5 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin' and p.proname = 'fn_mfin_guard_recon_match_alignment';
  if v_md5 = '25a939b0d98191a586dfe4f2eb9558b6' then
    raise exception 'C11 preflight: fn_mfin_guard_recon_match_alignment already has the C11 body. Nothing was changed.';
  end if;
  if v_md5 is distinct from '422a42a2b592463472d8c4e8c064a435' then
    raise exception 'C11 preflight (drift): live fn_mfin_guard_recon_match_alignment body (md5 %) is not C7''s (422a42a2b592463472d8c4e8c064a435). Nothing was changed.', v_md5;
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                 where n.nspname = 'mfin' and p.proname = 'fn_mfin_assert_tenant_fk' and p.prosrc like '%''journal entry line''%') then
    raise exception 'C11 preflight: fn_mfin_assert_tenant_fk has no journal entry line branch (C7 PART 0). Nothing was changed.';
  end if;

  -- C8 fixture.
  if not exists (select 1 from mfin.bank_account where id = '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0001' and organization_id = 180)
     or not exists (select 1 from mfin.bank_statement where id = '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0002' and bank_account_id = '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0001')
     or (select count(*) from mfin.bank_statement_line where statement_id = '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0002') <> 4 then
    raise exception 'C11 preflight: the C8 fixture (bank account ...0001, statement ...0002 with 4 lines, org 180) is not live. Nothing was changed.';
  end if;

  -- Not already applied.
  select string_agg(f, ', ') into v_missing
  from unnest(array['fn_mfin_bank_recon_start', 'fn_mfin_bank_recon_auto_match', 'fn_mfin_bank_recon_summary',
                    'fn_mfin_recon_ref_tokens', 'fn_mfin_recon_words']) f
  where exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = f);
  if v_missing is not null then raise exception 'C11 preflight: function(s) already exist: %. Nothing was changed.', v_missing; end if;

  -- Helpers.
  select string_agg(f, ', ') into v_missing
  from unnest(array['fn_mfin_read_org', 'fn_mfin_write_org', 'fn_mfin_log_audit_event']) f
  where not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = f);
  if v_missing is not null then raise exception 'C11 preflight: helper(s) not found: mfin.%. Nothing was changed.', v_missing; end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'admin' and p.proname = 'fn_session_must_change_password') then
    raise exception 'C11 preflight: admin.fn_session_must_change_password not found. Nothing was changed.';
  end if;

  -- Every column the functions read (plpgsql only finds a wrong name at call time).
  select string_agg(e.t || '.' || e.c, ', ' order by e.t, e.c) into v_missing
  from (values
    ('bank_account', 'id'), ('bank_account', 'organization_id'), ('bank_account', 'legal_entity_id'), ('bank_account', 'owner_type'),
    ('bank_account', 'gl_account_id'), ('bank_account', 'currency_code'), ('bank_account', 'status'),
    ('account', 'id'), ('account', 'reconciliation_required'), ('account', 'control_account'),
    ('accounting_book', 'id'), ('accounting_book', 'organization_id'), ('accounting_book', 'legal_entity_id'),
    ('accounting_book', 'book_type'), ('accounting_book', 'status'), ('accounting_book', 'functional_currency_code'),
    ('bank_statement', 'id'), ('bank_statement', 'organization_id'), ('bank_statement', 'bank_account_id'),
    ('bank_statement', 'period_from'), ('bank_statement', 'period_to'), ('bank_statement', 'opening_balance'), ('bank_statement', 'closing_balance'),
    ('bank_statement_line', 'id'), ('bank_statement_line', 'statement_id'), ('bank_statement_line', 'line_number'),
    ('bank_statement_line', 'posting_date'), ('bank_statement_line', 'amount'), ('bank_statement_line', 'description'), ('bank_statement_line', 'reference'),
    ('journal_entry', 'id'), ('journal_entry', 'description'), ('journal_entry_line', 'id'), ('journal_entry_line', 'description'),
    ('v_bank_gl_line', 'journal_entry_line_id'), ('v_bank_gl_line', 'journal_entry_id'), ('v_bank_gl_line', 'organization_id'),
    ('v_bank_gl_line', 'accounting_book_id'), ('v_bank_gl_line', 'bank_account_id'), ('v_bank_gl_line', 'journal_number'),
    ('v_bank_gl_line', 'posting_date'), ('v_bank_gl_line', 'signed_amount'), ('v_bank_gl_line', 'source_document_type'),
    ('v_bank_gl_line', 'source_document_id'), ('v_bank_gl_line', 'document_number'), ('v_bank_gl_line', 'reference')
  ) as e(t, c)
  where not exists (select 1 from information_schema.columns ic where ic.table_schema = 'mfin' and ic.table_name = e.t and ic.column_name = e.c);
  if v_missing is not null then raise exception 'C11 preflight (schema drift): column(s) not found: %. Nothing was changed.', v_missing; end if;

  -- Baseline for PART 7's "no journal rows created or changed" assertion.
  perform set_config('c11.journal_baseline',
    (select count(*) from mfin.journal_entry)::text || '/' || (select count(*) from mfin.journal_entry_line)::text
      || '/' || coalesce((select max(updated_at)::text from mfin.journal_entry), ''), true);
end $$;

-- ============================================================================
-- PART 2 — C7's match-alignment trigger, carry-forward allowed (see header).
-- ============================================================================
create or replace function mfin.fn_mfin_guard_recon_match_alignment()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_recon mfin.bank_reconciliation;
begin
  select * into v_recon from mfin.bank_reconciliation where id = new.reconciliation_id;
  if v_recon.id is null then
    raise exception 'Unknown reconciliation.' using errcode = 'foreign_key_violation';
  end if;
  new.organization_id := v_recon.organization_id;

  perform mfin.fn_mfin_assert_tenant_fk(v_recon.organization_id, 'bank statement line', new.statement_line_id);
  -- C11 (locked decision L4, carry-forward): the bank pool is this statement plus
  -- still-unmatched lines from EARLIER statements of the same bank account. Same
  -- account is required; "earlier" means the line's statement ended before this
  -- reconciliation's statement began. fn_mfin_bank_recon_auto_match builds its pool
  -- with exactly this predicate. (C7 allowed only this reconciliation's own statement.)
  if not exists (
    select 1 from mfin.bank_statement_line bsl
    join mfin.bank_statement bs on bs.id = bsl.statement_id
    join mfin.bank_statement cur on cur.id = v_recon.statement_id
    where bsl.id = new.statement_line_id
      and bs.bank_account_id = v_recon.bank_account_id
      and (bs.id = cur.id or bs.period_to < cur.period_from)
  ) then
    raise exception 'That statement line is not on this reconciliation''s statement or an earlier statement of the same bank account.' using errcode = '42501';
  end if;

  if new.gl_line_id is not null then
    perform mfin.fn_mfin_assert_tenant_fk(v_recon.organization_id, 'journal entry line', new.gl_line_id);
    if not exists (
      select 1 from mfin.journal_entry_line jel
      join mfin.journal_entry je on je.id = jel.journal_entry_id
      where jel.id = new.gl_line_id and je.organization_id = v_recon.organization_id and je.accounting_book_id = v_recon.accounting_book_id
    ) then
      raise exception 'That GL line does not belong to this reconciliation''s organization/book.' using errcode = '42501';
    end if;
  end if;

  return new;
end;
$function$;

-- ============================================================================
-- PART 3 — Normalizers. Internal: pure, not executable by clients.
-- ============================================================================
create or replace function mfin.fn_mfin_recon_ref_tokens(p_text text)
returns text[]
language sql
immutable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
  select coalesce(array_agg(distinct t order by t), '{}'::text[])
  from (
    select ltrim(regexp_replace(tok, '^[a-z]+', ''), '0') as t
    from regexp_split_to_table(lower(coalesce(p_text, '')), '[^a-z0-9]+') as tok
    where tok ~ '[0-9]'
  ) x
  where length(t) >= 4;
$function$;

create or replace function mfin.fn_mfin_recon_words(p_text text)
returns text[]
language sql
immutable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
  select coalesce(array_agg(distinct w order by w), '{}'::text[])
  from regexp_split_to_table(lower(coalesce(p_text, '')), '[^a-z]+') as w
  where length(w) >= 4
    and w <> all (array['from', 'with', 'into', 'this', 'that', 'your', 'paid', 'payment', 'payments', 'receipt',
                        'receipts', 'transfer', 'deposit', 'credit', 'debit', 'bank', 'account', 'neft', 'imps',
                        'rtgs', 'cheque', 'check', 'wire', 'online', 'charges', 'charge', 'side', 'line', 'statement']);
$function$;

-- ⚠️ Pure functions of their argument: no data, no caller context. Not granted to anyone,
-- so the org / password / privilege rechecks the client-callable functions carry do not apply.
revoke all on function mfin.fn_mfin_recon_ref_tokens(text) from public, anon, authenticated;
revoke all on function mfin.fn_mfin_recon_words(text) from public, anon, authenticated;

-- ============================================================================
-- PART 4 — fn_mfin_bank_recon_start.
-- ============================================================================
create or replace function mfin.fn_mfin_bank_recon_start(
  p_bank_account_id   uuid,
  p_statement_id      uuid,
  p_period_end        date,
  p_auto_confirm_level text default 'HIGH_ONLY'
)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_actor uuid := auth.uid();
  v_ba record;
  v_st record;
  v_book uuid;
  v_book_ccy text;
  v_book_count int;
  v_sum numeric;
  v_prior uuid;
  v_id uuid;
begin
  -- Authenticated, active app user, active organization, CREATE on MFIN_ACC_BANK_RECON.
  v_org := mfin.fn_mfin_write_org('MFIN_ACC_BANK_RECON', 'CREATE');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  if p_bank_account_id is null or p_statement_id is null or p_period_end is null then
    raise exception 'A bank account, a statement and a period end are required.' using errcode = 'null_value_not_allowed';
  end if;
  if coalesce(p_auto_confirm_level, '') not in ('NONE', 'HIGH_ONLY', 'HIGH_AND_MEDIUM') then
    raise exception 'auto_confirm_level must be NONE, HIGH_ONLY or HIGH_AND_MEDIUM.' using errcode = '23514';
  end if;

  select ba.id, ba.organization_id, ba.legal_entity_id, ba.owner_type, ba.status, ba.currency_code,
         a.reconciliation_required, a.control_account
    into v_ba
  from mfin.bank_account ba left join mfin.account a on a.id = ba.gl_account_id
  where ba.id = p_bank_account_id;
  if v_ba.id is null or v_ba.organization_id <> v_org then
    raise exception 'That bank account does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if v_ba.owner_type <> 'ORGANIZATION' or v_ba.status <> 'ACTIVE' then
    raise exception 'Only an active company bank account can be reconciled.' using errcode = '23514';
  end if;
  if v_ba.reconciliation_required is not true or v_ba.control_account is not false then
    raise exception 'RCN-003: this bank account''s GL account is not set up for reconciliation (it must require reconciliation and must not be a control account).' using errcode = '23514';
  end if;

  select count(*), min(ab.id::text)::uuid, min(ab.functional_currency_code) into v_book_count, v_book, v_book_ccy
  from mfin.accounting_book ab
  where ab.organization_id = v_org and ab.legal_entity_id = v_ba.legal_entity_id and ab.book_type = 'PRIMARY' and ab.status = 'ACTIVE';
  if v_book_count <> 1 then
    raise exception 'RCN-001: the bank account''s legal entity has % active PRIMARY books; exactly one is required.', v_book_count using errcode = '23514';
  end if;
  if v_ba.currency_code is distinct from v_book_ccy then
    raise exception 'RCN-011: the bank account is in % but the book''s functional currency is %.', v_ba.currency_code, v_book_ccy using errcode = '23514';
  end if;

  select bs.id, bs.organization_id, bs.bank_account_id, bs.period_from, bs.period_to, bs.opening_balance, bs.closing_balance
    into v_st
  from mfin.bank_statement bs where bs.id = p_statement_id;
  if v_st.id is null or v_st.organization_id <> v_org or v_st.bank_account_id <> p_bank_account_id then
    raise exception 'That statement does not belong to this bank account in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if p_period_end < v_st.period_to then
    raise exception 'The period end % is before the statement''s last day %.', p_period_end, v_st.period_to using errcode = 'invalid_parameter_value';
  end if;
  select coalesce(sum(l.amount), 0) into v_sum from mfin.bank_statement_line l where l.statement_id = p_statement_id;
  if v_st.opening_balance is null or v_st.closing_balance is null or v_st.opening_balance + v_sum <> v_st.closing_balance then
    raise exception 'RCN-004: the statement does not add up: opening % + lines % <> closing %.', v_st.opening_balance, v_sum, v_st.closing_balance using errcode = '23514';
  end if;

  if exists (select 1 from mfin.bank_reconciliation r where r.bank_account_id = p_bank_account_id
             and r.period_end = p_period_end and r.status in ('DRAFT', 'SUBMITTED')) then
    raise exception 'A reconciliation is already open for this bank account and period end.' using errcode = '23505';
  end if;
  if exists (select 1 from mfin.bank_reconciliation r where r.statement_id = p_statement_id and r.status in ('DRAFT', 'SUBMITTED', 'APPROVED')) then
    raise exception 'This statement already has a reconciliation in progress or approved.' using errcode = '23505';
  end if;
  if exists (select 1 from mfin.bank_reconciliation r where r.bank_account_id = p_bank_account_id
             and r.period_end = p_period_end and r.status = 'APPROVED') then
    raise exception 'This bank account and period end are already reconciled and approved.' using errcode = '23505';
  end if;

  select r.id into v_prior from mfin.bank_reconciliation r
  where r.bank_account_id = p_bank_account_id and r.status = 'APPROVED' and r.period_end < p_period_end
  order by r.period_end desc limit 1;

  insert into mfin.bank_reconciliation (organization_id, legal_entity_id, accounting_book_id, bank_account_id, statement_id,
                                        period_start, period_end, status, statement_opening, statement_closing,
                                        auto_confirm_level, prior_reconciliation_id, prepared_by, created_by, updated_by)
  values (v_org, v_ba.legal_entity_id, v_book, p_bank_account_id, p_statement_id,
          v_st.period_from, p_period_end, 'DRAFT', v_st.opening_balance, v_st.closing_balance,
          p_auto_confirm_level, v_prior, v_actor, v_actor, v_actor)
  returning id into v_id;

  insert into mfin.bank_reconciliation_event (organization_id, reconciliation_id, action, actor, payload)
  values (v_org, v_id, 'STARTED', v_actor, jsonb_build_object('statementId', p_statement_id, 'periodEnd', p_period_end,
          'autoConfirmLevel', p_auto_confirm_level, 'priorReconciliationId', v_prior));
  perform mfin.fn_mfin_log_audit_event('BANK_RECON_STARTED', 'bank_reconciliation', v_id,
    jsonb_build_object('bankAccountId', p_bank_account_id, 'statementId', p_statement_id, 'periodEnd', p_period_end));

  return jsonb_build_object('reconciliationId', v_id, 'status', 'DRAFT', 'bankAccountId', p_bank_account_id,
                            'statementId', p_statement_id, 'periodStart', v_st.period_from, 'periodEnd', p_period_end,
                            'autoConfirmLevel', p_auto_confirm_level, 'priorReconciliationId', v_prior,
                            'accountingBookId', v_book);
end;
$function$;

-- ============================================================================
-- PART 5 — fn_mfin_bank_recon_auto_match.
-- ============================================================================
create or replace function mfin.fn_mfin_bank_recon_auto_match(p_reconciliation_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_actor uuid := auth.uid();
  v_r mfin.bank_reconciliation;
  v_cur record;
  v_rule text;
  v_conf text;
  v_confirm text[];
  v_removed int := 0;
  v_new_suggested int := 0;
  v_new_confirmed int := 0;
  v_by_rule jsonb;
  v_matches jsonb;
begin
  -- Authenticated, active app user, active organization, UPDATE on MFIN_ACC_BANK_RECON.
  v_org := mfin.fn_mfin_write_org('MFIN_ACC_BANK_RECON', 'UPDATE');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;

  select * into v_r from mfin.bank_reconciliation where id = p_reconciliation_id for update;
  if v_r.id is null or v_r.organization_id <> v_org then
    raise exception 'That reconciliation does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if v_r.status <> 'DRAFT' then
    raise exception 'Only a DRAFT reconciliation can be matched (this one is %).', v_r.status using errcode = '23514';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('mfin.bank_recon:' || v_r.bank_account_id::text, 0));
  select bs.id, bs.period_from into v_cur from mfin.bank_statement bs where bs.id = v_r.statement_id;

  v_confirm := case v_r.auto_confirm_level
                 when 'HIGH_ONLY' then array['HIGH']
                 when 'HIGH_AND_MEDIUM' then array['HIGH', 'MEDIUM']
                 else array[]::text[] end;

  drop table if exists pg_temp.c11_bank_pool;
  drop table if exists pg_temp.c11_gl_pool;
  drop table if exists pg_temp.c11_desired;
  drop table if exists pg_temp.c11_step;

  -- Bank pool: this statement plus earlier statements of the same account; the same
  -- predicate fn_mfin_guard_recon_match_alignment enforces.
  create temp table c11_bank_pool on commit drop as
  select bsl.id, bsl.posting_date as d, bsl.amount as amt,
         mfin.fn_mfin_recon_ref_tokens(coalesce(bsl.reference, '') || ' ' || coalesce(bsl.description, '')) as toks,
         mfin.fn_mfin_recon_words(bsl.description) as words,
         false as taken
  from mfin.bank_statement_line bsl
  join mfin.bank_statement bs on bs.id = bsl.statement_id
  where bs.organization_id = v_org and bs.bank_account_id = v_r.bank_account_id
    and (bs.id = v_cur.id or bs.period_to < v_cur.period_from)
    and not exists (select 1 from mfin.bank_reconciliation_match m where m.statement_line_id = bsl.id and m.status = 'CONFIRMED');

  -- GL pool: posted bank-GL lines on or before period end, any age, not yet confirmed.
  create temp table c11_gl_pool on commit drop as
  select v.journal_entry_line_id as id, v.journal_entry_id, v.posting_date as d, v.signed_amount as amt,
         case v.source_document_type when 'AR_RECEIPT' then 'RECEIPT' when 'AP_PAYMENT' then 'PAYMENT' else 'JOURNAL' end as source_type,
         case when v.source_document_type in ('AR_RECEIPT', 'AP_PAYMENT') then v.source_document_id else v.journal_entry_id end as source_id,
         mfin.fn_mfin_recon_ref_tokens(concat_ws(' ', v.reference, v.document_number, je.description, jel.description)) as toks,
         mfin.fn_mfin_recon_words(concat_ws(' ', je.description, jel.description)) as words,
         false as taken
  from mfin.v_bank_gl_line v
  join mfin.journal_entry je on je.id = v.journal_entry_id
  join mfin.journal_entry_line jel on jel.id = v.journal_entry_line_id
  where v.organization_id = v_org and v.bank_account_id = v_r.bank_account_id and v.accounting_book_id = v_r.accounting_book_id
    and v.posting_date <= v_r.period_end and v.signed_amount <> 0
    and not exists (select 1 from mfin.bank_reconciliation_match m where m.gl_line_id = v.journal_entry_line_id and m.status = 'CONFIRMED');

  create temp table c11_desired (
    statement_line_id uuid, gl_line_id uuid, rule_code text, confidence text, status text,
    statement_amount numeric, gl_amount numeric, source_type text, source_id uuid
  ) on commit drop;
  create temp table c11_step (bid uuid, gid uuid, is_unique boolean) on commit drop;

  foreach v_rule in array array['R1', 'R2', 'R3', 'R4'] loop
    v_conf := case v_rule when 'R3' then 'MEDIUM' when 'R4' then 'LOW' else 'HIGH' end;

    with cand as (
      select b.id as bid, g.id as gid
      from pg_temp.c11_bank_pool b
      join pg_temp.c11_gl_pool g on g.amt = b.amt
      where not b.taken and not g.taken
        and case v_rule
              when 'R1' then b.toks && g.toks and abs(b.d - g.d) <= 10
              when 'R2' then b.d = g.d
              when 'R3' then abs(b.d - g.d) <= 2
              else (b.words && g.words)
                   or ((select count(*) from pg_temp.c11_gl_pool g2 where not g2.taken and g2.amt = b.amt) = 1
                       and (select count(*) from pg_temp.c11_bank_pool b2 where not b2.taken and b2.amt = g.amt) = 1)
            end
    ),
    rated as (
      select c.bid, c.gid,
             (count(*) over (partition by c.bid)) = 1 and (count(*) over (partition by c.gid)) = 1 as is_unique
      from cand c
    )
    insert into pg_temp.c11_step select r.bid, r.gid, r.is_unique from rated r;

    -- A unique pair supersedes an earlier rule's ambiguous (LOW) suggestion for the same pair.
    delete from pg_temp.c11_desired d
    using pg_temp.c11_step s
    where s.is_unique and d.statement_line_id = s.bid and d.gl_line_id = s.gid;

    insert into pg_temp.c11_desired
    select s.bid, s.gid, v_rule,
           case when s.is_unique then v_conf else 'LOW' end,
           case when s.is_unique and v_conf = any (v_confirm) and v_rule <> 'R4' then 'CONFIRMED' else 'SUGGESTED' end,
           b.amt, g.amt, g.source_type, g.source_id
    from pg_temp.c11_step s
    join pg_temp.c11_bank_pool b on b.id = s.bid
    join pg_temp.c11_gl_pool g on g.id = s.gid
    where not exists (select 1 from pg_temp.c11_desired d where d.statement_line_id = s.bid and d.gl_line_id = s.gid);

    -- A rule's unique pairs leave the pool; its ambiguous candidates stay for the next rule.
    update pg_temp.c11_bank_pool b set taken = true from pg_temp.c11_step s where s.is_unique and s.bid = b.id;
    update pg_temp.c11_gl_pool g set taken = true from pg_temp.c11_step s where s.is_unique and s.gid = g.id;
    -- Once a line is paired, any ambiguous suggestion still naming it is moot.
    delete from pg_temp.c11_desired d
    where d.confidence = 'LOW' and d.rule_code <> 'R4'
      and (exists (select 1 from pg_temp.c11_step s where s.is_unique and s.bid = d.statement_line_id and s.gid <> d.gl_line_id)
           or exists (select 1 from pg_temp.c11_step s where s.is_unique and s.gid = d.gl_line_id and s.bid <> d.statement_line_id));
    truncate pg_temp.c11_step;
  end loop;

  -- Stale AUTO suggestions go; identical ones stay; CONFIRMED rows are never touched.
  with gone as (
    delete from mfin.bank_reconciliation_match m
    where m.reconciliation_id = v_r.id and m.method = 'AUTO' and m.status = 'SUGGESTED'
      and not exists (select 1 from pg_temp.c11_desired d
                      where d.status = 'SUGGESTED' and d.statement_line_id = m.statement_line_id and d.gl_line_id = m.gl_line_id
                        and d.rule_code = m.rule_code and d.confidence = m.confidence)
    returning 1
  )
  select count(*) into v_removed from gone;

  with ins as (
    insert into mfin.bank_reconciliation_match (organization_id, reconciliation_id, statement_line_id, gl_line_id, source_type, source_id,
                                                method, rule_code, confidence, status, statement_amount, gl_amount, created_by, updated_by)
    select v_org, v_r.id, d.statement_line_id, d.gl_line_id, d.source_type, d.source_id,
           'AUTO', d.rule_code, d.confidence, 'SUGGESTED', d.statement_amount, d.gl_amount, v_actor, v_actor
    from pg_temp.c11_desired d
    where d.status = 'SUGGESTED'
      and not exists (select 1 from mfin.bank_reconciliation_match m
                      where m.reconciliation_id = v_r.id and m.method = 'AUTO' and m.status = 'SUGGESTED'
                        and m.statement_line_id = d.statement_line_id and m.gl_line_id = d.gl_line_id
                        and m.rule_code = d.rule_code and m.confidence = d.confidence)
    returning 1
  )
  select count(*) into v_new_suggested from ins;

  with ins as (
    insert into mfin.bank_reconciliation_match (organization_id, reconciliation_id, statement_line_id, gl_line_id, source_type, source_id,
                                                method, rule_code, confidence, status, confirmed_by, confirmed_at,
                                                statement_amount, gl_amount, created_by, updated_by)
    select v_org, v_r.id, d.statement_line_id, d.gl_line_id, d.source_type, d.source_id,
           'AUTO', d.rule_code, d.confidence, 'CONFIRMED', v_actor, now(), d.statement_amount, d.gl_amount, v_actor, v_actor
    from pg_temp.c11_desired d
    where d.status = 'CONFIRMED'
    returning 1
  )
  select count(*) into v_new_confirmed from ins;

  select coalesce(jsonb_object_agg(x.k, x.n), '{}'::jsonb) into v_by_rule
  from (select d.rule_code || '_' || d.status as k, count(*) as n from pg_temp.c11_desired d group by 1) x;

  if v_removed + v_new_suggested + v_new_confirmed > 0 then
    update mfin.bank_reconciliation set updated_at = now(), updated_by = v_actor where id = v_r.id;
    insert into mfin.bank_reconciliation_event (organization_id, reconciliation_id, action, actor, payload)
    values (v_org, v_r.id, 'AUTO_MATCHED', v_actor, jsonb_build_object(
      'autoConfirmLevel', v_r.auto_confirm_level, 'confirmed', v_new_confirmed, 'suggestedAdded', v_new_suggested,
      'suggestedRemoved', v_removed, 'byRule', v_by_rule));
    perform mfin.fn_mfin_log_audit_event('BANK_RECON_AUTO_MATCHED', 'bank_reconciliation', v_r.id,
      jsonb_build_object('confirmed', v_new_confirmed, 'suggestedAdded', v_new_suggested, 'suggestedRemoved', v_removed));
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'matchId', m.id, 'statementLineId', m.statement_line_id, 'glLineId', m.gl_line_id, 'ruleCode', m.rule_code,
           'confidence', m.confidence, 'status', m.status, 'amount', m.statement_amount)
         order by m.status, m.rule_code, m.statement_amount, m.id), '[]'::jsonb)
    into v_matches
  from mfin.bank_reconciliation_match m
  where m.reconciliation_id = v_r.id and m.status in ('CONFIRMED', 'SUGGESTED');

  return jsonb_build_object(
    'reconciliationId', v_r.id, 'autoConfirmLevel', v_r.auto_confirm_level,
    'changed', (v_removed + v_new_suggested + v_new_confirmed) > 0,
    'confirmedThisRun', v_new_confirmed, 'suggestedAdded', v_new_suggested, 'suggestedRemoved', v_removed,
    'byRule', v_by_rule, 'matches', v_matches);
end;
$function$;

-- ============================================================================
-- PART 6 — fn_mfin_bank_recon_summary.
-- ============================================================================
create or replace function mfin.fn_mfin_bank_recon_summary(p_reconciliation_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_r mfin.bank_reconciliation;
  v_cur record;
  v_g numeric;
  v_u_gl numeric;
  v_u_st numeric;
  v_gl_items jsonb;
  v_st_items jsonb;
  v_counts jsonb;
  v_diff numeric;
begin
  -- Authenticated, active app user, active organization, READ on MFIN_ACC_BANK_RECON.
  v_org := mfin.fn_mfin_read_org('MFIN_ACC_BANK_RECON');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;

  select * into v_r from mfin.bank_reconciliation where id = p_reconciliation_id;
  if v_r.id is null or v_r.organization_id <> v_org then
    raise exception 'That reconciliation does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  select bs.id, bs.period_from into v_cur from mfin.bank_statement bs where bs.id = v_r.statement_id;

  -- G: the GL balance at period end, the same arithmetic as fn_mfin_bank_gl_balance.
  select coalesce(sum(v.signed_amount), 0) into v_g
  from mfin.v_bank_gl_line v
  where v.organization_id = v_org and v.bank_account_id = v_r.bank_account_id
    and v.accounting_book_id = v_r.accounting_book_id and v.posting_date <= v_r.period_end;

  -- U_gl: GL lines in the pool with no CONFIRMED match (positive = deposits in transit,
  -- negative = outstanding payments).
  select coalesce(sum(v.signed_amount), 0),
         coalesce(jsonb_agg(jsonb_build_object('glLineId', v.journal_entry_line_id, 'journalEntryId', v.journal_entry_id,
                    'journalNumber', v.journal_number, 'date', v.posting_date, 'amount', v.signed_amount,
                    'reference', v.reference, 'documentNumber', v.document_number)
                  order by v.posting_date, v.journal_number, v.journal_entry_line_id), '[]'::jsonb)
    into v_u_gl, v_gl_items
  from mfin.v_bank_gl_line v
  where v.organization_id = v_org and v.bank_account_id = v_r.bank_account_id
    and v.accounting_book_id = v_r.accounting_book_id and v.posting_date <= v_r.period_end
    and not exists (select 1 from mfin.bank_reconciliation_match m where m.gl_line_id = v.journal_entry_line_id and m.status = 'CONFIRMED');

  -- U_st: bank-pool lines with no CONFIRMED match. Listed separately, never netted against U_gl.
  select coalesce(sum(bsl.amount), 0),
         coalesce(jsonb_agg(jsonb_build_object('statementLineId', bsl.id, 'statementId', bsl.statement_id,
                    'lineNumber', bsl.line_number, 'date', bsl.posting_date, 'amount', bsl.amount,
                    'reference', bsl.reference, 'description', bsl.description,
                    'carriedForward', bsl.statement_id <> v_r.statement_id)
                  order by bsl.posting_date, bsl.statement_id, bsl.line_number), '[]'::jsonb)
    into v_u_st, v_st_items
  from mfin.bank_statement_line bsl
  join mfin.bank_statement bs on bs.id = bsl.statement_id
  where bs.organization_id = v_org and bs.bank_account_id = v_r.bank_account_id
    and (bs.id = v_cur.id or bs.period_to < v_cur.period_from)
    and not exists (select 1 from mfin.bank_reconciliation_match m where m.statement_line_id = bsl.id and m.status = 'CONFIRMED');

  select coalesce(jsonb_object_agg(x.k, x.n), '{}'::jsonb) into v_counts
  from (select m.status || '_' || m.confidence as k, count(*) as n
        from mfin.bank_reconciliation_match m where m.reconciliation_id = v_r.id group by 1) x;

  v_diff := v_r.statement_closing + v_u_gl - v_u_st - v_g;

  return jsonb_build_object(
    'reconciliationId', v_r.id, 'status', v_r.status, 'bankAccountId', v_r.bank_account_id, 'statementId', v_r.statement_id,
    'periodStart', v_r.period_start, 'periodEnd', v_r.period_end, 'autoConfirmLevel', v_r.auto_confirm_level,
    'statementOpening', v_r.statement_opening, 'statementClosing', v_r.statement_closing,
    'glBalance', v_g,
    'outstandingGl', jsonb_build_object('total', v_u_gl, 'count', jsonb_array_length(v_gl_items), 'items', v_gl_items),
    'unmatchedBank', jsonb_build_object('total', v_u_st, 'count', jsonb_array_length(v_st_items), 'items', v_st_items),
    'formula', 'difference = statementClosing + outstandingGl.total - unmatchedBank.total - glBalance',
    'difference', v_diff,
    'differenceIsZero', v_diff = 0,
    'matchCounts', v_counts);
end;
$function$;

comment on function mfin.fn_mfin_bank_recon_start(uuid, uuid, date, text) is
  'C11: creates a DRAFT bank_reconciliation for one statement (CREATE on MFIN_ACC_BANK_RECON). Validates RCN-001/003/004/011; refuses if one is already open for the account and period end. No journals.';
comment on function mfin.fn_mfin_bank_recon_auto_match(uuid) is
  'C11: deterministic one-to-one matching (R1-R4, unique both ways, tolerance 0.00) of the bank pool against v_bank_gl_line (UPDATE on MFIN_ACC_BANK_RECON). Idempotent. No journals, dispositions or submit.';
comment on function mfin.fn_mfin_bank_recon_summary(uuid) is
  'C11: the balance proof (READ on MFIN_ACC_BANK_RECON): statement closing, GL balance, outstanding GL and unmatched bank items listed separately, difference = C + U_gl - U_st - G.';

revoke all on function mfin.fn_mfin_bank_recon_start(uuid, uuid, date, text) from public, anon;
revoke all on function mfin.fn_mfin_bank_recon_auto_match(uuid) from public, anon;
revoke all on function mfin.fn_mfin_bank_recon_summary(uuid) from public, anon;
grant execute on function mfin.fn_mfin_bank_recon_start(uuid, uuid, date, text) to authenticated;
grant execute on function mfin.fn_mfin_bank_recon_auto_match(uuid) to authenticated;
grant execute on function mfin.fn_mfin_bank_recon_summary(uuid) to authenticated;

-- ============================================================================
-- PART 7 — Closing assertions. Catalog reads and pure-function calls only;
-- nothing here calls a function that reads auth.uid().
-- ============================================================================
do $$
declare v_bad text; v_md5 text; v_count int;
begin
  -- No journal row created or changed by this file (L7).
  if (select count(*) from mfin.journal_entry)::text || '/' || (select count(*) from mfin.journal_entry_line)::text
       || '/' || coalesce((select max(updated_at)::text from mfin.journal_entry), '')
     <> current_setting('c11.journal_baseline') then
    raise exception 'Journal tables changed during C11.';
  end if;

  select md5(p.prosrc) into v_md5 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin' and p.proname = 'fn_mfin_guard_recon_match_alignment';
  if v_md5 is distinct from '25a939b0d98191a586dfe4f2eb9558b6' then
    raise exception 'fn_mfin_guard_recon_match_alignment body md5 is %, expected 25a939b0d98191a586dfe4f2eb9558b6.', v_md5;
  end if;
  if not exists (select 1 from pg_trigger t where t.tgname = 'trg_mfin_guard_recon_match_alignment' and t.tgrelid = 'mfin.bank_reconciliation_match'::regclass) then
    raise exception 'trg_mfin_guard_recon_match_alignment is no longer attached.';
  end if;

  -- Functions: SECURITY DEFINER, fixed search_path; the three RPCs for authenticated only, the normalizers for nobody.
  select string_agg(p.proname, ', ') into v_bad
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin'
    and p.proname in ('fn_mfin_bank_recon_start', 'fn_mfin_bank_recon_auto_match', 'fn_mfin_bank_recon_summary',
                      'fn_mfin_recon_ref_tokens', 'fn_mfin_recon_words')
    and (not p.prosecdef or not exists (select 1 from unnest(p.proconfig) c where c like 'search_path=%')
         or has_function_privilege('anon', p.oid, 'execute')
         or has_function_privilege('authenticated', p.oid, 'execute')
              <> (p.proname like 'fn_mfin_bank_recon_%'));
  if v_bad is not null then raise exception 'Function attributes or execute grants are wrong on: %.', v_bad; end if;
  select count(*) into v_count from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin' and p.proname in ('fn_mfin_bank_recon_start', 'fn_mfin_bank_recon_auto_match', 'fn_mfin_bank_recon_summary',
                                             'fn_mfin_recon_ref_tokens', 'fn_mfin_recon_words');
  if v_count <> 5 then raise exception 'Expected 5 C11 functions, found %.', v_count; end if;

  -- The normalizer behaves as documented (P7B: reference collisions).
  if mfin.fn_mfin_recon_ref_tokens('PAY000123') <> '{}'::text[] or mfin.fn_mfin_recon_ref_tokens('INV000123') <> '{}'::text[] then
    raise exception 'PAY000123 / INV000123 must yield no reference token.';
  end if;
  if mfin.fn_mfin_recon_ref_tokens('CHK 10455') <> array['10455'] or mfin.fn_mfin_recon_ref_tokens('WIRE-0088231 ref') <> array['88231'] then
    raise exception 'Reference tokens are not normalized as documented.';
  end if;
  if mfin.fn_mfin_recon_ref_tokens('TESTREF-0001') <> '{}'::text[] then
    raise exception 'TESTREF-0001 must yield no reference token.';
  end if;
  if mfin.fn_mfin_recon_words('Payment to ACME Supplies for March') <> array['acme', 'march', 'supplies'] then
    raise exception 'Description words are not extracted as documented: %.', mfin.fn_mfin_recon_words('Payment to ACME Supplies for March');
  end if;

  raise notice 'C11 applied: fn_mfin_bank_recon_start / _auto_match / _summary created; match-alignment trigger allows carry-forward; no journal rows touched.';
end $$;

notify pgrst, 'reload schema';

commit;
