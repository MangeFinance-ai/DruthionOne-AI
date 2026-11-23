-- Rollback for 20261013190000_mfin_fiscal_lifecycle.sql.
--
-- IRREVERSIBLE / NOT REVERSED -- read before relying on this file:
--   L1. Any fiscal_year/accounting_period row this migration's Part K backfill moved to FUTURE_OPEN or NOT_OPEN is reset to
--       OPEN by this rollback (matching every row's pre-migration state, which the migration's own header records was "every
--       fiscal_year and accounting_period row is currently OPEN" -- unverified against live, but that is what is restored).
--       period_status_event rows this migration wrote are NOT deleted: they are a durable audit trail, consistent with how
--       20260930290000's rollback leaves prior period_status_event rows alone.
--   L2. If `mfin.fn_mfin_rollover_fiscal_calendar` or `fn_mfin_soft_close_period` has already run against live data (leaving
--       real rows at SOFT_CLOSED / FUTURE_OPEN / NOT_OPEN), this rollback does NOT undo that transition -- it only removes
--       the function and the new columns/constraints. Reversing an actual rollover or soft-close that already happened is a
--       business decision, not a mechanical one; do it by hand first, BEFORE running this file.
--       ⚠️ IF YOU DO NOT: the restored fn_mfin_guard_period_status (below) checks `new.status_code not in ('OPEN','CLOSED')`
--       UNCONDITIONALLY -- not only when status_code itself changed -- because that is exactly what the function looked like
--       before this migration ever introduced the other four values. Any row left at SOFT_CLOSED/FUTURE_OPEN/NOT_OPEN will
--       therefore raise on the NEXT ordinary edit to its dates or fiscal_year_id (the trigger fires on update of those
--       columns too), even one that leaves status_code untouched -- permanently, until someone fixes that row by hand. This
--       rollback deliberately restores the OLD function byte-for-byte rather than a "safer" rewrite of it: changing what a
--       rollback restores is itself unreviewed new behaviour. Fix the data first.
--   L3. ORDER: this rollback must run BEFORE 20261013180000's rollback would matter here -- it does not, because this
--       migration added no table and changed no RLS policy; the two rollbacks are independent either order.
--
-- Safe to run when the migration was never applied: every DROP is IF EXISTS, and the backfill reversal is a no-op if no row
-- was ever changed by it.

begin;

-- Reverse Part K's backfill: every fiscal_year/accounting_period this migration touched goes back to OPEN, EXCEPT a row that
-- is CLOSED or LOCKED today (independently earned since the migration ran; not this rollback's business to undo).
update mfin.fiscal_year set status_code = 'OPEN'
where status_code in ('FUTURE_OPEN', 'NOT_OPEN')
  and exists (select 1 from mfin.period_status_event pse where pse.fiscal_year_id = mfin.fiscal_year.id and pse.action_code = 'BACKFILL');
update mfin.accounting_period set status_code = 'OPEN'
where status_code in ('FUTURE_OPEN', 'NOT_OPEN')
  and fiscal_year_id in (select pse.fiscal_year_id from mfin.period_status_event pse where pse.action_code = 'BACKFILL');

-- The provisioner, the guard triggers and fn_mfin_write_journal go back to their pre-20261013190000 shape.
drop trigger if exists trg_mfin_guard_fiscal_year_status on mfin.fiscal_year;
drop function if exists mfin.fn_mfin_guard_fiscal_year_status();
drop function if exists mfin.fn_mfin_soft_close_period(jsonb);
drop function if exists mfin.fn_mfin_rollover_fiscal_calendar(uuid, uuid);

create or replace function mfin.fn_mfin_reopen_period(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_org bigint; v_id uuid; p record; v_reason text; v_actor uuid := auth.uid();
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['accountingPeriodId','reason'], 'The reopen request');
  v_org := mfin.fn_mfin_write_org('MFIN_ADM_PERIOD', 'UPDATE');
  v_id := nullif(p_payload->>'accountingPeriodId', '')::uuid;
  v_reason := nullif(btrim(coalesce(p_payload->>'reason', '')), '');
  if v_reason is null then
    raise exception 'Say why the period is being reopened — it is recorded.' using errcode = 'null_value_not_allowed';
  end if;
  select * into p from mfin.fn_mfin_period_of_org(v_id);
  if p.organization_id is null or p.organization_id <> v_org then
    raise exception 'That accounting period does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if p.status_code = 'OPEN' then raise exception 'Period % is already open.', p.period_name; end if;
  perform set_config('mfin.period_rpc', 'on', true);
  update mfin.accounting_period set status_code = 'OPEN', closed_at = null, updated_at = now(), updated_by = v_actor where id = v_id;
  perform set_config('mfin.period_rpc', '', true);
  insert into mfin.period_status_event (organization_id, accounting_period_id, action_code, reason, created_by)
  values (v_org, v_id, 'REOPEN', v_reason, v_actor);
  return jsonb_build_object('accountingPeriodId', v_id, 'periodName', p.period_name, 'statusCode', 'OPEN');
end $$;

create or replace function mfin.fn_mfin_close_period(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_org bigint; v_id uuid; p record; v_open int; v_actor uuid := auth.uid();
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['accountingPeriodId','reason'], 'The close request');
  v_org := mfin.fn_mfin_write_org('MFIN_ADM_PERIOD', 'UPDATE');
  v_id := nullif(p_payload->>'accountingPeriodId', '')::uuid;
  select * into p from mfin.fn_mfin_period_of_org(v_id);
  if p.organization_id is null or p.organization_id <> v_org then
    raise exception 'That accounting period does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if p.status_code = 'CLOSED' then raise exception 'Period % is already closed.', p.period_name; end if;
  select (select count(*) from mfin.ar_invoice i where i.accounting_book_id = any(p.book_ids) and i.status = 'ACTIVE'
            and i.status_code not in ('VOID') and i.posted_journal_entry_id is null and i.total_txn_amount <> 0
            and i.invoice_date between p.start_date and p.end_date)
       + (select count(*) from mfin.ap_invoice i where i.accounting_book_id = any(p.book_ids) and i.status = 'ACTIVE'
            and i.status_code not in ('VOID') and i.posted_journal_entry_id is null and i.total_txn_amount <> 0
            and i.invoice_date between p.start_date and p.end_date)
       + (select count(*) from mfin.receipt r where r.accounting_book_id = any(p.book_ids) and r.status = 'ACTIVE'
            and r.status_code not in ('VOID') and r.posted_journal_entry_id is null and r.receipt_date between p.start_date and p.end_date)
       + (select count(*) from mfin.payment x where x.accounting_book_id = any(p.book_ids) and x.status = 'ACTIVE'
            and x.status_code not in ('VOID') and x.posted_journal_entry_id is null and x.payment_date between p.start_date and p.end_date)
    into v_open;
  if v_open > 0 then
    raise exception 'Period % has % document(s) that have not posted. Post them (Accounting → Post pending) before closing.',
      p.period_name, v_open using errcode = 'invalid_parameter_value';
  end if;
  perform set_config('mfin.period_rpc', 'on', true);
  update mfin.accounting_period set status_code = 'CLOSED', closed_at = now(), updated_at = now(), updated_by = v_actor where id = v_id;
  perform set_config('mfin.period_rpc', '', true);
  insert into mfin.period_status_event (organization_id, accounting_period_id, action_code, reason, created_by)
  values (v_org, v_id, 'CLOSE', nullif(btrim(coalesce(p_payload->>'reason', '')), ''), v_actor);
  return jsonb_build_object('accountingPeriodId', v_id, 'periodName', p.period_name, 'statusCode', 'CLOSED');
end $$;

create or replace function mfin.fn_mfin_guard_period_status()
returns trigger
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
begin
  if new.status_code is distinct from old.status_code
     and coalesce(current_setting('mfin.period_rpc', true), '') <> 'on' then
    raise exception 'Open and close periods with Close period / Reopen period, so the change is recorded.'
      using errcode = '42501';
  end if;
  if new.status_code not in ('OPEN','CLOSED') then
    raise exception 'A period is OPEN or CLOSED, not %.', new.status_code using errcode = 'invalid_parameter_value';
  end if;
  if old.status_code = 'CLOSED'
     and (new.start_date is distinct from old.start_date or new.end_date is distinct from old.end_date
          or new.fiscal_year_id is distinct from old.fiscal_year_id) then
    raise exception 'Period % is closed. Reopen it before changing its dates.', old.period_name using errcode = '42501';
  end if;
  return new;
end $$;

create or replace function mfin.fn_mfin_guard_journal_period()
returns trigger
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_name text; v_code text;
begin
  select ap.period_name, ap.status_code into v_name, v_code from mfin.accounting_period ap where ap.id = new.accounting_period_id;
  if v_code = 'CLOSED' then
    raise exception 'Accounting period % is closed. Post into an open period, or reopen it first.', v_name
      using errcode = 'invalid_parameter_value';
  end if;
  select ap.period_name into v_name
  from mfin.accounting_book ab
  join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
  join mfin.accounting_period ap on ap.fiscal_year_id = fy.id
  where ab.id = new.accounting_book_id and ap.status_code = 'CLOSED' and ap.status = 'ACTIVE'
    and new.journal_date between ap.start_date and ap.end_date
  limit 1;
  if v_name is not null then
    raise exception 'The date % falls in % , which is closed. Post into an open period, or reopen it first.', new.journal_date, v_name
      using errcode = 'invalid_parameter_value';
  end if;
  return new;
end $$;

create or replace function mfin.fn_mfin_ensure_fiscal_years(p_legal_entity_id uuid, p_through date, p_actor uuid)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_cal uuid; v_month int; v_day int;
  v_date date; v_start date; v_end date; v_fy uuid; v_name text;
  v_years int := 0; v_periods int := 0; v_seq int := 0; v_i int;
begin
  select le.organization_id into v_org from mfin.legal_entity le where le.id = p_legal_entity_id;
  if v_org is null then raise exception 'Legal entity % does not exist.', p_legal_entity_id; end if;

  select fc.id, fc.year_start_month, fc.year_start_day into v_cal, v_month, v_day
  from mfin.fiscal_calendar fc
  where fc.legal_entity_id = p_legal_entity_id and fc.status = 'ACTIVE'
  order by fc.created_at, fc.id limit 1;
  if v_cal is null then
    raise exception 'Legal entity % has no active fiscal calendar.', p_legal_entity_id;
  end if;
  v_month := greatest(1, least(12, coalesce(v_month, 1)));
  v_day   := greatest(1, least(28, coalesce(v_day, 1)));

  v_date := current_date;
  while v_date <= greatest(p_through, current_date) loop
    v_start := make_date(extract(year from v_date)::int, v_month, v_day);
    if v_start > v_date then v_start := (v_start - interval '1 year')::date; end if;
    v_end := (v_start + interval '1 year' - interval '1 day')::date;

    select fy.id into v_fy from mfin.fiscal_year fy
    where fy.fiscal_calendar_id = v_cal and fy.start_date <= v_date and fy.end_date >= v_date
    order by fy.start_date limit 1;

    if v_fy is null and not exists (
         select 1 from mfin.fiscal_year fy
         where fy.fiscal_calendar_id = v_cal and fy.start_date <= v_end and fy.end_date >= v_start) then
      v_name := case when v_month = 1 and v_day = 1 then 'FY' || to_char(v_start, 'YYYY')
                     else 'FY' || to_char(v_start, 'YYYY') || '-' || to_char(v_end, 'YY') end;
      insert into mfin.fiscal_year (fiscal_calendar_id, fiscal_year_name, start_date, end_date, status_code, opened_at,
                                    status, created_by, updated_by)
      values (v_cal, v_name, v_start, v_end, 'OPEN', now(), 'ACTIVE', p_actor, p_actor)
      returning id into v_fy;
      v_years := v_years + 1;
    end if;

    if v_fy is not null then
      for v_i in 1..12 loop
        if not exists (select 1 from mfin.accounting_period ap where ap.fiscal_year_id = v_fy and ap.period_number = v_i) then
          insert into mfin.accounting_period (fiscal_year_id, period_number, period_name, start_date, end_date,
                                              status_code, opened_at, status, created_by, updated_by)
          select v_fy, v_i, to_char(fy.start_date + make_interval(months => v_i - 1), 'Mon YYYY'),
                 (fy.start_date + make_interval(months => v_i - 1))::date,
                 least(fy.end_date, (fy.start_date + make_interval(months => v_i) - interval '1 day')::date),
                 'OPEN', now(), 'ACTIVE', p_actor, p_actor
          from mfin.fiscal_year fy
          where fy.id = v_fy and (fy.start_date + make_interval(months => v_i - 1))::date <= fy.end_date;
          if found then v_periods := v_periods + 1; end if;
        end if;
      end loop;

      with inserted as (
        insert into mfin.document_sequence (organization_id, legal_entity_id, document_type_code, fiscal_year_id,
                                            prefix, next_number, padding_length, reset_frequency, status,
                                            created_by, updated_by)
        select v_org, p_legal_entity_id, s.document_type_code, v_fy, rtrim(s.prefix, '-'), 1, 6, 'YEARLY', 'ACTIVE',
               p_actor, p_actor
        from mfin.fn_mfin_oob_document_type_spec() s
        where not exists (select 1 from mfin.document_sequence ds
                          where ds.organization_id = v_org and ds.legal_entity_id = p_legal_entity_id
                            and ds.document_type_code = s.document_type_code and ds.fiscal_year_id = v_fy)
        returning 1)
      select v_seq + count(*) into v_seq from inserted;
    end if;

    v_date := (v_start + interval '1 year')::date;
    v_fy := null;
  end loop;

  return jsonb_build_object('fiscal_years_created', v_years, 'periods_created', v_periods,
                            'document_sequences_created', v_seq);
end $$;

drop function if exists mfin.fn_mfin_write_journal(bigint, uuid, date, text, text, text, text, jsonb, uuid, boolean);
create function mfin.fn_mfin_write_journal(
  p_org bigint, p_book uuid, p_date date, p_number text, p_module text, p_source_type text,
  p_description text, p_lines jsonb, p_actor uuid)
returns uuid
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_je uuid := gen_random_uuid(); v_period uuid; v_batch uuid; v_ccy text; v_dr numeric; v_cr numeric;
begin
  select coalesce(sum((x->>'dr')::numeric), 0), coalesce(sum((x->>'cr')::numeric), 0) into v_dr, v_cr
  from jsonb_array_elements(p_lines) x;
  if v_dr <> v_cr or v_dr = 0 then
    raise exception 'Internal: journal % does not balance (Dr % / Cr %).', p_number, v_dr, v_cr;
  end if;
  v_period := mfin.fn_mfin_period_for_date(p_book, p_date);
  v_batch := mfin.fn_mfin_batch_for(p_org, p_book, p_date, p_module, p_actor);
  select ab.functional_currency_code into v_ccy from mfin.accounting_book ab where ab.id = p_book;
  insert into mfin.journal_entry (id, organization_id, accounting_book_id, accounting_period_id, posting_batch_id,
                                  journal_number, journal_date, source_module_code, source_document_type, source_document_id,
                                  description, transaction_currency_code, functional_currency_code, exchange_rate,
                                  status_code, posted_at, status, created_by, updated_by)
  values (v_je, p_org, p_book, v_period, v_batch, p_number, p_date, p_module, p_source_type, v_je,
          p_description, v_ccy, v_ccy, 1, 'POSTED', now(), 'ACTIVE', p_actor, p_actor);
  insert into mfin.journal_entry_line (journal_entry_id, line_number, account_id, description, debit_amount, credit_amount,
                                       customer_id, vendor_id, project_id, status, created_by, updated_by)
  select v_je, x.n, (x.v->>'a')::uuid, coalesce(nullif(x.v->>'d', ''), p_description),
         (x.v->>'dr')::numeric, (x.v->>'cr')::numeric, nullif(x.v->>'c', '')::uuid, nullif(x.v->>'v', '')::uuid,
         nullif(x.v->>'p', '')::uuid, 'ACTIVE', p_actor, p_actor
  from jsonb_array_elements(p_lines) with ordinality as x(v, n);
  return v_je;
end $$;
revoke all on function mfin.fn_mfin_write_journal(bigint, uuid, date, text, text, text, text, jsonb, uuid) from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then revoke all on function mfin.fn_mfin_write_journal(bigint, uuid, date, text, text, text, text, jsonb, uuid) from anon; end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then revoke all on function mfin.fn_mfin_write_journal(bigint, uuid, date, text, text, text, text, jsonb, uuid) from authenticated; end if;
end $$;

create or replace function mfin.fn_mfin_post_opening_balances(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_actor uuid := auth.uid(); v_le uuid; v_book uuid; v_date date; v_ob uuid;
  v_line jsonb; v_out jsonb := '[]'::jsonb; v_sum_dr numeric := 0; v_sum_cr numeric := 0; v_number text; v_je uuid; v_ob_net numeric;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['bookCode', 'asOfDate', 'lines'], 'The opening balance request');
  v_org := mfin.fn_mfin_write_org('MFIN_ADM_PERIOD', 'CREATE');
  v_book := mfin.fn_mfin_resolve_book(v_org, p_payload->>'bookCode');
  if v_book is null then raise exception 'This organization has no accounting book. Run MFIN setup first.'; end if;
  select ab.legal_entity_id into v_le from mfin.accounting_book ab where ab.id = v_book;
  v_date := coalesce(nullif(p_payload->>'asOfDate', '')::date, current_date);
  for v_line in select * from jsonb_array_elements(coalesce(p_payload->'lines', '[]'::jsonb)) loop
    v_sum_dr := v_sum_dr + coalesce((v_line->>'dr')::numeric, 0);
    v_sum_cr := v_sum_cr + coalesce((v_line->>'cr')::numeric, 0);
    v_out := v_out || jsonb_build_array(v_line);
  end loop;
  v_ob := mfin.fn_mfin_ensure_opening_equity_account(v_le, v_actor);
  if v_sum_dr <> v_sum_cr then
    v_out := v_out || jsonb_build_array(jsonb_build_object('a', v_ob, 'd', 'Opening balance equity',
               'dr', greatest(v_sum_cr - v_sum_dr, 0), 'cr', greatest(v_sum_dr - v_sum_cr, 0)));
  end if;
  v_number := mfin.fn_mfin_next_journal_number(v_org, 'OB', v_date);
  v_je := mfin.fn_mfin_write_journal(v_org, v_book, v_date, v_number, 'GL', 'OPENING_BALANCE',
                                     'Opening balances as of ' || to_char(v_date, 'YYYY-MM-DD'), v_out, v_actor);
  select coalesce(sum(l.credit_amount - l.debit_amount), 0) into v_ob_net
  from mfin.journal_entry_line l join mfin.journal_entry je on je.id = l.journal_entry_id
  where je.accounting_book_id = v_book and l.account_id = v_ob;
  return jsonb_build_object('journalEntryId', v_je, 'journalNumber', v_number, 'asOfDate', v_date, 'openingEquityNet', v_ob_net);
end $$;

-- Restores _core (the idempotency wrapper fn_mfin_create_manual_journal, 20260930239000, is never touched by the forward
-- migration or this rollback -- it already forwards every key to _core unchanged).
create or replace function mfin.fn_mfin_create_manual_journal_core(p_header jsonb, p_lines jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_actor uuid := auth.uid(); v_date date; v_desc text; v_book uuid; v_le uuid; v_chart uuid;
  v_line jsonb; v_n int := 0; v_acct record; v_dr numeric; v_cr numeric; v_out jsonb := '[]'::jsonb;
  v_proj uuid; v_cust uuid; v_vend uuid; v_number text; v_je uuid; v_sum_dr numeric := 0; v_sum_cr numeric := 0;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_header, array['journalDate', 'description', 'bookCode'], 'The journal');
  v_org := mfin.fn_mfin_write_org('MFIN_ACC_JOURNAL', 'CREATE');
  v_date := coalesce(nullif(p_header->>'journalDate', '')::date, current_date);
  v_desc := nullif(btrim(coalesce(p_header->>'description', '')), '');
  if v_desc is null then raise exception 'A journal needs a description.' using errcode = 'null_value_not_allowed'; end if;
  v_book := mfin.fn_mfin_resolve_book(v_org, p_header->>'bookCode');
  if v_book is null then raise exception 'This organization has no accounting book. Run MFIN setup first.'; end if;
  select ab.legal_entity_id into v_le from mfin.accounting_book ab where ab.id = v_book;
  select c.id into v_chart from mfin.chart_of_accounts c where c.legal_entity_id = v_le and c.status = 'ACTIVE' order by c.created_at limit 1;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) < 2 then
    raise exception 'A journal needs at least two lines.' using errcode = 'invalid_parameter_value';
  end if;

  for v_line in select * from jsonb_array_elements(p_lines) loop
    perform mfin.fn_mfin_assert_payload_keys(v_line, array['accountCode', 'debit', 'credit', 'description', 'projectCode', 'customerCode', 'vendorCode'], 'A journal line');
    v_n := v_n + 1;
    select a.* into v_acct from mfin.account a
    where a.chart_of_accounts_id = v_chart and upper(a.account_code) = upper(btrim(coalesce(v_line->>'accountCode', '')));
    if v_acct.id is null then raise exception 'Line %: unknown account %.', v_n, v_line->>'accountCode' using errcode = 'foreign_key_violation'; end if;
    if v_acct.status <> 'ACTIVE' or not v_acct.allow_posting then
      raise exception 'Line %: account % does not accept postings.', v_n, v_acct.account_code using errcode = 'invalid_parameter_value';
    end if;
    if not v_acct.allow_manual_posting or v_acct.control_account then
      raise exception 'Line %: account % is a control account; it moves only through invoices, bills, receipts and payments.',
        v_n, v_acct.account_code using errcode = 'invalid_parameter_value';
    end if;
    begin
      v_dr := coalesce(nullif(btrim(coalesce(v_line->>'debit', '')), '')::numeric, 0);
      v_cr := coalesce(nullif(btrim(coalesce(v_line->>'credit', '')), '')::numeric, 0);
    exception when others then
      raise exception 'Line %: debit and credit must be numbers.', v_n using errcode = 'invalid_parameter_value';
    end;
    if v_dr < 0 or v_cr < 0 or (v_dr = 0) = (v_cr = 0) then
      raise exception 'Line %: enter a debit or a credit — one, positive.', v_n using errcode = 'invalid_parameter_value';
    end if;
    v_proj := null; v_cust := null; v_vend := null;
    if nullif(v_line->>'projectCode', '') is not null then
      select id into v_proj from mfin.project where organization_id = v_org and upper(project_code) = upper(v_line->>'projectCode');
      if v_proj is null then raise exception 'Line %: unknown project %.', v_n, v_line->>'projectCode' using errcode = 'foreign_key_violation'; end if;
    end if;
    if nullif(v_line->>'customerCode', '') is not null then
      select id into v_cust from mfin.customer where organization_id = v_org and upper(customer_code) = upper(v_line->>'customerCode');
      if v_cust is null then raise exception 'Line %: unknown customer %.', v_n, v_line->>'customerCode' using errcode = 'foreign_key_violation'; end if;
    end if;
    if nullif(v_line->>'vendorCode', '') is not null then
      select id into v_vend from mfin.vendor where organization_id = v_org and upper(vendor_code) = upper(v_line->>'vendorCode');
      if v_vend is null then raise exception 'Line %: unknown vendor %.', v_n, v_line->>'vendorCode' using errcode = 'foreign_key_violation'; end if;
    end if;
    if v_acct.project_required and v_proj is null then raise exception 'Line %: account % needs a project.', v_n, v_acct.account_code; end if;
    if v_acct.customer_required and v_cust is null then raise exception 'Line %: account % needs a customer.', v_n, v_acct.account_code; end if;
    if v_acct.vendor_required and v_vend is null then raise exception 'Line %: account % needs a vendor.', v_n, v_acct.account_code; end if;
    v_sum_dr := v_sum_dr + v_dr; v_sum_cr := v_sum_cr + v_cr;
    v_out := v_out || jsonb_build_array(jsonb_build_object('a', v_acct.id, 'd', nullif(btrim(coalesce(v_line->>'description', '')), ''),
               'dr', v_dr, 'cr', v_cr, 'c', v_cust, 'v', v_vend, 'p', v_proj));
  end loop;
  if v_sum_dr <> v_sum_cr then
    raise exception 'The journal does not balance: debits % and credits %.', v_sum_dr, v_sum_cr using errcode = 'invalid_parameter_value';
  end if;
  v_number := mfin.fn_mfin_next_journal_number(v_org, 'MJ', v_date);
  v_je := mfin.fn_mfin_write_journal(v_org, v_book, v_date, v_number, 'GL', 'MANUAL_JOURNAL', v_desc, v_out, v_actor);
  return jsonb_build_object('journalEntryId', v_je, 'journalNumber', v_number, 'total', v_sum_dr);
end $$;

-- New columns and constraints.
alter table mfin.fiscal_year       drop constraint if exists fiscal_year_status_code_vocabulary;
alter table mfin.accounting_period drop constraint if exists accounting_period_status_code_vocabulary;
drop index if exists mfin.fiscal_year_one_open_per_calendar;
drop index if exists mfin.fiscal_year_one_future_open_per_calendar;
alter table mfin.period_status_event drop constraint if exists period_status_event_exactly_one_target;
alter table mfin.period_status_event drop constraint if exists period_status_event_action_code_check;
-- ⚠️ NOT VALID: this migration's own rows (BACKFILL, and SOFT_CLOSE/ROLLOVER if fn_mfin_soft_close_period /
-- fn_mfin_rollover_fiscal_calendar ever ran) are kept, not deleted (L2 above) -- a validating ADD CONSTRAINT would scan
-- every existing row and abort the whole rollback the first time one of those rows exists, which L2 says is exactly when
-- this file is actually needed. NOT VALID still enforces the narrower vocabulary on every row written AFTER this point.
alter table mfin.period_status_event add constraint period_status_event_action_code_check check (action_code in ('CLOSE','REOPEN')) not valid;
-- accounting_period_id stays nullable and fiscal_year_id/from/to columns stay -- dropping them would discard the BACKFILL /
-- ROLLOVER rows' detail. If this rollback runs before any such row exists (the "never applied" case), they are simply unused.
alter table mfin.fiscal_year       drop column if exists soft_closed_at;
alter table mfin.fiscal_year       drop column if exists locked_at;
alter table mfin.accounting_period drop column if exists soft_closed_at;
alter table mfin.accounting_period drop column if exists locked_at;
alter table mfin.journal_entry     drop column if exists is_adjustment;

commit;
