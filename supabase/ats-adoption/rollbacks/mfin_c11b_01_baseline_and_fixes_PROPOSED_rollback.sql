-- Rollback for mfin_c11b_01_baseline_and_fixes_PROPOSED.sql
--
-- Restores, byte-for-byte, C7's fn_mfin_guard_bank_statement_locked (md5 0bcc4158...,
-- WITH its defect: every UPDATE/DELETE of mfin.bank_statement fails again) and C11's
-- fn_mfin_bank_recon_auto_match (4f5cc491...) and fn_mfin_bank_recon_summary (a492dd62...),
-- and removes the RCN-001..RCN-011 catalogue rows.
-- Refuses unless all three live bodies are C11b's, and while mfin.operation_log
-- references an RCN code (its foreign key would block the delete; those rows are history).
-- Reconciliations created meanwhile are untouched. If the SQL Editor offers "Run and
-- enable RLS", choose "Run without RLS".
begin;

do $$
declare v_md5 text;
begin
  select md5(p.prosrc) into v_md5 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_guard_bank_statement_locked';
  if v_md5 is distinct from '612331b240469f17289c12444ae5e3ba' then raise exception 'C11b rollback refused: statement-lock trigger body (md5 %) is not C11b''s. Nothing was changed.', v_md5; end if;
  select md5(p.prosrc) into v_md5 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_bank_recon_auto_match';
  if v_md5 is distinct from '2e44b33427502d7fee2612b50255fdca' then raise exception 'C11b rollback refused: auto_match body (md5 %) is not C11b''s. Nothing was changed.', v_md5; end if;
  select md5(p.prosrc) into v_md5 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_bank_recon_summary';
  if v_md5 is distinct from '3065ef2602cf7472efcad80ff3bc66dc' then raise exception 'C11b rollback refused: summary body (md5 %) is not C11b''s. Nothing was changed.', v_md5; end if;
  if to_regclass('mfin.operation_log') is not null
     and exists (select 1 from mfin.operation_log where error_code like 'RCN-%') then
    raise exception 'C11b rollback refused: mfin.operation_log references RCN codes. Nothing was changed.';
  end if;
end $$;

create or replace function mfin.fn_mfin_guard_bank_statement_locked()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_statement_id uuid;
begin
  v_statement_id := case when tg_table_name = 'bank_statement' then old.id else old.statement_id end;
  if exists (select 1 from mfin.bank_reconciliation br where br.statement_id = v_statement_id and br.status = 'APPROVED') then
    raise exception 'This statement is locked — it has an approved reconciliation.' using errcode = 'integrity_constraint_violation';
  end if;
  return coalesce(new, old);
end;
$function$;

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

delete from mfin.business_error where error_code in ('RCN-001', 'RCN-002', 'RCN-003', 'RCN-004', 'RCN-005', 'RCN-006',
                                                      'RCN-007', 'RCN-008', 'RCN-009', 'RCN-010', 'RCN-011');

do $$
declare v_md5 text;
begin
  select md5(p.prosrc) into v_md5 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_guard_bank_statement_locked';
  if v_md5 is distinct from '0bcc4158c85d0669acafffa6f3e66e5a' then raise exception 'Rollback incomplete: statement-lock trigger body md5 %.', v_md5; end if;
  select md5(p.prosrc) into v_md5 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_bank_recon_auto_match';
  if v_md5 is distinct from '4f5cc491f589b62374fb7ca139a88e88' then raise exception 'Rollback incomplete: auto_match body md5 %.', v_md5; end if;
  select md5(p.prosrc) into v_md5 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_bank_recon_summary';
  if v_md5 is distinct from 'a492dd62250815a786b3c4d864b3bc61' then raise exception 'Rollback incomplete: summary body md5 %.', v_md5; end if;
  if exists (select 1 from mfin.business_error where error_code like 'RCN-%') then raise exception 'Rollback incomplete: RCN rows remain.'; end if;
end $$;

notify pgrst, 'reload schema';

commit;
