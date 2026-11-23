-- Druthion One / MFin — C12: the rest of the bank reconciliation workflow (P7B items 4-13).
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c12_01_recon_workflow_PROPOSED_rollback.sql
-- Rolled-back end-to-end run: supabase/ats-adoption/mfin_c11_01_matching_engine_TEST.sql
--
-- ⚠️ SQL EDITOR: this file creates one table (mfin.bank_reconciliation_prestart_item) and
--    enables RLS on it itself. If the editor offers "Run and enable RLS", choose
--    "Run without RLS".
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. It writes no journal.
--
-- ============================================================================
-- WHAT IT ADDS (all on MFIN_ACC_BANK_RECON; DRAFT-only unless stated)
-- ============================================================================
--   fn_mfin_bank_recon_match(recon, statement line, gl line | pre-start item)     UPDATE  manual one-to-one CONFIRMED match
--   fn_mfin_bank_recon_confirm_suggestion(recon, match)                          UPDATE  SUGGESTED -> CONFIRMED
--   fn_mfin_bank_recon_unmatch(recon, match)                                     UPDATE  CONFIRMED -> REJECTED (row kept)
--   fn_mfin_bank_recon_set_exception(recon, line, disposition, note [, journal]) UPDATE  document an unmatched bank line
--   fn_mfin_bank_recon_clear_exception(recon, line)                              UPDATE
--   fn_mfin_bank_recon_add_prestart_item(recon, date, amount, reference, note)   UPDATE  first reconciliation only
--   fn_mfin_bank_recon_void_prestart_item(recon, item)                           UPDATE
--   fn_mfin_bank_recon_submit(recon [, expected version])                        UPDATE  DRAFT -> SUBMITTED
--   fn_mfin_bank_recon_approve(recon [, expected version])                       APPROVE SUBMITTED -> APPROVED, snapshot + SHA-256
--   fn_mfin_bank_recon_reject(recon, note [, expected version])                  APPROVE SUBMITTED -> DRAFT
--   fn_mfin_bank_recon_certificate(recon)                                        READ    approved snapshot, hash re-verified
-- Every change writes one bank_reconciliation_event and one mfin.audit_event. None
-- creates or changes a journal (L7); PART 9 asserts it.
--
-- ============================================================================
-- RULES
-- ============================================================================
-- Matching (L3-L5): one bank line to one book item, exactly equal signed amounts. The book
--   item is a posted bank-GL line from the reconciliation's GL pool, or a pre-start item.
--   "Already confirmed anywhere" -> RCN-009, and C7's partial unique indexes (plus a new
--   one for pre-start items) arbitrate any race. A manual match or a confirmed suggestion
--   removes the reconciliation's other suggestions naming either side.
-- Unmatch: CONFIRMED -> REJECTED, never a delete. C7's immutability trigger forbade any
--   change to a CONFIRMED row; it now allows exactly that transition, only while the
--   reconciliation is DRAFT and with no other column changed (PART 3).
-- Exceptions document an unmatched bank line of the pool: disposition, a required note, and
--   optionally an EXISTING posted journal of the same organization and book (never created
--   here). If that journal has an unmatched line on this bank account for the same amount,
--   the call is refused: the bank line must be MATCHED to it, so the book side is cleared
--   too. An exception does not remove the line from unmatched bank items: it stays in U_st
--   and in the difference, shown with its disposition. Only RCN-006 changes: it clears when
--   every unmatched bank line has a disposition. Exceptions never make a difference zero.
--   Dispositions: C7's six (TIMING, ADJUSTMENT_JOURNAL, NSF_REVERSAL, UNIDENTIFIED, DUPLICATE,
--   ERROR_AT_SOURCE) plus BANK_CHARGE, INTEREST, NSF_RETURN, ERROR_BANK (PART 2).
-- Pre-start items (first reconciliation only; dated on or before the baseline date
--   period_start - 1): book items that had not cleared the bank at the statement opening,
--   signed like GL (+ deposit in transit, - outstanding payment). The baseline check becomes
--     GL at baseline = statement opening + sum(active pre-start items)      (else RCN-010)
--   and each unmatched pre-start item is an outstanding book item (in U_gl) that the engine
--   and fn_..._match can pair with a bank line, in this or a later reconciliation.
-- Submit: difference exactly 0.00 and no gate (RCN-010, RCN-002, RCN-005, RCN-006). Writes
--   the header totals, freezes the reconciliation's match rows (PART 3), version + 1.
-- Approve / reject: APPROVE privilege. Maker-checker (L10, RCN-008): the approver may be
--   neither the preparer nor the submitter; the rejecter may not be the submitter. Checked
--   in the function before the privilege (so the caller learns the real reason) and by C7's
--   chk_mfin_bank_reconciliation_approver_distinct. Approve re-runs the summary (posted GL
--   can change while SUBMITTED) and needs it still at 0.00 with no gate.
-- Approval: canonical snapshot jsonb (jsonb's own key order is deterministic) hashed with
--   SHA-256 (fn_mfin_recon_snapshot_hash, the one hash both approve and certificate use);
--   bank_statement_line.status = 'MATCHED' for the lines of THIS statement with a CONFIRMED
--   match in this reconciliation (set just before approval, while the lines are still
--   editable). Carried-forward lines of earlier statements are not touched: their statements
--   may already be locked; the match record is authoritative. Once APPROVED, C7's triggers
--   (with C11b's fix) lock the statement and its lines and freeze the reconciliation row.
-- Concurrency: every mutating call takes the reconciliation row lock, then the per-account
--   advisory lock auto_match already uses (same order everywhere), re-checks the status
--   under the lock, and accepts an optional expected version (40001 on mismatch).
--
-- ============================================================================
-- CHANGED LIVE OBJECTS (fingerprint-pinned; the rollback restores each exactly)
-- ============================================================================
--   fn_mfin_guard_recon_match_immutable  C7   69800c04cd8587605c895f6c3eed8bba -> 1d0b609d96e8fb771c2dcf8f3f4d862e
--   fn_mfin_guard_recon_match_alignment  C11  25a939b0d98191a586dfe4f2eb9558b6 -> 8f30014268e3d5a6b058e7ff47b9880c
--   fn_mfin_bank_recon_auto_match        C11b 2e44b33427502d7fee2612b50255fdca -> c611c0f1a76e1cad0d8791826a75521e
--   fn_mfin_bank_recon_summary           C11b 3065ef2602cf7472efcad80ff3bc66dc -> f4ef478c9d98bc2a500554bb97e0f05b
--   mfin.bank_reconciliation_match: + prestart_item_id; constraint
--     chk_mfin_recon_match_confirmed_requires_gl now accepts a GL line OR a pre-start item;
--     bank_reconciliation_match_disposition_check widened (see Exceptions above).
-- What auto_match / summary gain: pre-start items in the GL pool / outstanding items; lines
--   with an exception stay out of auto-match; unmatched bank items show their disposition;
--   RCN-006 counts only undocumented lines; RCN-010 allows for pre-start items; the
--   'baseline' object gains prestartTotal / prestartItems. Everything else is unchanged.
--
-- Not here (flagged): bank_statement.status = 'RECONCILED' on approval (only the line status
-- was asked for); adjustment link/approve (C7's bank_reconciliation_adjustment) and the
-- RCN-002 attestation path; a certificate PDF.
--
-- Schema: mfin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight. C11b must be live.
-- ============================================================================
do $$
declare v_md5 text; v_missing text; v_def text;
begin
  select string_agg(x.f || ' (' || coalesce(x.got, 'missing') || ')', ', ') into v_missing
  from (select f, want, (select md5(p.prosrc) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = f) as got
        from (values ('fn_mfin_guard_recon_match_immutable', '69800c04cd8587605c895f6c3eed8bba'),
                     ('fn_mfin_guard_recon_match_alignment', '25a939b0d98191a586dfe4f2eb9558b6'),
                     ('fn_mfin_bank_recon_auto_match', '2e44b33427502d7fee2612b50255fdca'),
                     ('fn_mfin_bank_recon_summary', '3065ef2602cf7472efcad80ff3bc66dc'),
                     ('fn_mfin_guard_bank_statement_locked', '612331b240469f17289c12444ae5e3ba')) as w(f, want)) x
  where x.got is distinct from x.want;
  if v_missing is not null then
    raise exception 'C12 preflight (drift): function bodies are not the expected C7/C11/C11b versions: %. Nothing was changed.', v_missing;
  end if;

  select pg_get_constraintdef(c.oid) into v_def from pg_constraint c
  where c.conrelid = 'mfin.bank_reconciliation_match'::regclass and c.conname = 'bank_reconciliation_match_disposition_check';
  if v_def is distinct from 'CHECK ((disposition = ANY (ARRAY[''TIMING''::text, ''ADJUSTMENT_JOURNAL''::text, ''NSF_REVERSAL''::text, ''UNIDENTIFIED''::text, ''DUPLICATE''::text, ''ERROR_AT_SOURCE''::text])))' then
    raise exception 'C12 preflight (drift): bank_reconciliation_match_disposition_check is %. Nothing was changed.', coalesce(v_def, 'missing');
  end if;
  select pg_get_constraintdef(c.oid) into v_def from pg_constraint c
  where c.conrelid = 'mfin.bank_reconciliation_match'::regclass and c.conname = 'chk_mfin_recon_match_confirmed_requires_gl';
  if v_def is distinct from 'CHECK (((status <> ''CONFIRMED''::text) OR ((gl_line_id IS NOT NULL) AND (statement_amount = gl_amount))))' then
    raise exception 'C12 preflight (drift): chk_mfin_recon_match_confirmed_requires_gl is %. Nothing was changed.', coalesce(v_def, 'missing');
  end if;

  if to_regclass('mfin.bank_reconciliation_prestart_item') is not null
     or exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'bank_reconciliation_match' and column_name = 'prestart_item_id') then
    raise exception 'C12 preflight: already applied (pre-start table or column exists). Nothing was changed.';
  end if;
  select string_agg(f, ', ') into v_missing
  from unnest(array['fn_mfin_bank_recon_match', 'fn_mfin_bank_recon_confirm_suggestion', 'fn_mfin_bank_recon_unmatch',
                    'fn_mfin_bank_recon_set_exception', 'fn_mfin_bank_recon_clear_exception', 'fn_mfin_bank_recon_add_prestart_item',
                    'fn_mfin_bank_recon_void_prestart_item', 'fn_mfin_bank_recon_submit', 'fn_mfin_bank_recon_approve',
                    'fn_mfin_bank_recon_reject', 'fn_mfin_bank_recon_certificate', 'fn_mfin_bank_recon_lock',
                    'fn_mfin_bank_recon_is_first', 'fn_mfin_bank_recon_line_in_pool', 'fn_mfin_recon_snapshot_hash',
                    'fn_mfin_guard_recon_prestart_item']) f
  where exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = f);
  if v_missing is not null then raise exception 'C12 preflight: function(s) already exist: %. Nothing was changed.', v_missing; end if;

  if (select count(*) from mfin.business_error where error_code in ('RCN-008', 'RCN-009')) <> 2 then
    raise exception 'C12 preflight: RCN-008 / RCN-009 are not in mfin.business_error (C11b). Nothing was changed.';
  end if;
  -- approval sets bank_statement_line.status = 'MATCHED'; refuse if a status check would reject it.
  if exists (select 1 from pg_constraint c where c.conrelid = 'mfin.bank_statement_line'::regclass and c.contype = 'c'
             and pg_get_constraintdef(c.oid) ilike '%status%' and pg_get_constraintdef(c.oid) not ilike '%MATCHED%') then
    raise exception 'C12 preflight: a check constraint on bank_statement_line.status does not allow MATCHED. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'bank_statement_line' and column_name = 'updated_by')
     or not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'bank_reconciliation' and column_name = 'version') then
    raise exception 'C12 preflight (schema drift): bank_statement_line.updated_by or bank_reconciliation.version not found. Nothing was changed.';
  end if;

  perform set_config('c12.journal_baseline',
    (select count(*) from mfin.journal_entry)::text || '/' || (select count(*) from mfin.journal_entry_line)::text, true);
end $$;

-- ============================================================================
-- PART 2 — Schema: pre-start items, the match column, the two constraints.
-- ============================================================================
create table mfin.bank_reconciliation_prestart_item (
  id                uuid primary key default gen_random_uuid(),
  organization_id   bigint not null references admin.organization (organization_id),
  reconciliation_id uuid not null references mfin.bank_reconciliation (id),
  bank_account_id   uuid not null references mfin.bank_account (id),
  item_date         date not null,
  amount            numeric not null check (amount <> 0),
  reference         text,
  note              text not null check (btrim(note) <> ''),
  status            text not null default 'ACTIVE' check (status in ('ACTIVE', 'VOID')),
  created_at        timestamptz not null default now(),
  created_by        uuid not null,
  updated_at        timestamptz not null default now(),
  updated_by        uuid
);
comment on table mfin.bank_reconciliation_prestart_item is
  'C12: book items that had not cleared the bank at a first reconciliation''s statement opening (signed like GL). They explain GL-at-baseline minus statement opening, and are matched against later bank lines like outstanding items. Written only by the C12 functions; never deleted.';
create index idx_mfin_recon_prestart_item_account on mfin.bank_reconciliation_prestart_item (bank_account_id, status);
create index idx_mfin_recon_prestart_item_recon on mfin.bank_reconciliation_prestart_item (reconciliation_id);

create or replace function mfin.fn_mfin_guard_recon_prestart_item()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_recon mfin.bank_reconciliation;
begin
  if tg_op = 'DELETE' then
    raise exception 'Pre-start items are never deleted; void them instead.' using errcode = 'integrity_constraint_violation';
  end if;
  select * into v_recon from mfin.bank_reconciliation where id = new.reconciliation_id;
  if v_recon.id is null then raise exception 'Unknown reconciliation.' using errcode = 'foreign_key_violation'; end if;
  if v_recon.status <> 'DRAFT' then
    raise exception 'Pre-start items change only while their reconciliation is DRAFT.' using errcode = 'integrity_constraint_violation';
  end if;
  if new.organization_id <> v_recon.organization_id or new.bank_account_id <> v_recon.bank_account_id then
    raise exception 'A pre-start item must belong to its reconciliation''s organization and bank account.' using errcode = '42501';
  end if;
  if tg_op = 'UPDATE' and ((to_jsonb(new) - array['status', 'updated_at', 'updated_by']) <> (to_jsonb(old) - array['status', 'updated_at', 'updated_by'])
                           or not (old.status = 'ACTIVE' and new.status = 'VOID')) then
    raise exception 'A pre-start item can only be voided.' using errcode = 'integrity_constraint_violation';
  end if;
  return new;
end;
$function$;
revoke all on function mfin.fn_mfin_guard_recon_prestart_item() from public, anon, authenticated;
create trigger trg_mfin_guard_recon_prestart_item
  before insert or update or delete on mfin.bank_reconciliation_prestart_item
  for each row execute function mfin.fn_mfin_guard_recon_prestart_item();

alter table mfin.bank_reconciliation_prestart_item enable row level security;
create policy mfin_recon_prestart_item_active_organization_only on mfin.bank_reconciliation_prestart_item
  as restrictive for all to authenticated using (organization_id = admin.fn_caller_organization_id());
create policy mfin_recon_prestart_item_must_change_password_guard on mfin.bank_reconciliation_prestart_item
  as restrictive for all to authenticated using (admin.fn_session_must_change_password() is not true);
create policy mfin_recon_prestart_item_select on mfin.bank_reconciliation_prestart_item
  as permissive for select to authenticated using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ACC_BANK_RECON'], 'READ')));
revoke all on mfin.bank_reconciliation_prestart_item from public, anon, authenticated;
grant select on mfin.bank_reconciliation_prestart_item to authenticated;

alter table mfin.bank_reconciliation_match
  add column prestart_item_id uuid references mfin.bank_reconciliation_prestart_item (id);
create unique index uq_mfin_recon_match_prestart_item_confirmed
  on mfin.bank_reconciliation_match (prestart_item_id) where status = 'CONFIRMED';

alter table mfin.bank_reconciliation_match drop constraint chk_mfin_recon_match_confirmed_requires_gl;
alter table mfin.bank_reconciliation_match add constraint chk_mfin_recon_match_confirmed_requires_gl check (
  status <> 'CONFIRMED' or ((gl_line_id is not null) <> (prestart_item_id is not null) and statement_amount = gl_amount)
);
alter table mfin.bank_reconciliation_match drop constraint bank_reconciliation_match_disposition_check;
alter table mfin.bank_reconciliation_match add constraint bank_reconciliation_match_disposition_check check (
  disposition in ('TIMING', 'ADJUSTMENT_JOURNAL', 'NSF_REVERSAL', 'UNIDENTIFIED', 'DUPLICATE', 'ERROR_AT_SOURCE',
                  'BANK_CHARGE', 'INTEREST', 'NSF_RETURN', 'ERROR_BANK')
);

-- ============================================================================
-- PART 3 — The two match triggers (C7 immutability, C11 alignment), extended.
-- ============================================================================
create or replace function mfin.fn_mfin_guard_recon_match_immutable()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
begin
  -- C12: matches are frozen once their reconciliation is SUBMITTED or APPROVED.
  if exists (select 1 from mfin.bank_reconciliation r where r.id = old.reconciliation_id and r.status in ('SUBMITTED', 'APPROVED')) then
    raise exception 'Matches are frozen once the reconciliation is submitted. Reject it back to DRAFT to change them.' using errcode = 'integrity_constraint_violation';
  end if;
  if old.status = 'CONFIRMED' then
    -- C12 (unmatch): the one allowed change to a CONFIRMED match is CONFIRMED -> REJECTED,
    -- while its reconciliation is DRAFT, with no other column changed. The row stays as history.
    if tg_op = 'UPDATE' and new.status = 'REJECTED'
       and (to_jsonb(new) - array['status', 'updated_at', 'updated_by']) = (to_jsonb(old) - array['status', 'updated_at', 'updated_by']) then
      return new;
    end if;
    raise exception 'A confirmed match cannot be changed or deleted. Reject it and create a new match instead.' using errcode = 'integrity_constraint_violation';
  end if;
  return coalesce(new, old);
end;
$function$;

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
  -- C12: rows are written only while the reconciliation is DRAFT.
  if v_recon.status <> 'DRAFT' then
    raise exception 'This reconciliation is % and can no longer be changed.', v_recon.status using errcode = 'integrity_constraint_violation';
  end if;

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

  -- C12: a match pairs the bank line with a GL line OR a pre-start outstanding item, never both.
  if new.prestart_item_id is not null then
    if new.gl_line_id is not null then
      raise exception 'A match names a GL line or a pre-start item, not both.' using errcode = '23514';
    end if;
    if not exists (select 1 from mfin.bank_reconciliation_prestart_item p
                   where p.id = new.prestart_item_id and p.organization_id = v_recon.organization_id
                     and p.bank_account_id = v_recon.bank_account_id and p.status = 'ACTIVE') then
      raise exception 'That pre-start item is not an active item of this bank account.' using errcode = '42501';
    end if;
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
-- PART 4 — auto_match and summary (C11b), extended for pre-start items and exceptions.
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
  v_first boolean;
  v_baseline date;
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
  -- C11b baseline rule: on the account's FIRST reconciliation (no APPROVED one before this
  -- period end), everything dated on or before period_start - 1 is treated as cleared by
  -- the statement's opening balance: GL lines up to that date and earlier statements'
  -- lines leave the pools. fn_mfin_bank_recon_summary proves that baseline separately.
  v_first := not exists (select 1 from mfin.bank_reconciliation p where p.bank_account_id = v_r.bank_account_id
                         and p.status = 'APPROVED' and p.period_end < v_r.period_end);
  v_baseline := case when v_first then v_r.period_start - 1 end;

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
    and (bs.id = v_cur.id or (not v_first and bs.period_to < v_cur.period_from))
    and not exists (select 1 from mfin.bank_reconciliation_match m where m.statement_line_id = bsl.id and m.status = 'CONFIRMED')
    -- C12: a line documented by an exception in this reconciliation is not re-matched.
    and not exists (select 1 from mfin.bank_reconciliation_match x where x.statement_line_id = bsl.id
                    and x.reconciliation_id = v_r.id and x.status = 'EXCEPTION');

  -- GL pool: posted bank-GL lines on or before period end, any age, not yet confirmed.
  create temp table c11_gl_pool on commit drop as
  select v.journal_entry_line_id as id, v.journal_entry_id, v.posting_date as d, v.signed_amount as amt,
         case v.source_document_type when 'AR_RECEIPT' then 'RECEIPT' when 'AP_PAYMENT' then 'PAYMENT' else 'JOURNAL' end as source_type,
         case when v.source_document_type in ('AR_RECEIPT', 'AP_PAYMENT') then v.source_document_id else v.journal_entry_id end as source_id,
         mfin.fn_mfin_recon_ref_tokens(concat_ws(' ', v.reference, v.document_number, je.description, jel.description)) as toks,
         mfin.fn_mfin_recon_words(concat_ws(' ', je.description, jel.description)) as words,
         false as taken, 'GL'::text as kind
  from mfin.v_bank_gl_line v
  join mfin.journal_entry je on je.id = v.journal_entry_id
  join mfin.journal_entry_line jel on jel.id = v.journal_entry_line_id
  where v.organization_id = v_org and v.bank_account_id = v_r.bank_account_id and v.accounting_book_id = v_r.accounting_book_id
    and v.posting_date <= v_r.period_end and v.signed_amount <> 0
    and (v_baseline is null or v.posting_date > v_baseline)
    and not exists (select 1 from mfin.bank_reconciliation_match m where m.gl_line_id = v.journal_entry_line_id and m.status = 'CONFIRMED')
  -- C12: pre-start outstanding items of this account (recorded on its first reconciliation)
  -- are GL-side candidates like any outstanding item until a bank line clears them.
  union all
  select p.id, null::uuid, p.item_date, p.amount, null::text, null::uuid,
         mfin.fn_mfin_recon_ref_tokens(concat_ws(' ', p.reference, p.note)),
         mfin.fn_mfin_recon_words(p.note),
         false, 'PRESTART'::text
  from mfin.bank_reconciliation_prestart_item p
  where p.organization_id = v_org and p.bank_account_id = v_r.bank_account_id and p.status = 'ACTIVE'
    and p.item_date <= v_r.period_end
    and not exists (select 1 from mfin.bank_reconciliation_match m where m.prestart_item_id = p.id and m.status = 'CONFIRMED');

  -- gl_line_id below holds either a journal_entry_line id or a pre-start item id; gl_kind says which.
  create temp table c11_desired (
    statement_line_id uuid, gl_line_id uuid, rule_code text, confidence text, status text,
    statement_amount numeric, gl_amount numeric, source_type text, source_id uuid, gl_kind text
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
           b.amt, g.amt, g.source_type, g.source_id, g.kind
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
                      where d.status = 'SUGGESTED' and d.statement_line_id = m.statement_line_id
                        and d.gl_line_id = coalesce(m.gl_line_id, m.prestart_item_id)
                        and d.rule_code = m.rule_code and d.confidence = m.confidence)
    returning 1
  )
  select count(*) into v_removed from gone;

  with ins as (
    insert into mfin.bank_reconciliation_match (organization_id, reconciliation_id, statement_line_id, gl_line_id, prestart_item_id, source_type, source_id,
                                                method, rule_code, confidence, status, statement_amount, gl_amount, created_by, updated_by)
    select v_org, v_r.id, d.statement_line_id,
           case when d.gl_kind = 'GL' then d.gl_line_id end, case when d.gl_kind = 'PRESTART' then d.gl_line_id end,
           d.source_type, d.source_id,
           'AUTO', d.rule_code, d.confidence, 'SUGGESTED', d.statement_amount, d.gl_amount, v_actor, v_actor
    from pg_temp.c11_desired d
    where d.status = 'SUGGESTED'
      and not exists (select 1 from mfin.bank_reconciliation_match m
                      where m.reconciliation_id = v_r.id and m.method = 'AUTO' and m.status = 'SUGGESTED'
                        and m.statement_line_id = d.statement_line_id and coalesce(m.gl_line_id, m.prestart_item_id) = d.gl_line_id
                        and m.rule_code = d.rule_code and m.confidence = d.confidence)
    returning 1
  )
  select count(*) into v_new_suggested from ins;

  with ins as (
    insert into mfin.bank_reconciliation_match (organization_id, reconciliation_id, statement_line_id, gl_line_id, prestart_item_id, source_type, source_id,
                                                method, rule_code, confidence, status, confirmed_by, confirmed_at,
                                                statement_amount, gl_amount, created_by, updated_by)
    select v_org, v_r.id, d.statement_line_id,
           case when d.gl_kind = 'GL' then d.gl_line_id end, case when d.gl_kind = 'PRESTART' then d.gl_line_id end,
           d.source_type, d.source_id,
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
           'matchId', m.id, 'statementLineId', m.statement_line_id, 'glLineId', m.gl_line_id,
           'prestartItemId', m.prestart_item_id, 'ruleCode', m.rule_code,
           'confidence', m.confidence, 'status', m.status, 'amount', m.statement_amount)
         order by m.status, m.rule_code, m.statement_amount, m.id), '[]'::jsonb)
    into v_matches
  from mfin.bank_reconciliation_match m
  where m.reconciliation_id = v_r.id and m.status in ('CONFIRMED', 'SUGGESTED');

  return jsonb_build_object(
    'reconciliationId', v_r.id, 'autoConfirmLevel', v_r.auto_confirm_level,
    'firstReconciliation', v_first, 'baselineDate', v_baseline,
    'changed', (v_removed + v_new_suggested + v_new_confirmed) > 0,
    'confirmedThisRun', v_new_confirmed, 'suggestedAdded', v_new_suggested, 'suggestedRemoved', v_removed,
    'byRule', v_by_rule, 'matches', v_matches);
end;
$function$;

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
  v_first boolean;
  v_baseline date;
  v_base_gl numeric;
  v_cleared_count int := 0;
  v_cleared_total numeric := 0;
  v_prior_closing numeric;
  v_gates jsonb;
  v_prestart_total numeric := 0;
  v_prestart_items jsonb := '[]'::jsonb;
  v_pre_u numeric := 0;
  v_pre_items jsonb := '[]'::jsonb;
  v_undocumented int := 0;
  v_documented int := 0;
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
  -- C11b baseline rule (same as fn_mfin_bank_recon_auto_match): on the FIRST reconciliation,
  -- GL lines on or before period_start - 1, and earlier statements' lines, are cleared by
  -- the statement's opening balance.
  v_first := not exists (select 1 from mfin.bank_reconciliation p where p.bank_account_id = v_r.bank_account_id
                         and p.status = 'APPROVED' and p.period_end < v_r.period_end);
  v_baseline := case when v_first then v_r.period_start - 1 end;
  if v_first then
    select coalesce(sum(v.signed_amount), 0), count(*) into v_base_gl, v_cleared_count
    from mfin.v_bank_gl_line v
    where v.organization_id = v_org and v.bank_account_id = v_r.bank_account_id
      and v.accounting_book_id = v_r.accounting_book_id and v.posting_date <= v_baseline;
    v_cleared_total := v_base_gl;
    -- C12: pre-start outstanding items recorded on this first reconciliation explain the gap
    -- between the book (GL at the baseline) and the bank (statement opening):
    --   GL at baseline = statement opening + sum(pre-start items)   (items signed like GL:
    --   + deposit in transit, - outstanding payment).
    select coalesce(sum(p.amount), 0),
           coalesce(jsonb_agg(jsonb_build_object('prestartItemId', p.id, 'date', p.item_date, 'amount', p.amount,
                      'reference', p.reference, 'note', p.note) order by p.item_date, p.id), '[]'::jsonb)
      into v_prestart_total, v_prestart_items
    from mfin.bank_reconciliation_prestart_item p
    where p.reconciliation_id = v_r.id and p.status = 'ACTIVE';
  else
    select p.statement_closing into v_prior_closing from mfin.bank_reconciliation p
    where p.bank_account_id = v_r.bank_account_id and p.status = 'APPROVED' and p.period_end < v_r.period_end
    order by p.period_end desc limit 1;
  end if;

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
    and (v_baseline is null or v.posting_date > v_baseline)
    and not exists (select 1 from mfin.bank_reconciliation_match m where m.gl_line_id = v.journal_entry_line_id and m.status = 'CONFIRMED');

  -- C12: unmatched pre-start items of this account are outstanding book items too.
  select coalesce(sum(p.amount), 0),
         coalesce(jsonb_agg(jsonb_build_object('prestartItemId', p.id, 'kind', 'PRESTART', 'date', p.item_date, 'amount', p.amount,
                    'reference', p.reference, 'note', p.note) order by p.item_date, p.id), '[]'::jsonb)
    into v_pre_u, v_pre_items
  from mfin.bank_reconciliation_prestart_item p
  where p.organization_id = v_org and p.bank_account_id = v_r.bank_account_id and p.status = 'ACTIVE'
    and p.item_date <= v_r.period_end
    and not exists (select 1 from mfin.bank_reconciliation_match m where m.prestart_item_id = p.id and m.status = 'CONFIRMED');
  v_u_gl := v_u_gl + v_pre_u;
  v_gl_items := v_gl_items || v_pre_items;

  -- U_st: bank-pool lines with no CONFIRMED match. Listed separately, never netted against U_gl.
  select coalesce(sum(bsl.amount), 0),
         coalesce(jsonb_agg(jsonb_build_object('statementLineId', bsl.id, 'statementId', bsl.statement_id,
                    'lineNumber', bsl.line_number, 'date', bsl.posting_date, 'amount', bsl.amount,
                    'reference', bsl.reference, 'description', bsl.description,
                    'carriedForward', bsl.statement_id <> v_r.statement_id,
                    -- C12: an exception documents the line; it stays in U_st (never netted away).
                    'disposition', x.disposition, 'exceptionNote', x.exception_note,
                    'linkedJournalEntryId', case when x.source_type = 'JOURNAL' then x.source_id end)
                  order by bsl.posting_date, bsl.statement_id, bsl.line_number), '[]'::jsonb)
    into v_u_st, v_st_items
  from mfin.bank_statement_line bsl
  join mfin.bank_statement bs on bs.id = bsl.statement_id
  left join mfin.bank_reconciliation_match x on x.statement_line_id = bsl.id and x.reconciliation_id = v_r.id and x.status = 'EXCEPTION'
  where bs.organization_id = v_org and bs.bank_account_id = v_r.bank_account_id
    and (bs.id = v_cur.id or (not v_first and bs.period_to < v_cur.period_from))
    and not exists (select 1 from mfin.bank_reconciliation_match m where m.statement_line_id = bsl.id and m.status = 'CONFIRMED');

  select count(*) filter (where i ->> 'disposition' is null), count(*) filter (where i ->> 'disposition' is not null)
    into v_undocumented, v_documented
  from jsonb_array_elements(v_st_items) i;

  select coalesce(jsonb_object_agg(x.k, x.n), '{}'::jsonb) into v_counts
  from (select m.status || '_' || m.confidence as k, count(*) as n
        from mfin.bank_reconciliation_match m where m.reconciliation_id = v_r.id group by 1) x;

  v_diff := v_r.statement_closing + v_u_gl - v_u_st - v_g;

  -- Submit gates evaluable today, each its own line; none is netted into the difference.
  -- Messages and corrective actions come from mfin.business_error.
  select coalesce(jsonb_agg(jsonb_build_object('code', g.code, 'message', be.message, 'correctiveAction', be.corrective_action,
                                              'detail', g.detail) order by g.code), '[]'::jsonb)
    into v_gates
  from (
    select 'RCN-010' as code, jsonb_build_object('baselineDate', v_baseline, 'glBalanceAtBaseline', v_base_gl,
                                                'statementOpening', v_r.statement_opening, 'prestartTotal', v_prestart_total,
                                                'mismatch', v_base_gl - (v_r.statement_opening + v_prestart_total)) as detail
    where v_first and v_base_gl is distinct from v_r.statement_opening + v_prestart_total
    union all
    select 'RCN-002', jsonb_build_object('priorApprovedClosing', v_prior_closing, 'statementOpening', v_r.statement_opening)
    where not v_first and v_prior_closing is distinct from v_r.statement_opening
    union all
    select 'RCN-005', jsonb_build_object('difference', v_diff) where v_diff <> 0
    union all
    select 'RCN-006', jsonb_build_object('undocumentedBankLines', v_undocumented, 'documentedByException', v_documented)
    where v_undocumented > 0
  ) g
  left join mfin.business_error be on be.error_code = g.code;

  return jsonb_build_object(
    'reconciliationId', v_r.id, 'status', v_r.status, 'bankAccountId', v_r.bank_account_id, 'statementId', v_r.statement_id,
    'periodStart', v_r.period_start, 'periodEnd', v_r.period_end, 'autoConfirmLevel', v_r.auto_confirm_level,
    'statementOpening', v_r.statement_opening, 'statementClosing', v_r.statement_closing,
    'glBalance', v_g,
    'outstandingGl', jsonb_build_object('total', v_u_gl, 'count', jsonb_array_length(v_gl_items), 'items', v_gl_items),
    'unmatchedBank', jsonb_build_object('total', v_u_st, 'count', jsonb_array_length(v_st_items),
                                        'documented', v_documented, 'undocumented', v_undocumented, 'items', v_st_items),
    'formula', 'difference = statementClosing + outstandingGl.total - unmatchedBank.total - glBalance',
    'difference', v_diff,
    'differenceIsZero', v_diff = 0,
    'baseline', jsonb_build_object('firstReconciliation', v_first, 'baselineDate', v_baseline,
                                   'glBalanceAtBaseline', v_base_gl, 'statementOpening', v_r.statement_opening,
                                   'prestartTotal', case when v_first then v_prestart_total end,
                                   'prestartItems', case when v_first then v_prestart_items end,
                                   'baselineMatches', case when v_first then v_base_gl = v_r.statement_opening + v_prestart_total end,
                                   'clearedGlLines', v_cleared_count, 'clearedGlTotal', v_cleared_total,
                                   'priorApprovedClosing', v_prior_closing),
    'gates', v_gates,
    'submittable', jsonb_array_length(v_gates) = 0,
    'matchCounts', v_counts);
end;
$function$;

-- ============================================================================
-- PART 5 — Internal helpers (not executable by clients).
-- ============================================================================
create or replace function mfin.fn_mfin_recon_snapshot_hash(p_snapshot jsonb)
returns text
language sql
immutable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
  select encode(sha256(convert_to(p_snapshot::text, 'UTF8')), 'hex');
$function$;

create or replace function mfin.fn_mfin_bank_recon_is_first(p_bank_account_id uuid, p_period_end date)
returns boolean
language sql
stable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
  select not exists (select 1 from mfin.bank_reconciliation p where p.bank_account_id = p_bank_account_id
                     and p.status = 'APPROVED' and p.period_end < p_period_end);
$function$;

-- The bank pool, the same predicate as auto_match / summary / the alignment trigger.
create or replace function mfin.fn_mfin_bank_recon_line_in_pool(p_r mfin.bank_reconciliation, p_statement_line_id uuid)
returns boolean
language sql
stable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
  select exists (
    select 1 from mfin.bank_statement_line bsl
    join mfin.bank_statement bs on bs.id = bsl.statement_id
    join mfin.bank_statement cur on cur.id = p_r.statement_id
    where bsl.id = p_statement_line_id and bs.organization_id = p_r.organization_id and bs.bank_account_id = p_r.bank_account_id
      and (bs.id = cur.id or (not mfin.fn_mfin_bank_recon_is_first(p_r.bank_account_id, p_r.period_end) and bs.period_to < cur.period_from)));
$function$;

-- Row lock, then the per-account advisory lock (the order auto_match uses), then the status
-- and optional version checks under both locks.
create or replace function mfin.fn_mfin_bank_recon_lock(p_reconciliation_id uuid, p_org bigint, p_status text, p_expected_version int default null)
returns mfin.bank_reconciliation
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_r mfin.bank_reconciliation;
begin
  select * into v_r from mfin.bank_reconciliation where id = p_reconciliation_id for update;
  if v_r.id is null or v_r.organization_id <> p_org then
    raise exception 'That reconciliation does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('mfin.bank_recon:' || v_r.bank_account_id::text, 0));
  if v_r.status <> p_status then
    raise exception 'This reconciliation is %; this action needs it %.', v_r.status, p_status using errcode = '23514';
  end if;
  if p_expected_version is not null and v_r.version <> p_expected_version then
    raise exception 'This reconciliation changed since you loaded it (version % now, you had %). Reload and try again.', v_r.version, p_expected_version
      using errcode = '40001';
  end if;
  return v_r;
end;
$function$;

revoke all on function mfin.fn_mfin_recon_snapshot_hash(jsonb) from public, anon, authenticated;
revoke all on function mfin.fn_mfin_bank_recon_is_first(uuid, date) from public, anon, authenticated;
revoke all on function mfin.fn_mfin_bank_recon_line_in_pool(mfin.bank_reconciliation, uuid) from public, anon, authenticated;
revoke all on function mfin.fn_mfin_bank_recon_lock(uuid, bigint, text, int) from public, anon, authenticated;

-- ============================================================================
-- PART 6 — Matching: manual match, confirm a suggestion, unmatch.
-- ============================================================================
create or replace function mfin.fn_mfin_bank_recon_match(
  p_reconciliation_id uuid, p_statement_line_id uuid, p_gl_line_id uuid default null, p_prestart_item_id uuid default null)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_actor uuid := auth.uid();
  v_r mfin.bank_reconciliation;
  v_first boolean;
  v_line_amt numeric;
  v_amt numeric;
  v_src_type text;
  v_src_id uuid;
  v_id uuid;
begin
  -- Authenticated, active app user, active organization, UPDATE on MFIN_ACC_BANK_RECON.
  v_org := mfin.fn_mfin_write_org('MFIN_ACC_BANK_RECON', 'UPDATE');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  v_r := mfin.fn_mfin_bank_recon_lock(p_reconciliation_id, v_org, 'DRAFT');
  if (p_gl_line_id is null) = (p_prestart_item_id is null) then
    raise exception 'Name exactly one book item: a GL line or a pre-start item.' using errcode = '23514';
  end if;
  v_first := mfin.fn_mfin_bank_recon_is_first(v_r.bank_account_id, v_r.period_end);

  if not mfin.fn_mfin_bank_recon_line_in_pool(v_r, p_statement_line_id) then
    raise exception 'That bank line is not in this reconciliation''s pool.' using errcode = '42501';
  end if;
  select amount into v_line_amt from mfin.bank_statement_line where id = p_statement_line_id;
  if exists (select 1 from mfin.bank_reconciliation_match m where m.statement_line_id = p_statement_line_id and m.status = 'CONFIRMED') then
    raise exception 'RCN-009: That bank line or GL line is already confirmed in another match.' using errcode = '23505';
  end if;
  if exists (select 1 from mfin.bank_reconciliation_match m where m.statement_line_id = p_statement_line_id
             and m.reconciliation_id = v_r.id and m.status = 'EXCEPTION') then
    raise exception 'That bank line has an exception in this reconciliation; clear it first.' using errcode = '23514';
  end if;

  if p_gl_line_id is not null then
    select v.signed_amount,
           case v.source_document_type when 'AR_RECEIPT' then 'RECEIPT' when 'AP_PAYMENT' then 'PAYMENT' else 'JOURNAL' end,
           case when v.source_document_type in ('AR_RECEIPT', 'AP_PAYMENT') then v.source_document_id else v.journal_entry_id end
      into v_amt, v_src_type, v_src_id
    from mfin.v_bank_gl_line v
    where v.journal_entry_line_id = p_gl_line_id and v.organization_id = v_org and v.bank_account_id = v_r.bank_account_id
      and v.accounting_book_id = v_r.accounting_book_id and v.posting_date <= v_r.period_end
      and (not v_first or v.posting_date > v_r.period_start - 1);
    if not found then
      raise exception 'That GL line is not in this reconciliation''s GL pool (this bank account and book, on or before the period end, and after the baseline date on a first reconciliation).' using errcode = '42501';
    end if;
    if exists (select 1 from mfin.bank_reconciliation_match m where m.gl_line_id = p_gl_line_id and m.status = 'CONFIRMED') then
      raise exception 'RCN-009: That bank line or GL line is already confirmed in another match.' using errcode = '23505';
    end if;
  else
    select p.amount into v_amt from mfin.bank_reconciliation_prestart_item p
    where p.id = p_prestart_item_id and p.organization_id = v_org and p.bank_account_id = v_r.bank_account_id
      and p.status = 'ACTIVE' and p.item_date <= v_r.period_end;
    if not found then
      raise exception 'That pre-start item is not an active item of this bank account dated on or before the period end.' using errcode = '42501';
    end if;
    if exists (select 1 from mfin.bank_reconciliation_match m where m.prestart_item_id = p_prestart_item_id and m.status = 'CONFIRMED') then
      raise exception 'RCN-009: That bank line or GL line is already confirmed in another match.' using errcode = '23505';
    end if;
  end if;
  if v_amt <> v_line_amt then
    raise exception 'The amounts differ (bank % vs book %); a match needs exactly equal signed amounts.', v_line_amt, v_amt using errcode = '23514';
  end if;

  delete from mfin.bank_reconciliation_match m
  where m.reconciliation_id = v_r.id and m.status = 'SUGGESTED'
    and (m.statement_line_id = p_statement_line_id or m.gl_line_id = p_gl_line_id or m.prestart_item_id = p_prestart_item_id);

  begin
    insert into mfin.bank_reconciliation_match (organization_id, reconciliation_id, statement_line_id, gl_line_id, prestart_item_id,
                                                source_type, source_id, method, rule_code, confidence, status, confirmed_by, confirmed_at,
                                                statement_amount, gl_amount, created_by, updated_by)
    values (v_org, v_r.id, p_statement_line_id, p_gl_line_id, p_prestart_item_id,
            v_src_type, v_src_id, 'MANUAL', 'MANUAL', 'HIGH', 'CONFIRMED', v_actor, now(),
            v_line_amt, v_amt, v_actor, v_actor)
    returning id into v_id;
  exception when unique_violation then
    raise exception 'RCN-009: That bank line or GL line is already confirmed in another match.' using errcode = '23505';
  end;

  insert into mfin.bank_reconciliation_event (organization_id, reconciliation_id, action, actor, payload)
  values (v_org, v_r.id, 'MATCH_CONFIRMED', v_actor, jsonb_build_object('matchId', v_id, 'method', 'MANUAL',
          'statementLineId', p_statement_line_id, 'glLineId', p_gl_line_id, 'prestartItemId', p_prestart_item_id, 'amount', v_amt));
  perform mfin.fn_mfin_log_audit_event('BANK_RECON_MATCH_CONFIRMED', 'bank_reconciliation', v_r.id,
    jsonb_build_object('matchId', v_id, 'method', 'MANUAL'));
  return jsonb_build_object('reconciliationId', v_r.id, 'matchId', v_id, 'status', 'CONFIRMED', 'method', 'MANUAL', 'amount', v_amt);
end;
$function$;

create or replace function mfin.fn_mfin_bank_recon_confirm_suggestion(p_reconciliation_id uuid, p_match_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_actor uuid := auth.uid();
  v_r mfin.bank_reconciliation;
  v_m mfin.bank_reconciliation_match;
begin
  -- Authenticated, active app user, active organization, UPDATE on MFIN_ACC_BANK_RECON.
  v_org := mfin.fn_mfin_write_org('MFIN_ACC_BANK_RECON', 'UPDATE');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  v_r := mfin.fn_mfin_bank_recon_lock(p_reconciliation_id, v_org, 'DRAFT');
  select * into v_m from mfin.bank_reconciliation_match where id = p_match_id and reconciliation_id = v_r.id for update;
  if v_m.id is null or v_m.status <> 'SUGGESTED' then
    raise exception 'That suggestion is not open in this reconciliation.' using errcode = 'foreign_key_violation';
  end if;
  if exists (select 1 from mfin.bank_reconciliation_match m where m.status = 'CONFIRMED'
             and (m.statement_line_id = v_m.statement_line_id or m.gl_line_id = v_m.gl_line_id or m.prestart_item_id = v_m.prestart_item_id)) then
    raise exception 'RCN-009: That bank line or GL line is already confirmed in another match.' using errcode = '23505';
  end if;
  if exists (select 1 from mfin.bank_reconciliation_match m where m.statement_line_id = v_m.statement_line_id
             and m.reconciliation_id = v_r.id and m.status = 'EXCEPTION') then
    raise exception 'That bank line has an exception in this reconciliation; clear it first.' using errcode = '23514';
  end if;

  delete from mfin.bank_reconciliation_match m
  where m.reconciliation_id = v_r.id and m.status = 'SUGGESTED' and m.id <> v_m.id
    and (m.statement_line_id = v_m.statement_line_id or m.gl_line_id = v_m.gl_line_id or m.prestart_item_id = v_m.prestart_item_id);
  begin
    update mfin.bank_reconciliation_match
       set status = 'CONFIRMED', confirmed_by = v_actor, confirmed_at = now(), updated_at = now(), updated_by = v_actor
     where id = v_m.id;
  exception when unique_violation then
    raise exception 'RCN-009: That bank line or GL line is already confirmed in another match.' using errcode = '23505';
  end;

  insert into mfin.bank_reconciliation_event (organization_id, reconciliation_id, action, actor, payload)
  values (v_org, v_r.id, 'SUGGESTION_CONFIRMED', v_actor, jsonb_build_object('matchId', v_m.id, 'ruleCode', v_m.rule_code,
          'confidence', v_m.confidence, 'statementLineId', v_m.statement_line_id, 'glLineId', v_m.gl_line_id,
          'prestartItemId', v_m.prestart_item_id, 'amount', v_m.statement_amount));
  perform mfin.fn_mfin_log_audit_event('BANK_RECON_SUGGESTION_CONFIRMED', 'bank_reconciliation', v_r.id, jsonb_build_object('matchId', v_m.id));
  return jsonb_build_object('reconciliationId', v_r.id, 'matchId', v_m.id, 'status', 'CONFIRMED', 'ruleCode', v_m.rule_code);
end;
$function$;

create or replace function mfin.fn_mfin_bank_recon_unmatch(p_reconciliation_id uuid, p_match_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_actor uuid := auth.uid();
  v_r mfin.bank_reconciliation;
  v_m mfin.bank_reconciliation_match;
begin
  -- Authenticated, active app user, active organization, UPDATE on MFIN_ACC_BANK_RECON.
  v_org := mfin.fn_mfin_write_org('MFIN_ACC_BANK_RECON', 'UPDATE');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  v_r := mfin.fn_mfin_bank_recon_lock(p_reconciliation_id, v_org, 'DRAFT');
  select * into v_m from mfin.bank_reconciliation_match where id = p_match_id and reconciliation_id = v_r.id for update;
  if v_m.id is null or v_m.status <> 'CONFIRMED' then
    raise exception 'That match is not a confirmed match of this reconciliation.' using errcode = 'foreign_key_violation';
  end if;
  update mfin.bank_reconciliation_match set status = 'REJECTED', updated_at = now(), updated_by = v_actor where id = v_m.id;

  insert into mfin.bank_reconciliation_event (organization_id, reconciliation_id, action, actor, payload)
  values (v_org, v_r.id, 'MATCH_REJECTED', v_actor, jsonb_build_object('matchId', v_m.id, 'method', v_m.method, 'ruleCode', v_m.rule_code,
          'statementLineId', v_m.statement_line_id, 'glLineId', v_m.gl_line_id, 'prestartItemId', v_m.prestart_item_id,
          'amount', v_m.statement_amount));
  perform mfin.fn_mfin_log_audit_event('BANK_RECON_MATCH_REJECTED', 'bank_reconciliation', v_r.id, jsonb_build_object('matchId', v_m.id));
  return jsonb_build_object('reconciliationId', v_r.id, 'matchId', v_m.id, 'status', 'REJECTED');
end;
$function$;

-- ============================================================================
-- PART 7 — Exceptions and pre-start items.
-- ============================================================================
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

create or replace function mfin.fn_mfin_bank_recon_clear_exception(p_reconciliation_id uuid, p_statement_line_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_actor uuid := auth.uid();
  v_r mfin.bank_reconciliation;
  v_m mfin.bank_reconciliation_match;
begin
  -- Authenticated, active app user, active organization, UPDATE on MFIN_ACC_BANK_RECON.
  v_org := mfin.fn_mfin_write_org('MFIN_ACC_BANK_RECON', 'UPDATE');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  v_r := mfin.fn_mfin_bank_recon_lock(p_reconciliation_id, v_org, 'DRAFT');
  select * into v_m from mfin.bank_reconciliation_match
  where reconciliation_id = v_r.id and statement_line_id = p_statement_line_id and status = 'EXCEPTION' for update;
  if v_m.id is null then
    raise exception 'That bank line has no exception in this reconciliation.' using errcode = 'foreign_key_violation';
  end if;
  -- C7: a disposition exists only on an EXCEPTION row, so it is cleared with the status; the
  -- event keeps what it was.
  update mfin.bank_reconciliation_match set status = 'REJECTED', disposition = null, updated_at = now(), updated_by = v_actor where id = v_m.id;

  insert into mfin.bank_reconciliation_event (organization_id, reconciliation_id, action, actor, payload)
  values (v_org, v_r.id, 'EXCEPTION_CLEARED', v_actor, jsonb_build_object('matchId', v_m.id, 'statementLineId', p_statement_line_id,
          'disposition', v_m.disposition, 'note', v_m.exception_note));
  perform mfin.fn_mfin_log_audit_event('BANK_RECON_EXCEPTION_CLEARED', 'bank_reconciliation', v_r.id, jsonb_build_object('matchId', v_m.id));
  return jsonb_build_object('reconciliationId', v_r.id, 'matchId', v_m.id, 'status', 'REJECTED');
end;
$function$;

create or replace function mfin.fn_mfin_bank_recon_add_prestart_item(
  p_reconciliation_id uuid, p_item_date date, p_amount numeric, p_reference text, p_note text)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_actor uuid := auth.uid();
  v_r mfin.bank_reconciliation;
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
  v_id uuid;
begin
  -- Authenticated, active app user, active organization, UPDATE on MFIN_ACC_BANK_RECON.
  v_org := mfin.fn_mfin_write_org('MFIN_ACC_BANK_RECON', 'UPDATE');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  v_r := mfin.fn_mfin_bank_recon_lock(p_reconciliation_id, v_org, 'DRAFT');
  if not mfin.fn_mfin_bank_recon_is_first(v_r.bank_account_id, v_r.period_end) then
    raise exception 'Pre-start items belong to an account''s first reconciliation only.' using errcode = '23514';
  end if;
  if p_item_date is null or p_item_date > v_r.period_start - 1 then
    raise exception 'A pre-start item is dated on or before the baseline date %.', v_r.period_start - 1 using errcode = '23514';
  end if;
  if p_amount is null or p_amount = 0 then
    raise exception 'A pre-start item needs a non-zero signed amount (+ deposit in transit, - outstanding payment).' using errcode = '23514';
  end if;
  if v_note is null then
    raise exception 'A pre-start item needs a note.' using errcode = 'null_value_not_allowed';
  end if;

  insert into mfin.bank_reconciliation_prestart_item (organization_id, reconciliation_id, bank_account_id, item_date, amount,
                                                      reference, note, created_by, updated_by)
  values (v_org, v_r.id, v_r.bank_account_id, p_item_date, p_amount, nullif(btrim(coalesce(p_reference, '')), ''), v_note, v_actor, v_actor)
  returning id into v_id;

  insert into mfin.bank_reconciliation_event (organization_id, reconciliation_id, action, actor, payload)
  values (v_org, v_r.id, 'PRESTART_ADDED', v_actor, jsonb_build_object('prestartItemId', v_id, 'date', p_item_date, 'amount', p_amount,
          'reference', nullif(btrim(coalesce(p_reference, '')), ''), 'note', v_note));
  perform mfin.fn_mfin_log_audit_event('BANK_RECON_PRESTART_ADDED', 'bank_reconciliation', v_r.id, jsonb_build_object('prestartItemId', v_id, 'amount', p_amount));
  return jsonb_build_object('reconciliationId', v_r.id, 'prestartItemId', v_id, 'status', 'ACTIVE');
end;
$function$;

create or replace function mfin.fn_mfin_bank_recon_void_prestart_item(p_reconciliation_id uuid, p_prestart_item_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_actor uuid := auth.uid();
  v_r mfin.bank_reconciliation;
begin
  -- Authenticated, active app user, active organization, UPDATE on MFIN_ACC_BANK_RECON.
  v_org := mfin.fn_mfin_write_org('MFIN_ACC_BANK_RECON', 'UPDATE');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  v_r := mfin.fn_mfin_bank_recon_lock(p_reconciliation_id, v_org, 'DRAFT');
  if not exists (select 1 from mfin.bank_reconciliation_prestart_item where id = p_prestart_item_id and reconciliation_id = v_r.id and status = 'ACTIVE') then
    raise exception 'That pre-start item is not an active item of this reconciliation.' using errcode = 'foreign_key_violation';
  end if;
  if exists (select 1 from mfin.bank_reconciliation_match m where m.prestart_item_id = p_prestart_item_id and m.status = 'CONFIRMED') then
    raise exception 'That pre-start item is matched; unmatch it first.' using errcode = '23514';
  end if;
  delete from mfin.bank_reconciliation_match m where m.reconciliation_id = v_r.id and m.status = 'SUGGESTED' and m.prestart_item_id = p_prestart_item_id;
  update mfin.bank_reconciliation_prestart_item set status = 'VOID', updated_at = now(), updated_by = v_actor where id = p_prestart_item_id;

  insert into mfin.bank_reconciliation_event (organization_id, reconciliation_id, action, actor, payload)
  values (v_org, v_r.id, 'PRESTART_VOIDED', v_actor, jsonb_build_object('prestartItemId', p_prestart_item_id));
  perform mfin.fn_mfin_log_audit_event('BANK_RECON_PRESTART_VOIDED', 'bank_reconciliation', v_r.id, jsonb_build_object('prestartItemId', p_prestart_item_id));
  return jsonb_build_object('reconciliationId', v_r.id, 'prestartItemId', p_prestart_item_id, 'status', 'VOID');
end;
$function$;

-- ============================================================================
-- PART 8 — Submit, approve, reject, certificate.
-- ============================================================================
create or replace function mfin.fn_mfin_bank_recon_submit(p_reconciliation_id uuid, p_expected_version int default null)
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
  v_gate jsonb;
begin
  -- Authenticated, active app user, active organization, UPDATE on MFIN_ACC_BANK_RECON.
  v_org := mfin.fn_mfin_write_org('MFIN_ACC_BANK_RECON', 'UPDATE');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  v_r := mfin.fn_mfin_bank_recon_lock(p_reconciliation_id, v_org, 'DRAFT', p_expected_version);
  v_sum := mfin.fn_mfin_bank_recon_summary(v_r.id);
  if jsonb_array_length(v_sum->'gates') > 0 then
    v_gate := v_sum->'gates'->0;
    raise exception '%: % (blocking: %)', v_gate->>'code', v_gate->>'message',
      (select string_agg(g->>'code', ', ' order by g->>'code') from jsonb_array_elements(v_sum->'gates') g)
      using errcode = '23514', hint = coalesce(v_gate->>'correctiveAction', '');
  end if;
  if (v_sum->>'difference')::numeric <> 0 then
    raise exception 'RCN-005: The reconciliation does not balance: the difference is % (not 0.00).', v_sum->>'difference' using errcode = '23514';
  end if;

  update mfin.bank_reconciliation
     set status = 'SUBMITTED', submitted_by = v_actor, submitted_at = now(),
         gl_closing = (v_sum->>'glBalance')::numeric,
         unmatched_gl_total = (v_sum->'outstandingGl'->>'total')::numeric,
         unmatched_bank_total = (v_sum->'unmatchedBank'->>'total')::numeric,
         difference = (v_sum->>'difference')::numeric,
         version = version + 1, updated_at = now(), updated_by = v_actor
   where id = v_r.id;

  insert into mfin.bank_reconciliation_event (organization_id, reconciliation_id, action, actor, payload)
  values (v_org, v_r.id, 'SUBMITTED', v_actor, jsonb_build_object('version', v_r.version + 1, 'glBalance', v_sum->'glBalance',
          'outstandingGl', v_sum->'outstandingGl'->'total', 'unmatchedBank', v_sum->'unmatchedBank'->'total', 'difference', v_sum->'difference'));
  perform mfin.fn_mfin_log_audit_event('BANK_RECON_SUBMITTED', 'bank_reconciliation', v_r.id, jsonb_build_object('version', v_r.version + 1));
  return jsonb_build_object('reconciliationId', v_r.id, 'status', 'SUBMITTED', 'version', v_r.version + 1, 'difference', v_sum->'difference');
end;
$function$;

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

create or replace function mfin.fn_mfin_bank_recon_reject(p_reconciliation_id uuid, p_note text, p_expected_version int default null)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_actor uuid := auth.uid();
  v_r mfin.bank_reconciliation;
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
begin
  -- Authenticated, active app user, active organization, READ on MFIN_ACC_BANK_RECON; APPROVE below.
  v_org := mfin.fn_mfin_read_org('MFIN_ACC_BANK_RECON');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  v_r := mfin.fn_mfin_bank_recon_lock(p_reconciliation_id, v_org, 'SUBMITTED', p_expected_version);
  if v_actor = v_r.submitted_by then
    raise exception 'RCN-008: You cannot reject a reconciliation you submitted.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_ACC_BANK_RECON'], 'APPROVE') then
    raise exception 'You do not have permission to reject reconciliations in the current organization.' using errcode = '42501';
  end if;
  if v_note is null then
    raise exception 'A rejection needs a note.' using errcode = 'null_value_not_allowed';
  end if;

  update mfin.bank_reconciliation
     set status = 'DRAFT', rejected_by = v_actor, rejected_at = now(), rejection_note = v_note,
         version = version + 1, updated_at = now(), updated_by = v_actor
   where id = v_r.id;

  insert into mfin.bank_reconciliation_event (organization_id, reconciliation_id, action, actor, payload)
  values (v_org, v_r.id, 'REJECTED', v_actor, jsonb_build_object('version', v_r.version + 1, 'note', v_note));
  perform mfin.fn_mfin_log_audit_event('BANK_RECON_REJECTED', 'bank_reconciliation', v_r.id, jsonb_build_object('version', v_r.version + 1));
  return jsonb_build_object('reconciliationId', v_r.id, 'status', 'DRAFT', 'version', v_r.version + 1);
end;
$function$;

create or replace function mfin.fn_mfin_bank_recon_certificate(p_reconciliation_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_r mfin.bank_reconciliation;
  v_hash text;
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
  if v_r.status <> 'APPROVED' then
    raise exception 'Only an approved reconciliation has a certificate (this one is %).', v_r.status using errcode = '23514';
  end if;
  v_hash := mfin.fn_mfin_recon_snapshot_hash(v_r.snapshot);
  if v_hash is distinct from v_r.snapshot_sha256 then
    raise exception 'Certificate integrity check failed: the stored snapshot hashes to % but % was recorded at approval.', v_hash, v_r.snapshot_sha256
      using errcode = 'XX001';
  end if;
  return jsonb_build_object('reconciliationId', v_r.id, 'status', v_r.status, 'approvedBy', v_r.approved_by, 'approvedAt', v_r.approved_at,
                            'snapshotSha256', v_r.snapshot_sha256, 'recomputedSha256', v_hash, 'verified', true, 'snapshot', v_r.snapshot);
end;
$function$;

-- Execute: the eleven RPCs for authenticated only.
do $$
declare f text;
begin
  foreach f in array array['mfin.fn_mfin_bank_recon_match(uuid, uuid, uuid, uuid)', 'mfin.fn_mfin_bank_recon_confirm_suggestion(uuid, uuid)',
                           'mfin.fn_mfin_bank_recon_unmatch(uuid, uuid)', 'mfin.fn_mfin_bank_recon_set_exception(uuid, uuid, text, text, uuid)',
                           'mfin.fn_mfin_bank_recon_clear_exception(uuid, uuid)', 'mfin.fn_mfin_bank_recon_add_prestart_item(uuid, date, numeric, text, text)',
                           'mfin.fn_mfin_bank_recon_void_prestart_item(uuid, uuid)', 'mfin.fn_mfin_bank_recon_submit(uuid, integer)',
                           'mfin.fn_mfin_bank_recon_approve(uuid, integer)', 'mfin.fn_mfin_bank_recon_reject(uuid, text, integer)',
                           'mfin.fn_mfin_bank_recon_certificate(uuid)'] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;

-- ============================================================================
-- PART 9 — Closing assertions. Catalog reads and a pure-function call; nothing here
-- calls a function that reads auth.uid().
-- ============================================================================
do $$
declare v_bad text; v_def text;
begin
  if (select count(*) from mfin.journal_entry)::text || '/' || (select count(*) from mfin.journal_entry_line)::text
     <> current_setting('c12.journal_baseline') then
    raise exception 'Journal tables changed during C12.';
  end if;

  select string_agg(x.f || ' (' || coalesce(x.got, 'missing') || ')', ', ') into v_bad
  from (select f, want, (select md5(p.prosrc) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = f) as got
        from (values ('fn_mfin_guard_recon_match_immutable', '1d0b609d96e8fb771c2dcf8f3f4d862e'),
                     ('fn_mfin_guard_recon_match_alignment', '8f30014268e3d5a6b058e7ff47b9880c'),
                     ('fn_mfin_bank_recon_auto_match', 'c611c0f1a76e1cad0d8791826a75521e'),
                     ('fn_mfin_bank_recon_summary', 'f4ef478c9d98bc2a500554bb97e0f05b')) as w(f, want)) x
  where x.got is distinct from x.want;
  if v_bad is not null then raise exception 'Changed function bodies are not the C12 versions: %.', v_bad; end if;

  select pg_get_constraintdef(c.oid) into v_def from pg_constraint c
  where c.conrelid = 'mfin.bank_reconciliation_match'::regclass and c.conname = 'chk_mfin_recon_match_confirmed_requires_gl';
  if v_def not ilike '%prestart_item_id%' then raise exception 'chk_mfin_recon_match_confirmed_requires_gl was not replaced: %.', v_def; end if;
  select pg_get_constraintdef(c.oid) into v_def from pg_constraint c
  where c.conrelid = 'mfin.bank_reconciliation_match'::regclass and c.conname = 'bank_reconciliation_match_disposition_check';
  if v_def not ilike '%BANK_CHARGE%' or v_def not ilike '%ERROR_AT_SOURCE%' then raise exception 'Disposition check not widened: %.', v_def; end if;
  if not exists (select 1 from pg_indexes where schemaname = 'mfin' and indexname = 'uq_mfin_recon_match_prestart_item_confirmed'
                 and indexdef ilike 'CREATE UNIQUE INDEX%' and indexdef ilike '%WHERE (status = ''CONFIRMED''::text)%') then
    raise exception 'uq_mfin_recon_match_prestart_item_confirmed missing.';
  end if;

  if not (select c.relrowsecurity from pg_class c where c.oid = 'mfin.bank_reconciliation_prestart_item'::regclass)
     or (select count(*) from pg_policies where schemaname = 'mfin' and tablename = 'bank_reconciliation_prestart_item') <> 3
     or not has_table_privilege('authenticated', 'mfin.bank_reconciliation_prestart_item', 'select')
     or has_table_privilege('authenticated', 'mfin.bank_reconciliation_prestart_item', 'insert')
     or has_table_privilege('authenticated', 'mfin.bank_reconciliation_prestart_item', 'update')
     or has_table_privilege('anon', 'mfin.bank_reconciliation_prestart_item', 'select') then
    raise exception 'RLS / privileges are wrong on mfin.bank_reconciliation_prestart_item.';
  end if;

  select string_agg(p.proname, ', ') into v_bad
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin'
    and p.proname in ('fn_mfin_bank_recon_match', 'fn_mfin_bank_recon_confirm_suggestion', 'fn_mfin_bank_recon_unmatch',
                      'fn_mfin_bank_recon_set_exception', 'fn_mfin_bank_recon_clear_exception', 'fn_mfin_bank_recon_add_prestart_item',
                      'fn_mfin_bank_recon_void_prestart_item', 'fn_mfin_bank_recon_submit', 'fn_mfin_bank_recon_approve',
                      'fn_mfin_bank_recon_reject', 'fn_mfin_bank_recon_certificate',
                      'fn_mfin_bank_recon_lock', 'fn_mfin_bank_recon_is_first', 'fn_mfin_bank_recon_line_in_pool',
                      'fn_mfin_recon_snapshot_hash', 'fn_mfin_guard_recon_prestart_item')
    and (not p.prosecdef or not exists (select 1 from unnest(p.proconfig) c where c like 'search_path=%')
         or has_function_privilege('anon', p.oid, 'execute')
         or has_function_privilege('authenticated', p.oid, 'execute')
              <> (p.proname not in ('fn_mfin_bank_recon_lock', 'fn_mfin_bank_recon_is_first', 'fn_mfin_bank_recon_line_in_pool',
                                    'fn_mfin_recon_snapshot_hash', 'fn_mfin_guard_recon_prestart_item')));
  if v_bad is not null then raise exception 'Function attributes or execute grants are wrong on: %.', v_bad; end if;

  -- The hash is SHA-256 of jsonb's canonical text (known vector for {"a": 1}).
  if mfin.fn_mfin_recon_snapshot_hash('{"a": 1}'::jsonb) <> 'f9d86028c6e0d64e225186f96acb69338b2c59764df79162107f5c4bb34d1310' then
    raise exception 'fn_mfin_recon_snapshot_hash does not produce SHA-256 of the canonical jsonb text.';
  end if;

  raise notice 'C12 applied: 11 workflow functions, pre-start items, unmatch/exception/approval rules; no journal touched.';
end $$;

notify pgrst, 'reload schema';

commit;
