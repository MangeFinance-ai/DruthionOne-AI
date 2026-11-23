-- Rollback for mfin_c12_01_recon_workflow_PROPOSED.sql
--
-- Restores byte-for-byte: fn_mfin_guard_recon_match_immutable (C7, 69800c04...),
-- fn_mfin_guard_recon_match_alignment (C11, 25a939b0...), fn_mfin_bank_recon_auto_match and
-- fn_mfin_bank_recon_summary (C11b, 2e44b334... / 3065ef26...) and C7's two match-table
-- constraints; drops C12's eleven functions, four helpers, the pre-start table, the
-- match column and its index.
-- REFUSES, changing nothing, while data depends on what C12 added: any pre-start item, any
-- match naming one, or any exception using a disposition C7 did not allow. Reconciliations,
-- events and approved snapshots stay as they are (approved rows stay immutable under C7).
-- If the SQL Editor offers "Run and enable RLS", choose "Run without RLS".
begin;

do $$
declare v_bad text;
begin
  select string_agg(x.f, ', ') into v_bad
  from (select f, want, (select md5(p.prosrc) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = f) as got
        from (values ('fn_mfin_guard_recon_match_immutable', '1d0b609d96e8fb771c2dcf8f3f4d862e'),
                     ('fn_mfin_guard_recon_match_alignment', '8f30014268e3d5a6b058e7ff47b9880c'),
                     ('fn_mfin_bank_recon_auto_match', 'c611c0f1a76e1cad0d8791826a75521e'),
                     ('fn_mfin_bank_recon_summary', 'f4ef478c9d98bc2a500554bb97e0f05b')) as w(f, want)) x
  where x.got is distinct from x.want;
  if v_bad is not null then raise exception 'C12 rollback refused: not the C12 bodies: %. Nothing was changed.', v_bad; end if;
  if exists (select 1 from mfin.bank_reconciliation_prestart_item) then
    raise exception 'C12 rollback refused: pre-start items exist (they are records; this rollback would drop them). Nothing was changed.';
  end if;
  if exists (select 1 from mfin.bank_reconciliation_match where prestart_item_id is not null) then
    raise exception 'C12 rollback refused: matches name pre-start items. Nothing was changed.';
  end if;
  if exists (select 1 from mfin.bank_reconciliation_match where disposition in ('BANK_CHARGE', 'INTEREST', 'NSF_RETURN', 'ERROR_BANK')) then
    raise exception 'C12 rollback refused: exceptions use dispositions C7 does not allow. Nothing was changed.';
  end if;
end $$;

create or replace function mfin.fn_mfin_guard_recon_match_immutable()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
begin
  if old.status = 'CONFIRMED' then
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

drop function mfin.fn_mfin_bank_recon_match(uuid, uuid, uuid, uuid);
drop function mfin.fn_mfin_bank_recon_confirm_suggestion(uuid, uuid);
drop function mfin.fn_mfin_bank_recon_unmatch(uuid, uuid);
drop function mfin.fn_mfin_bank_recon_set_exception(uuid, uuid, text, text, uuid);
drop function mfin.fn_mfin_bank_recon_clear_exception(uuid, uuid);
drop function mfin.fn_mfin_bank_recon_add_prestart_item(uuid, date, numeric, text, text);
drop function mfin.fn_mfin_bank_recon_void_prestart_item(uuid, uuid);
drop function mfin.fn_mfin_bank_recon_submit(uuid, integer);
drop function mfin.fn_mfin_bank_recon_approve(uuid, integer);
drop function mfin.fn_mfin_bank_recon_reject(uuid, text, integer);
drop function mfin.fn_mfin_bank_recon_certificate(uuid);
drop function mfin.fn_mfin_bank_recon_lock(uuid, bigint, text, integer);
drop function mfin.fn_mfin_bank_recon_line_in_pool(mfin.bank_reconciliation, uuid);
drop function mfin.fn_mfin_bank_recon_is_first(uuid, date);
drop function mfin.fn_mfin_recon_snapshot_hash(jsonb);

alter table mfin.bank_reconciliation_match drop constraint bank_reconciliation_match_disposition_check;
alter table mfin.bank_reconciliation_match add constraint bank_reconciliation_match_disposition_check check (
  disposition in ('TIMING', 'ADJUSTMENT_JOURNAL', 'NSF_REVERSAL', 'UNIDENTIFIED', 'DUPLICATE', 'ERROR_AT_SOURCE'));
alter table mfin.bank_reconciliation_match drop constraint chk_mfin_recon_match_confirmed_requires_gl;
alter table mfin.bank_reconciliation_match add constraint chk_mfin_recon_match_confirmed_requires_gl check (
  status <> 'CONFIRMED' or (gl_line_id is not null and statement_amount = gl_amount));
drop index mfin.uq_mfin_recon_match_prestart_item_confirmed;
alter table mfin.bank_reconciliation_match drop column prestart_item_id;
drop table mfin.bank_reconciliation_prestart_item;
drop function mfin.fn_mfin_guard_recon_prestart_item();

do $$
declare v_bad text;
begin
  select string_agg(x.f, ', ') into v_bad
  from (select f, want, (select md5(p.prosrc) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = f) as got
        from (values ('fn_mfin_guard_recon_match_immutable', '69800c04cd8587605c895f6c3eed8bba'),
                     ('fn_mfin_guard_recon_match_alignment', '25a939b0d98191a586dfe4f2eb9558b6'),
                     ('fn_mfin_bank_recon_auto_match', '2e44b33427502d7fee2612b50255fdca'),
                     ('fn_mfin_bank_recon_summary', '3065ef2602cf7472efcad80ff3bc66dc')) as w(f, want)) x
  where x.got is distinct from x.want;
  if v_bad is not null then raise exception 'Rollback incomplete: bodies not restored: %.', v_bad; end if;
  if (select pg_get_constraintdef(c.oid) from pg_constraint c where c.conrelid = 'mfin.bank_reconciliation_match'::regclass
      and c.conname = 'bank_reconciliation_match_disposition_check')
     <> 'CHECK ((disposition = ANY (ARRAY[''TIMING''::text, ''ADJUSTMENT_JOURNAL''::text, ''NSF_REVERSAL''::text, ''UNIDENTIFIED''::text, ''DUPLICATE''::text, ''ERROR_AT_SOURCE''::text])))'
     or (select pg_get_constraintdef(c.oid) from pg_constraint c where c.conrelid = 'mfin.bank_reconciliation_match'::regclass
         and c.conname = 'chk_mfin_recon_match_confirmed_requires_gl')
     <> 'CHECK (((status <> ''CONFIRMED''::text) OR ((gl_line_id IS NOT NULL) AND (statement_amount = gl_amount))))' then
    raise exception 'Rollback incomplete: C7 constraint definitions not restored exactly.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
