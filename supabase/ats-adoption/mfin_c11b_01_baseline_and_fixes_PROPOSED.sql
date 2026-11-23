-- Druthion One / MFin — C11b: statement-lock fix, RCN error codes, first-reconciliation baseline.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c11b_01_baseline_and_fixes_PROPOSED_rollback.sql
--
-- ⚠️ SQL EDITOR: if it offers "Run and enable RLS", choose "Run without RLS". This file
--    creates no table.
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. It writes no journal.
--
-- ============================================================================
-- PART A — fix C7's fn_mfin_guard_bank_statement_locked (live defect)
-- ============================================================================
-- C7's body computed
--   v_statement_id := case when tg_table_name = 'bank_statement' then old.id else old.statement_id end;
-- PL/pgSQL resolves every record field an expression names, so on mfin.bank_statement
-- (which has no statement_id) it raised 'record "old" has no field "statement_id"' on
-- EVERY UPDATE and DELETE: no statement could be edited, and C8's and C8z's rollbacks
-- could not delete their statement. The fix is one IF with one assignment per table;
-- nothing else in the body changes. md5(prosrc): C7 0bcc4158c85d0669acafffa6f3e66e5a ->
-- C11b 612331b240469f17289c12444ae5e3ba. PART E proves the fix on a real statement row
-- inside a subtransaction that is rolled back.
--
-- ============================================================================
-- PART B — RCN-001..RCN-011 in mfin.business_error
-- ============================================================================
-- From the playbook (02_Build_Prompts P7B, 03_Role_Journeys): 001 one PRIMARY book,
-- 002 opening continuity, 003 GL account set up for reconciliation, 004 statement
-- arithmetic, 006 undocumented bank lines block submit, 007 adjustments, 008 approver
-- separation, 009 already confirmed, 011 currency. The playbook names no RCN-005 or
-- RCN-010 and uses RCN-007 two ways; this file defines (flagged for the owner):
--   RCN-005  the difference is not 0.00 (L9);
--   RCN-007  one row for both uses: adjustment pending approval, or its journal would
--            duplicate an existing receipt/payment;
--   RCN-010  first reconciliation: GL balance at the baseline date <> statement opening
--            (the new rule below; RCN-002 is its counterpart once an approved
--            reconciliation exists).
-- C11's own raises keep their messages (they already start with the RCN code);
-- fn_mfin_bank_recon_summary now reports its gates with the catalogue's message and
-- corrective action.
--
-- ============================================================================
-- PART C/D — the first-reconciliation baseline rule in the C11 functions
-- ============================================================================
-- A reconciliation is the account's FIRST when no APPROVED reconciliation of the account
-- has an earlier period end. Its baseline date is period_start - 1 (the day before the
-- statement period). On a first reconciliation:
--   - GL lines dated on or before the baseline are treated as cleared by the statement's
--     opening balance: they leave the auto-match GL pool and the outstanding-GL items;
--   - lines of EARLIER statements leave the bank pool too (also cleared by that opening).
--     ⚠️ This half goes one step beyond the owner's wording (which names GL lines); without
--     it, an earlier statement's lines would count as unmatched bank items while the GL
--     movements they correspond to were excluded, so the proof could never balance.
--   - the summary checks GL balance at the baseline = statement opening. A mismatch is its
--     own gate, RCN-010, with both figures and the mismatch; it is never netted into the
--     difference (difference = C + U_gl - U_st - G is computed exactly as before, G being
--     the whole GL balance at period end).
-- On later reconciliations nothing changes, except a new RCN-002 gate when the opening
-- differs from the last approved closing.
-- The summary also gains: 'baseline' {firstReconciliation, baselineDate,
-- glBalanceAtBaseline, statementOpening, baselineMatches, clearedGlLines, clearedGlTotal,
-- priorApprovedClosing}, 'gates' [{code, message, correctiveAction, detail}] (RCN-010,
-- RCN-002, RCN-005, RCN-006 — undocumented bank lines; with no exception function yet,
-- every unmatched bank line counts) and 'submittable' (= no gate). auto_match's result
-- gains firstReconciliation and baselineDate. Every other key and behaviour is unchanged.
-- md5(prosrc): auto_match C11 4f5cc491f589b62374fb7ca139a88e88 -> C11b 2e44b33427502d7fee2612b50255fdca;
--              summary    C11 a492dd62250815a786b3c4d864b3bc61 -> C11b 3065ef2602cf7472efcad80ff3bc66dc.
-- ⚠️ A consequence to know: an item dated before the first period that clears the bank in
-- the period (a late-January cheque cashed in February) cannot be outstanding on the first
-- reconciliation; it shows up as an RCN-010 baseline mismatch instead.
--
-- Schema: mfin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_md5 text; v_missing text;
begin
  select md5(p.prosrc) into v_md5 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin' and p.proname = 'fn_mfin_guard_bank_statement_locked';
  if v_md5 = '612331b240469f17289c12444ae5e3ba' then raise exception 'C11b preflight: already applied (statement-lock trigger has the C11b body). Nothing was changed.'; end if;
  if v_md5 is distinct from '0bcc4158c85d0669acafffa6f3e66e5a' then
    raise exception 'C11b preflight (drift): fn_mfin_guard_bank_statement_locked body md5 % is not C7''s 0bcc4158c85d0669acafffa6f3e66e5a. Nothing was changed.', v_md5;
  end if;
  select md5(p.prosrc) into v_md5 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin' and p.proname = 'fn_mfin_bank_recon_auto_match';
  if v_md5 is distinct from '4f5cc491f589b62374fb7ca139a88e88' then
    raise exception 'C11b preflight (drift): fn_mfin_bank_recon_auto_match body md5 % is not C11''s 4f5cc491f589b62374fb7ca139a88e88. Nothing was changed.', v_md5;
  end if;
  select md5(p.prosrc) into v_md5 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin' and p.proname = 'fn_mfin_bank_recon_summary';
  if v_md5 is distinct from 'a492dd62250815a786b3c4d864b3bc61' then
    raise exception 'C11b preflight (drift): fn_mfin_bank_recon_summary body md5 % is not C11''s a492dd62250815a786b3c4d864b3bc61. Nothing was changed.', v_md5;
  end if;

  select string_agg(e.c, ', ') into v_missing
  from unnest(array['error_code', 'area', 'message', 'corrective_action', 'sqlstate_code', 'severity', 'status']) e(c)
  where not exists (select 1 from information_schema.columns ic where ic.table_schema = 'mfin' and ic.table_name = 'business_error' and ic.column_name = e.c);
  if v_missing is not null then raise exception 'C11b preflight: mfin.business_error is missing column(s): %. Nothing was changed.', v_missing; end if;
  select string_agg(error_code, ', ') into v_missing from mfin.business_error where error_code like 'RCN-%';
  if v_missing is not null then raise exception 'C11b preflight: mfin.business_error already has RCN rows: %. Nothing was changed.', v_missing; end if;

  perform set_config('c11b.journal_baseline',
    (select count(*) from mfin.journal_entry)::text || '/' || (select count(*) from mfin.journal_entry_line)::text, true);
end $$;

-- ============================================================================
-- PART 2 — (A) the statement-lock trigger function, fixed.
-- ============================================================================
create or replace function mfin.fn_mfin_guard_bank_statement_locked()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_statement_id uuid;
begin
  -- C11b: one assignment per table. C7 computed this in a single CASE that named
  -- old.statement_id; PL/pgSQL resolves every record field an expression names, so on
  -- bank_statement rows (no statement_id) it raised 'record "old" has no field
  -- "statement_id"' on every UPDATE and DELETE.
  if tg_table_name = 'bank_statement' then
    v_statement_id := old.id;
  else
    v_statement_id := old.statement_id;
  end if;
  if exists (select 1 from mfin.bank_reconciliation br where br.statement_id = v_statement_id and br.status = 'APPROVED') then
    raise exception 'This statement is locked — it has an approved reconciliation.' using errcode = 'integrity_constraint_violation';
  end if;
  return coalesce(new, old);
end;
$function$;

-- ============================================================================
-- PART 3 — (B) RCN-001..RCN-011.
-- ============================================================================
insert into mfin.business_error (error_code, area, message, corrective_action, sqlstate_code, severity, status) values
  ('RCN-001', 'RECONCILIATION', 'This bank account''s legal entity must have exactly one active PRIMARY accounting book.',
   'Create the PRIMARY book, or deactivate or retype the extra one, under Administration, Accounting Books.', '23514', 'ERROR', true),
  ('RCN-002', 'RECONCILIATION', 'The statement''s opening balance does not equal the closing balance of the last approved reconciliation for this bank account.',
   'Check for a missing or duplicated statement between the two periods; correct the statement or record an attested opening.', '23514', 'ERROR', true),
  ('RCN-003', 'RECONCILIATION', 'This bank account''s GL account is not set up for reconciliation: it must require reconciliation and must not be a control account.',
   'Correct the account in the chart of accounts, or link the bank account to its proper bank GL account.', '23514', 'ERROR', true),
  ('RCN-004', 'RECONCILIATION', 'The statement does not add up: the opening balance plus its lines does not equal its closing balance.',
   'Re-import the statement, or correct its stated opening or closing balance.', '23514', 'ERROR', true),
  ('RCN-005', 'RECONCILIATION', 'The reconciliation does not balance: the difference is not 0.00.',
   'Match, document or adjust the remaining items until the difference is exactly 0.00.', '23514', 'ERROR', true),
  ('RCN-006', 'RECONCILIATION', 'Some bank lines are neither matched nor documented.',
   'Match each remaining bank line, or record an exception with a disposition and a note.', '23514', 'ERROR', true),
  ('RCN-007', 'RECONCILIATION', 'An adjustment is not acceptable yet: it is pending approval, or its journal would duplicate an existing receipt or payment.',
   'Have a Controller approve the pending adjustments; link the existing receipt or payment instead of a duplicate journal.', '23514', 'ERROR', true),
  ('RCN-008', 'RECONCILIATION', 'You cannot approve a reconciliation you prepared or submitted.',
   'Ask another user with approval rights to approve it.', '42501', 'ERROR', true),
  ('RCN-009', 'RECONCILIATION', 'That bank line or GL line is already confirmed in another match.',
   'Refresh the workspace; unconfirm the other match first if this pairing is the right one.', '23505', 'ERROR', true),
  ('RCN-010', 'RECONCILIATION', 'First reconciliation: the GL balance on the day before the statement period does not equal the statement''s opening balance.',
   'Post the bank account''s opening balance, or correct earlier GL activity, so the book balance on that date equals the statement opening.', '23514', 'ERROR', true),
  ('RCN-011', 'RECONCILIATION', 'The bank account''s currency differs from the book''s functional currency.',
   'Reconcile this account in a book with the same functional currency.', '23514', 'ERROR', true);

-- ============================================================================
-- PART 4 — (C) fn_mfin_bank_recon_auto_match with the baseline rule.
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
    and (v_baseline is null or v.posting_date > v_baseline)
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
    'firstReconciliation', v_first, 'baselineDate', v_baseline,
    'changed', (v_removed + v_new_suggested + v_new_confirmed) > 0,
    'confirmedThisRun', v_new_confirmed, 'suggestedAdded', v_new_suggested, 'suggestedRemoved', v_removed,
    'byRule', v_by_rule, 'matches', v_matches);
end;
$function$;

-- ============================================================================
-- PART 5 — (D) fn_mfin_bank_recon_summary with the baseline proof and gates.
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
  v_first boolean;
  v_baseline date;
  v_base_gl numeric;
  v_cleared_count int := 0;
  v_cleared_total numeric := 0;
  v_prior_closing numeric;
  v_gates jsonb;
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
    and (bs.id = v_cur.id or (not v_first and bs.period_to < v_cur.period_from))
    and not exists (select 1 from mfin.bank_reconciliation_match m where m.statement_line_id = bsl.id and m.status = 'CONFIRMED');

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
                                                'statementOpening', v_r.statement_opening,
                                                'mismatch', v_base_gl - v_r.statement_opening) as detail
    where v_first and v_base_gl is distinct from v_r.statement_opening
    union all
    select 'RCN-002', jsonb_build_object('priorApprovedClosing', v_prior_closing, 'statementOpening', v_r.statement_opening)
    where not v_first and v_prior_closing is distinct from v_r.statement_opening
    union all
    select 'RCN-005', jsonb_build_object('difference', v_diff) where v_diff <> 0
    union all
    select 'RCN-006', jsonb_build_object('unmatchedBankLines', jsonb_array_length(v_st_items)) where jsonb_array_length(v_st_items) > 0
  ) g
  left join mfin.business_error be on be.error_code = g.code;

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
    'baseline', jsonb_build_object('firstReconciliation', v_first, 'baselineDate', v_baseline,
                                   'glBalanceAtBaseline', v_base_gl, 'statementOpening', v_r.statement_opening,
                                   'baselineMatches', case when v_first then v_base_gl = v_r.statement_opening end,
                                   'clearedGlLines', v_cleared_count, 'clearedGlTotal', v_cleared_total,
                                   'priorApprovedClosing', v_prior_closing),
    'gates', v_gates,
    'submittable', jsonb_array_length(v_gates) = 0,
    'matchCounts', v_counts);
end;
$function$;

-- ============================================================================
-- PART 6 — (E) Closing assertions. Catalog and table reads, plus one rolled-back probe
-- UPDATE; nothing here calls a function that reads auth.uid().
-- ============================================================================
do $$
declare v_md5 text; v_stmt uuid;
begin
  if (select count(*) from mfin.journal_entry)::text || '/' || (select count(*) from mfin.journal_entry_line)::text
     <> current_setting('c11b.journal_baseline') then
    raise exception 'Journal tables changed during C11b.';
  end if;

  select md5(p.prosrc) into v_md5 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_guard_bank_statement_locked';
  if v_md5 is distinct from '612331b240469f17289c12444ae5e3ba' then raise exception 'Statement-lock trigger body md5 is %.', v_md5; end if;
  select md5(p.prosrc) into v_md5 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_bank_recon_auto_match';
  if v_md5 is distinct from '2e44b33427502d7fee2612b50255fdca' then raise exception 'auto_match body md5 is %.', v_md5; end if;
  select md5(p.prosrc) into v_md5 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_bank_recon_summary';
  if v_md5 is distinct from '3065ef2602cf7472efcad80ff3bc66dc' then raise exception 'summary body md5 is %.', v_md5; end if;

  if (select count(*) from pg_trigger where tgname in ('trg_mfin_guard_bank_statement_locked', 'trg_mfin_guard_bank_statement_line_locked') and tgenabled = 'O') <> 2 then
    raise exception 'The two statement-lock triggers are not both attached and enabled.';
  end if;
  if not has_function_privilege('authenticated', 'mfin.fn_mfin_bank_recon_auto_match(uuid)', 'execute')
     or not has_function_privilege('authenticated', 'mfin.fn_mfin_bank_recon_summary(uuid)', 'execute')
     or has_function_privilege('anon', 'mfin.fn_mfin_bank_recon_auto_match(uuid)', 'execute')
     or has_function_privilege('anon', 'mfin.fn_mfin_bank_recon_summary(uuid)', 'execute') then
    raise exception 'C11 function execute grants changed.';
  end if;

  if (select count(*) from mfin.business_error where error_code ~ '^RCN-0(0[1-9]|1[01])$' and status = true
      and area = 'RECONCILIATION' and btrim(message) <> '' and btrim(coalesce(corrective_action, '')) <> '') <> 11 then
    raise exception 'Expected 11 active RCN-001..RCN-011 rows with message and corrective action.';
  end if;

  -- The fix, proven: a no-change UPDATE of a real statement row must now pass the trigger.
  -- It runs in a subtransaction that is always rolled back, so no row is changed.
  -- (a statement with an APPROVED reconciliation is locked by design, so it is not used)
  select bs.id into v_stmt from mfin.bank_statement bs
  where not exists (select 1 from mfin.bank_reconciliation r where r.statement_id = bs.id and r.status = 'APPROVED')
  order by bs.id limit 1;
  if v_stmt is not null then
    begin
      update mfin.bank_statement set status = status where id = v_stmt;
      raise exception 'c11b_probe_passed';
    exception when others then
      if sqlerrm <> 'c11b_probe_passed' then
        raise exception 'The fixed statement-lock trigger still rejects an UPDATE of mfin.bank_statement: %', sqlerrm;
      end if;
    end;
  end if;

  raise notice 'C11b applied: statement-lock trigger fixed (probe UPDATE % and rolled back), 11 RCN codes, baseline rule in auto_match/summary. No journal touched.',
    case when v_stmt is null then 'skipped: no statement exists' else 'passed' end;
end $$;

notify pgrst, 'reload schema';

commit;
