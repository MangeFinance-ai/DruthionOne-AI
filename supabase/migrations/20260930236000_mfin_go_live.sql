-- ═══════════════════════════════════════════════════════════════════════════════
-- 20260930236000  —  MFIN GO-LIVE: period close, manual journals, opening balances
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- THE GAP
--   · Nothing closes a month. `accounting_period.status_code` exists ('OPEN'),
--     but no posting path looks at it, and anyone with the Fiscal Periods screen
--     can flip it by hand — so a "closed" September still accepts invoices.
--   · There is no way to post a journal that is not an invoice, bill, receipt or
--     payment: no accruals, no corrections, no depreciation.
--   · A customer moving from another system cannot bring their balances: no
--     opening trial balance, no open invoices / bills carried over.
--
-- WHAT THIS DOES
--   PART 1  CLOSE / REOPEN. fn_mfin_close_period / fn_mfin_reopen_period (UPDATE
--           on MFIN_ADM_PERIOD; reopening needs a reason) with an audit trail in
--           mfin.period_status_event. Status changes are RPC-only (a trigger
--           refuses a direct UPDATE of status_code). A guard on journal_entry
--           refuses ANY posting — documents, credit notes, reversals, manual or
--           opening journals — into a closed period, or dated inside a closed
--           period of the same book.
--   PART 2  MANUAL JOURNALS. fn_mfin_create_manual_journal (CREATE on
--           MFIN_ACC_JOURNAL): balanced, ≥ 2 lines, postable accounts that allow
--           manual posting, NEVER a control account (receivables and payables
--           move only through their documents), numbered MJ-YYYY-NNNNNN.
--           fn_mfin_reverse_journal_entry reverses a manual or opening journal.
--   PART 3  OPENING BALANCES. fn_mfin_post_opening_balances (CREATE on
--           MFIN_ADM_IMPORT): the trial balance at the cut-over date for every
--           account EXCEPT the receivable/payable control accounts, balanced
--           automatically to 3900 Opening Balance Equity (created on first use).
--           Fiscal years are created back to the cut-over date if needed.
--           Open invoices and bills come in through Import ('open-ar',
--           'open-ap'): each becomes a real invoice/bill posted against 3900, so
--           ageing, collections and payments work on them from day one. When the
--           trial balance and the open items agree, 3900 nets to zero — the
--           response reports it.
--
-- APPLY:    after 20260930235000, as postgres
-- ROLLBACK: supabase/rollbacks/20260930236000_mfin_go_live_rollback.sql
-- VERIFY:   supabase/probes/mfin_go_live_verify.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

do $pre$
begin
  if current_user <> 'postgres' then raise exception 'PREFLIGHT P0 FAILED: apply as postgres, not %.', current_user; end if;
  if to_regprocedure('mfin.fn_mfin_has_privilege(bigint,text[],text)') is null then
    raise exception 'PREFLIGHT P1 FAILED: apply 20260930235000 first.';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'MFIN_ACC_JOURNAL')
     or not exists (select 1 from admin.application_interface where interface_code = 'MFIN_ADM_PERIOD') then
    raise exception 'PREFLIGHT P2 FAILED: MFIN_ACC_JOURNAL / MFIN_ADM_PERIOD interfaces are missing.';
  end if;
  raise notice 'PREFLIGHT PASSED.';
end $pre$;

-- Originals of every routine this migration redefines, for the rollback.
create table if not exists mfin.go_live_backup (
  signature text primary key,
  definition text not null,
  saved_at timestamptz not null default now()
);
alter table mfin.go_live_backup enable row level security;
revoke all on mfin.go_live_backup from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then execute 'revoke all on mfin.go_live_backup from anon'; end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then execute 'revoke all on mfin.go_live_backup from authenticated'; end if;
end $$;
insert into mfin.go_live_backup (signature, definition)
select p.oid::regprocedure::text, pg_get_functiondef(p.oid)
from pg_proc p
where p.oid in ('mfin.fn_mfin_import_run(text,text,jsonb,boolean)'::regprocedure,
                'mfin.fn_mfin_import_field_spec(text)'::regprocedure)
on conflict (signature) do nothing;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 1 — close / reopen
-- ═══════════════════════════════════════════════════════════════════════════════
create table if not exists mfin.period_status_event (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  accounting_period_id uuid not null references mfin.accounting_period(id),
  action_code text not null check (action_code in ('CLOSE','REOPEN')),
  reason text,
  created_at timestamptz not null default now(),
  created_by uuid not null
);
create index if not exists period_status_event_period_idx on mfin.period_status_event (accounting_period_id, created_at);
alter table mfin.period_status_event enable row level security;
drop policy if exists mfin_period_status_event_select on mfin.period_status_event;
create policy mfin_period_status_event_select on mfin.period_status_event for select to authenticated
  using (organization_id = any ((select mfin.fn_mfin_privileged_orgs(array['MFIN_ADM_PERIOD'], 'READ'))::bigint[]));
revoke all on mfin.period_status_event from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then execute 'revoke all on mfin.period_status_event from anon'; end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'revoke all on mfin.period_status_event from authenticated';
    execute 'grant select on mfin.period_status_event to authenticated';
  end if;
end $$;

-- status_code changes only through the RPCs below (they set mfin.period_rpc).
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
  -- A closed period's boundaries are part of what was closed: moving them
  -- would move postings in or out of it without reopening anything.
  if old.status_code = 'CLOSED'
     and (new.start_date is distinct from old.start_date or new.end_date is distinct from old.end_date
          or new.fiscal_year_id is distinct from old.fiscal_year_id) then
    raise exception 'Period % is closed. Reopen it before changing its dates.', old.period_name using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists trg_mfin_guard_period_status on mfin.accounting_period;
create trigger trg_mfin_guard_period_status before update of status_code, start_date, end_date, fiscal_year_id on mfin.accounting_period
  for each row execute function mfin.fn_mfin_guard_period_status();

-- Nothing posts into a closed period — whichever path is posting.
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
drop trigger if exists trg_mfin_guard_journal_period on mfin.journal_entry;
create trigger trg_mfin_guard_journal_period before insert on mfin.journal_entry
  for each row execute function mfin.fn_mfin_guard_journal_period();

create or replace function mfin.fn_mfin_period_of_org(p_period uuid)
returns table (organization_id bigint, period_name text, status_code text, start_date date, end_date date, book_ids uuid[])
language sql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
  select le.organization_id, ap.period_name, ap.status_code, ap.start_date, ap.end_date,
         array(select ab.id from mfin.accounting_book ab where ab.fiscal_calendar_id = fc.id)
  from mfin.accounting_period ap
  join mfin.fiscal_year fy on fy.id = ap.fiscal_year_id
  join mfin.fiscal_calendar fc on fc.id = fy.fiscal_calendar_id
  join mfin.legal_entity le on le.id = fc.legal_entity_id
  where ap.id = p_period
$$;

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
  -- every document dated in the period must have posted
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

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 2 — manual journals
-- ═══════════════════════════════════════════════════════════════════════════════

-- Writes one balanced journal from a jsonb line list (internal). Lines:
-- {a: account uuid, d: description, dr, cr, c: customer, v: vendor, p: project}
create or replace function mfin.fn_mfin_write_journal(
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

-- MJ-YYYY-NNNNNN / OB-YYYY-NNNNNN, per organization, under a lock.
create or replace function mfin.fn_mfin_next_journal_number(p_org bigint, p_prefix text, p_date date)
returns text
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_stem text := p_prefix || '-' || to_char(p_date, 'YYYY') || '-'; v_n int;
begin
  perform pg_advisory_xact_lock(hashtextextended('mfin.journal_number:' || p_org || ':' || v_stem, 0));
  select coalesce(max(substr(journal_number, length(v_stem) + 1)::int), 0) + 1 into v_n
  from mfin.journal_entry where organization_id = p_org and journal_number like v_stem || '%'
    and substr(journal_number, length(v_stem) + 1) ~ '^\d+$';
  return v_stem || lpad(v_n::text, 6, '0');
end $$;

create or replace function mfin.fn_mfin_create_manual_journal(p_header jsonb, p_lines jsonb)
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
  perform mfin.fn_mfin_assert_payload_keys(p_header, array['journalDate','description','bookCode'], 'The journal');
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
    perform mfin.fn_mfin_assert_payload_keys(v_line, array['accountCode','debit','credit','description','projectCode','customerCode','vendorCode'], 'A journal line');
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

create or replace function mfin.fn_mfin_reverse_journal_entry(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_org bigint; v_id uuid; v_date date; v_reason text; je record; v_rev uuid;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['journalEntryId','reversalDate','reason'], 'The reversal');
  v_org := mfin.fn_mfin_write_org('MFIN_ACC_JOURNAL', 'CREATE');
  v_id := nullif(p_payload->>'journalEntryId', '')::uuid;
  v_date := coalesce(nullif(p_payload->>'reversalDate', '')::date, current_date);
  v_reason := nullif(btrim(coalesce(p_payload->>'reason', '')), '');
  if v_reason is null then raise exception 'A reason is required to reverse a journal.' using errcode = 'null_value_not_allowed'; end if;
  select * into je from mfin.journal_entry where id = v_id;
  if je.id is null or je.organization_id <> v_org then
    raise exception 'That journal does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if je.source_document_type not in ('MANUAL_JOURNAL','OPENING_BALANCE') then
    raise exception 'Journal % belongs to a document (%). Void or credit the document instead.', je.journal_number, je.source_document_type
      using errcode = 'invalid_parameter_value';
  end if;
  if je.reversal_journal_entry_id is not null then raise exception 'Journal % is already reversed.', je.journal_number; end if;
  if je.journal_number like '%-REV' then raise exception 'Journal % is itself a reversal.', je.journal_number; end if;
  v_rev := mfin.fn_mfin_reverse_journal(v_id, v_date, auth.uid(), v_reason);
  return jsonb_build_object('journalEntryId', v_id, 'reversalJournalEntryId', v_rev);
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 3 — opening balances
-- ═══════════════════════════════════════════════════════════════════════════════

-- 3900 Opening Balance Equity, beside Retained Earnings, created on first use.
create or replace function mfin.fn_mfin_ensure_opening_equity_account(p_legal_entity_id uuid, p_actor uuid)
returns uuid
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_chart uuid; v_id uuid; v_parent uuid;
begin
  select c.id into v_chart from mfin.chart_of_accounts c where c.legal_entity_id = p_legal_entity_id and c.status = 'ACTIVE'
  order by c.created_at limit 1;
  if v_chart is null then raise exception 'This legal entity has no chart of accounts. Run MFIN setup first.'; end if;
  select id into v_id from mfin.account where chart_of_accounts_id = v_chart and account_code = '3900';
  if v_id is not null then return v_id; end if;
  select parent_account_id into v_parent from mfin.account where chart_of_accounts_id = v_chart and account_code = '3100';
  insert into mfin.account (chart_of_accounts_id, parent_account_id, account_code, account_name, account_type_code,
                            normal_balance_code, allow_posting, allow_manual_posting, status, created_by, updated_by)
  values (v_chart, v_parent, '3900', 'Opening Balance Equity', 'EQUITY', 'CREDIT', true, true, 'ACTIVE', p_actor, p_actor)
  returning id into v_id;
  return v_id;
end $$;

-- Fiscal years (with periods and numbering) back to a past date. The existing
-- fn_mfin_ensure_fiscal_years only looks forward from today.
create or replace function mfin.fn_mfin_ensure_fiscal_years_from(p_legal_entity_id uuid, p_from date, p_actor uuid)
returns integer
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_cal uuid; v_month int; v_day int; v_date date := p_from; v_start date; v_end date;
  v_fy uuid; v_name text; v_created int := 0; v_i int;
begin
  select le.organization_id into v_org from mfin.legal_entity le where le.id = p_legal_entity_id;
  select fc.id, fc.year_start_month, fc.year_start_day into v_cal, v_month, v_day
  from mfin.fiscal_calendar fc where fc.legal_entity_id = p_legal_entity_id and fc.status = 'ACTIVE'
  order by fc.created_at, fc.id limit 1;
  if v_cal is null then raise exception 'This legal entity has no fiscal calendar. Run MFIN setup first.'; end if;
  v_month := greatest(1, least(12, coalesce(v_month, 1)));
  v_day := greatest(1, least(28, coalesce(v_day, 1)));
  while v_date <= current_date loop
    v_start := make_date(extract(year from v_date)::int, v_month, v_day);
    if v_start > v_date then v_start := (v_start - interval '1 year')::date; end if;
    v_end := (v_start + interval '1 year' - interval '1 day')::date;
    select fy.id into v_fy from mfin.fiscal_year fy
    where fy.fiscal_calendar_id = v_cal and fy.start_date <= v_date and fy.end_date >= v_date limit 1;
    if v_fy is null then
      v_name := case when v_month = 1 and v_day = 1 then 'FY' || to_char(v_start, 'YYYY')
                     else 'FY' || to_char(v_start, 'YYYY') || '-' || to_char(v_end, 'YY') end;
      insert into mfin.fiscal_year (fiscal_calendar_id, fiscal_year_name, start_date, end_date, status_code, opened_at,
                                    status, created_by, updated_by)
      values (v_cal, v_name, v_start, v_end, 'OPEN', now(), 'ACTIVE', p_actor, p_actor)
      returning id into v_fy;
      for v_i in 1..12 loop
        insert into mfin.accounting_period (fiscal_year_id, period_number, period_name, start_date, end_date,
                                            status_code, opened_at, status, created_by, updated_by)
        select v_fy, v_i, to_char(v_start + make_interval(months => v_i - 1), 'Mon YYYY'),
               (v_start + make_interval(months => v_i - 1))::date,
               least(v_end, (v_start + make_interval(months => v_i) - interval '1 day')::date),
               'OPEN', now(), 'ACTIVE', p_actor, p_actor
        where (v_start + make_interval(months => v_i - 1))::date <= v_end;
      end loop;
      insert into mfin.document_sequence (organization_id, legal_entity_id, document_type_code, fiscal_year_id,
                                          prefix, next_number, padding_length, reset_frequency, status, created_by, updated_by)
      select v_org, p_legal_entity_id, s.document_type_code, v_fy, rtrim(s.prefix, '-'), 1, 6, 'YEARLY', 'ACTIVE', p_actor, p_actor
      from mfin.fn_mfin_oob_document_type_spec() s;
      v_created := v_created + 1;
    end if;
    v_date := (v_end + 1);
  end loop;
  return v_created;
end $$;

create or replace function mfin.fn_mfin_post_opening_balances(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_actor uuid := auth.uid(); v_date date; v_book uuid; v_le uuid; v_chart uuid; v_ob uuid;
  v_line jsonb; v_n int := 0; v_acct record; v_dr numeric; v_cr numeric; v_out jsonb := '[]'::jsonb;
  v_sum_dr numeric := 0; v_sum_cr numeric := 0; v_number text; v_je uuid; v_years int; v_seen uuid[] := '{}'; v_ob_net numeric;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['asOfDate','lines','bookCode'], 'The opening balances');
  v_org := mfin.fn_mfin_write_org('MFIN_ADM_IMPORT', 'CREATE');
  v_date := nullif(p_payload->>'asOfDate', '')::date;
  if v_date is null then
    raise exception 'Give the cut-over date: the day your balances are as of (usually the last day before MFIN).' using errcode = 'null_value_not_allowed';
  end if;
  if v_date > current_date then raise exception 'The cut-over date cannot be in the future.' using errcode = 'invalid_parameter_value'; end if;
  v_book := mfin.fn_mfin_resolve_book(v_org, p_payload->>'bookCode');
  if v_book is null then raise exception 'This organization has no accounting book. Run MFIN setup first.'; end if;
  select ab.legal_entity_id into v_le from mfin.accounting_book ab where ab.id = v_book;
  if exists (select 1 from mfin.journal_entry je where je.accounting_book_id = v_book and je.source_document_type = 'OPENING_BALANCE'
             and je.reversal_journal_entry_id is null and je.journal_number not like '%-REV') then
    raise exception 'Opening balances are already posted for this book. Reverse that journal first (Journals → Reverse) to replace them.'
      using errcode = 'invalid_parameter_value';
  end if;
  select c.id into v_chart from mfin.chart_of_accounts c where c.legal_entity_id = v_le and c.status = 'ACTIVE' order by c.created_at limit 1;
  if p_payload->'lines' is null or jsonb_typeof(p_payload->'lines') <> 'array' or jsonb_array_length(p_payload->'lines') = 0 then
    raise exception 'Give at least one account balance.' using errcode = 'invalid_parameter_value';
  end if;

  for v_line in select * from jsonb_array_elements(p_payload->'lines') loop
    perform mfin.fn_mfin_assert_payload_keys(v_line, array['accountCode','debit','credit'], 'A balance');
    v_n := v_n + 1;
    if btrim(coalesce(v_line->>'accountCode', '')) = '3900' then
      raise exception 'Row %: 3900 Opening Balance Equity is calculated, not entered.', v_n using errcode = 'invalid_parameter_value';
    end if;
    select a.* into v_acct from mfin.account a
    where a.chart_of_accounts_id = v_chart and upper(a.account_code) = upper(btrim(coalesce(v_line->>'accountCode', '')));
    if v_acct.id is null then raise exception 'Row %: unknown account %.', v_n, v_line->>'accountCode' using errcode = 'foreign_key_violation'; end if;
    if v_acct.id = any(v_seen) then raise exception 'Row %: account % appears twice.', v_n, v_acct.account_code using errcode = 'invalid_parameter_value'; end if;
    v_seen := v_seen || v_acct.id;
    if v_acct.control_account then
      raise exception 'Row %: % is a control account. Receivables and payables come from your open invoices and bills (Import → Open customer invoices / Open vendor bills), so they are not entered here.',
        v_n, v_acct.account_code using errcode = 'invalid_parameter_value';
    end if;
    if not v_acct.allow_posting or v_acct.status <> 'ACTIVE' then
      raise exception 'Row %: account % is a heading or inactive; enter balances on the accounts under it.', v_n, v_acct.account_code
        using errcode = 'invalid_parameter_value';
    end if;
    begin
      v_dr := coalesce(nullif(btrim(coalesce(v_line->>'debit', '')), '')::numeric, 0);
      v_cr := coalesce(nullif(btrim(coalesce(v_line->>'credit', '')), '')::numeric, 0);
    exception when others then
      raise exception 'Row %: debit and credit must be numbers.', v_n using errcode = 'invalid_parameter_value';
    end;
    if v_dr < 0 or v_cr < 0 or (v_dr <> 0 and v_cr <> 0) then
      raise exception 'Row %: a balance is a debit or a credit, positive.', v_n using errcode = 'invalid_parameter_value';
    end if;
    continue when v_dr = 0 and v_cr = 0;
    v_sum_dr := v_sum_dr + v_dr; v_sum_cr := v_sum_cr + v_cr;
    v_out := v_out || jsonb_build_array(jsonb_build_object('a', v_acct.id, 'd', 'Opening balance', 'dr', v_dr, 'cr', v_cr));
  end loop;
  if v_sum_dr = 0 and v_sum_cr = 0 then raise exception 'Every balance given is zero.' using errcode = 'invalid_parameter_value'; end if;

  v_years := mfin.fn_mfin_ensure_fiscal_years_from(v_le, v_date, v_actor);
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
  return jsonb_build_object('journalEntryId', v_je, 'journalNumber', v_number, 'asOfDate', v_date,
    'debits', v_sum_dr, 'credits', v_sum_cr, 'openingEquityBalance', v_ob_net, 'fiscalYearsCreated', v_years);
end $$;

-- Where the conversion stands: 3900 should net to zero once the trial balance
-- and the open items are both in.
create or replace function mfin.fn_mfin_opening_balance_status(p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_org bigint; v_book uuid; v_le uuid; v_ob uuid; v_je record; v_net numeric; v_ar numeric; v_ap numeric;
begin
  v_org := mfin.fn_mfin_read_org('MFIN_ADM_IMPORT');
  v_book := mfin.fn_mfin_resolve_book(v_org, p_query->>'bookCode');
  if v_book is null then return jsonb_build_object('posted', false); end if;
  select ab.legal_entity_id into v_le from mfin.accounting_book ab where ab.id = v_book;
  select a.id into v_ob from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id
  where c.legal_entity_id = v_le and a.account_code = '3900' limit 1;
  select je.id, je.journal_number, je.journal_date into v_je from mfin.journal_entry je
  where je.accounting_book_id = v_book and je.source_document_type = 'OPENING_BALANCE'
    and je.reversal_journal_entry_id is null and je.journal_number not like '%-REV'
  order by je.created_at desc limit 1;
  select coalesce(sum(l.credit_amount - l.debit_amount), 0) into v_net
  from mfin.journal_entry_line l join mfin.journal_entry je on je.id = l.journal_entry_id
  where je.accounting_book_id = v_book and l.account_id = v_ob;
  select coalesce(sum(i.outstanding_txn_amount), 0) into v_ar from mfin.ar_invoice i join mfin.ar_invoice_line l on l.ar_invoice_id = i.id
  where i.accounting_book_id = v_book and l.revenue_account_id = v_ob and i.status_code <> 'VOID';
  select coalesce(sum(i.outstanding_txn_amount), 0) into v_ap from mfin.ap_invoice i join mfin.ap_invoice_line l on l.ap_invoice_id = i.id
  where i.accounting_book_id = v_book and l.expense_or_asset_account_id = v_ob and i.status_code <> 'VOID';
  return jsonb_build_object('posted', v_je.id is not null, 'journalEntryId', v_je.id, 'journalNumber', v_je.journal_number,
    'asOfDate', v_je.journal_date, 'openingEquityBalance', v_net, 'openReceivables', v_ar, 'openPayables', v_ap,
    'balanced', v_net = 0);
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 4 — Import: open customer invoices and open vendor bills
-- ═══════════════════════════════════════════════════════════════════════════════
alter table mfin.import_job drop constraint if exists import_job_entity_code_check;
alter table mfin.import_job add constraint import_job_entity_code_check
  check (entity_code in ('customer','vendor','project','account','open-ar','open-ap'));
create or replace function mfin.fn_mfin_import_field_spec(p_entity text)
returns table (field_key text, required boolean, max_length integer, kind text)
language sql
immutable
as $$
  select f.k, f.r, f.m, f.t from (values
    ('customer','code',true,50,'code'), ('customer','name',true,200,'text'), ('customer','legalName',false,200,'text'),
    ('customer','description',false,500,'text'), ('customer','billingEmail',false,255,'text'),
    ('customer','taxIdentifier',false,60,'text'), ('customer','primaryContactName',false,150,'text'),
    ('customer','primaryContactEmail',false,255,'text'), ('customer','primaryContactPhone',false,50,'text'),
    ('customer','addressLine1',false,200,'text'), ('customer','postalCode',false,30,'text'),
    ('customer','paymentTermCode',false,50,'reference'), ('customer','currencyCode',false,3,'reference'),
    ('customer','legalEntityCode',false,50,'reference'), ('customer','active',false,null,'boolean'),

    ('vendor','code',true,50,'code'), ('vendor','name',true,200,'text'), ('vendor','legalName',false,200,'text'),
    ('vendor','description',false,500,'text'), ('vendor','vendorEmail',false,255,'text'),
    ('vendor','taxIdentifier',false,60,'text'), ('vendor','primaryContactName',false,150,'text'),
    ('vendor','primaryContactEmail',false,255,'text'), ('vendor','primaryContactPhone',false,50,'text'),
    ('vendor','addressLine1',false,200,'text'), ('vendor','postalCode',false,30,'text'),
    ('vendor','paymentTermCode',false,50,'reference'), ('vendor','currencyCode',false,3,'reference'),
    ('vendor','legalEntityCode',false,50,'reference'), ('vendor','is1099',false,null,'boolean'),
    ('vendor','active',false,null,'boolean'),

    ('project','code',true,50,'code'), ('project','name',true,200,'text'),
    ('project','customerCode',false,50,'reference'), ('project','paymentTermCode',false,50,'reference'),
    ('project','currencyCode',false,3,'reference'), ('project','legalEntityCode',false,50,'reference'),
    ('project','startDate',false,null,'date'), ('project','endDate',false,null,'date'),
    ('project','active',false,null,'boolean'),

    ('account','code',true,30,'code'), ('account','name',true,200,'text'),
    ('account','type',true,40,'reference'), ('account','parentCode',false,30,'reference'),
    ('account','normalBalance',false,6,'reference'), ('account','allowPosting',false,null,'boolean'),
    ('account','legalEntityCode',false,50,'reference'), ('account','active',false,null,'boolean'),

    ('open-ar','customerCode',true,50,'reference'), ('open-ar','reference',true,50,'code'),
    ('open-ar','invoiceDate',true,null,'date'), ('open-ar','dueDate',false,null,'date'),
    ('open-ar','amount',true,30,'amount'), ('open-ar','currencyCode',false,3,'reference'),
    ('open-ar','legalEntityCode',false,50,'reference'),

    ('open-ap','vendorCode',true,50,'reference'), ('open-ap','reference',true,50,'code'),
    ('open-ap','invoiceDate',true,null,'date'), ('open-ap','dueDate',false,null,'date'),
    ('open-ap','amount',true,30,'amount'), ('open-ap','currencyCode',false,3,'reference'),
    ('open-ap','legalEntityCode',false,50,'reference')
  ) as f(e, k, r, m, t)
  where f.e = p_entity
$$;

create or replace function mfin.fn_mfin_import_run(
  p_entity text, p_file_name text, p_rows jsonb, p_dry_run boolean default false)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_actor uuid := auth.uid(); v_entity text := lower(btrim(coalesce(p_entity, '')));
  v_screen text; v_job uuid; v_item record; v_row jsonb; v_issues jsonb; v_status text; v_new uuid;
  v_key text; v_seen text[] := '{}'; v_out jsonb := '[]'::jsonb; v_bad text;
  v_created int := 0; v_rejected int := 0; v_failed int := 0; v_valid int := 0;
  f record; v_val text;
  -- resolved per row
  v_le uuid; v_le_ccy text; v_chart uuid; v_term uuid; v_ccy text; v_ctrl uuid; v_customer uuid; v_parent uuid;
  v_type text; v_normal text; v_active boolean; v_start date; v_end date; v_n int; v_row_count int;
  v_sole_le uuid; v_le_count int; v_cust_term uuid;
  v_new_codes jsonb := '{}'::jsonb;   -- account code → id, for parents created earlier in this file
  -- open items (opening balances)
  v_vendor uuid; v_party_term uuid; v_party_ccy text; v_book uuid; v_period uuid; v_gl_date date; v_due date;
  v_proj uuid; v_ob_acct uuid; v_amount text; v_period_code text; v_first_start date; v_inv_date date;
begin
  -- ── Who may ─────────────────────────────────────────────────────────────────
  v_screen := case v_entity when 'customer' then 'MFIN_MI_CUSTOMER' when 'vendor' then 'MFIN_MO_VENDOR'
                            when 'project' then 'MFIN_ADM_PROJECT' when 'account' then 'MFIN_ADM_COA'
                            when 'open-ar' then 'MFIN_MI_INVOICE' when 'open-ap' then 'MFIN_MO_INVOICE' end;
  if v_screen is null then
    raise exception 'Unknown import type "%". Supported: customer, vendor, project, account, open-ar, open-ap.', p_entity
      using errcode = 'invalid_parameter_value';
  end if;
  v_org := mfin.fn_mfin_write_org('MFIN_ADM_IMPORT', 'CREATE');
  if not mfin.fn_mfin_has_privilege(v_org, array[v_screen], 'CREATE') then
    raise exception 'You can import % records only if you can create them by hand in this organization.', v_entity
      using errcode = '42501';
  end if;

  -- ── What was sent ───────────────────────────────────────────────────────────
  if p_rows is null or jsonb_typeof(p_rows) <> 'array' then
    raise exception 'The rows must be a list.' using errcode = 'invalid_parameter_value';
  end if;
  v_row_count := jsonb_array_length(p_rows);
  if v_row_count = 0 then raise exception 'The file has no rows to import.' using errcode = 'invalid_parameter_value'; end if;
  if v_row_count > 5000 then
    raise exception 'At most 5,000 rows can be imported at once; this file has %. Split it.', v_row_count
      using errcode = 'invalid_parameter_value';
  end if;
  select string_agg(distinct k, ', ') into v_bad
  from jsonb_array_elements(p_rows) r, jsonb_object_keys(case when jsonb_typeof(r) = 'object' then r else '{}'::jsonb end) k
  where k not in (select field_key from mfin.fn_mfin_import_field_spec(v_entity));
  if v_bad is not null then
    raise exception 'The rows contain field(s) this import does not accept: %.', v_bad using errcode = 'invalid_parameter_value';
  end if;
  if exists (select 1 from jsonb_array_elements(p_rows) r where jsonb_typeof(r) <> 'object') then
    raise exception 'Every row must be an object of field → value.' using errcode = 'invalid_parameter_value';
  end if;

  -- One import at a time per organization: codes carry no unique index, so the
  -- duplicate check is only sound while nobody else is writing the same codes.
  perform pg_advisory_xact_lock(hashtextextended('mfin.import:' || v_org, 0));

  select count(*), min(id::text)::uuid into v_le_count, v_sole_le
  from mfin.legal_entity where organization_id = v_org and status = 'ACTIVE';

  if not p_dry_run then
    insert into mfin.import_job (organization_id, entity_code, file_name, status_code, total_rows, created_by)
    values (v_org, v_entity, nullif(btrim(coalesce(p_file_name, '')), ''), 'NOTHING_IMPORTED', v_row_count, v_actor)
    returning id into v_job;
  end if;

  for v_item in select value, ordinality from jsonb_array_elements(p_rows) with ordinality loop
    -- normalise: trim every value; empty → absent
    select coalesce(jsonb_object_agg(key, btrim(value)) filter (where btrim(value) <> ''), '{}'::jsonb) into v_row
    from jsonb_each_text(v_item.value);
    v_issues := '[]'::jsonb;
    v_key := coalesce(v_row->>'code', v_row->>'reference');

    -- ── Field rules ───────────────────────────────────────────────────────────
    for f in select * from mfin.fn_mfin_import_field_spec(v_entity) loop
      v_val := v_row->>f.field_key;
      if v_val is null then
        if f.required then
          v_issues := v_issues || mfin.fn_mfin_import_issue('REQUIRED_VALUE_MISSING', f.field_key, f.field_key || ' is required.');
        end if;
        continue;
      end if;
      if f.max_length is not null and length(v_val) > f.max_length then
        v_issues := v_issues || mfin.fn_mfin_import_issue('VALUE_TOO_LONG', f.field_key,
          format('%s allows %s characters; this row has %s.', f.field_key, f.max_length, length(v_val)));
      end if;
      if f.kind = 'boolean' and mfin.fn_mfin_import_bool(v_val) is null then
        v_issues := v_issues || mfin.fn_mfin_import_issue('UNPARSEABLE_BOOLEAN', f.field_key,
          format('%s could not be read as yes or no: "%s".', f.field_key, v_val));
      end if;
      if f.kind = 'amount' and (v_val !~ '^\d+(\.\d+)?$' or v_val ~ '^0+(\.0+)?$') then
        v_issues := v_issues || mfin.fn_mfin_import_issue('INVALID_VALUE', f.field_key,
          format('%s must be a positive number without currency symbols or thousands separators: "%s".', f.field_key, v_val));
      end if;
      if f.kind = 'date' and v_val !~ '^\d{4}-\d{2}-\d{2}$' then
        v_issues := v_issues || mfin.fn_mfin_import_issue('INVALID_VALUE', f.field_key,
          format('%s must be a date written YYYY-MM-DD: "%s".', f.field_key, v_val));
      end if;
    end loop;

    -- ── Duplicates ────────────────────────────────────────────────────────────
    if v_key is not null then
      if upper(v_key) = any(v_seen) then
        v_issues := v_issues || mfin.fn_mfin_import_issue('DUPLICATE_IN_FILE', case when v_entity like 'open-%' then 'reference' else 'code' end,
          format('"%s" appears more than once in this file; only its first row is imported.', v_key));
      else
        v_seen := v_seen || upper(v_key);
      end if;
    end if;

    -- ── Legal entity (sole one, or named) ─────────────────────────────────────
    v_le := null;
    if v_row ? 'legalEntityCode' then
      select id into v_le from mfin.legal_entity
      where organization_id = v_org and status = 'ACTIVE' and upper(legal_entity_code) = upper(v_row->>'legalEntityCode');
      if v_le is null then
        v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', 'legalEntityCode',
          format('Unknown legal entity code: %s.', v_row->>'legalEntityCode'));
      end if;
    elsif v_le_count = 1 then
      v_le := v_sole_le;
    else
      v_issues := v_issues || mfin.fn_mfin_import_issue(case when v_le_count = 0 then 'UNRESOLVED_REFERENCE' else 'REQUIRED_VALUE_MISSING' end,
        'legalEntityCode', case when v_le_count = 0
          then 'This organization has no legal entity yet. Run MFIN setup first.'
          else 'This organization has several legal entities; say which one in a legalEntityCode column.' end);
    end if;
    v_le_ccy := null; v_chart := null;
    if v_le is not null then
      select functional_currency_code into v_le_ccy from mfin.legal_entity where id = v_le;
      select id into v_chart from mfin.chart_of_accounts where legal_entity_id = v_le and status = 'ACTIVE'
      order by created_at limit 1;
    end if;

    -- ── Entity-specific references ────────────────────────────────────────────
    v_term := null; v_ccy := null; v_ctrl := null; v_customer := null; v_cust_term := null; v_parent := null; v_type := null; v_normal := null;
    if v_entity in ('customer','vendor','project') then
      if v_row ? 'paymentTermCode' then
        select id into v_term from mfin.payment_term
        where organization_id = v_org and status = 'ACTIVE' and upper(term_code) = upper(v_row->>'paymentTermCode');
        if v_term is null then
          v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', 'paymentTermCode',
            format('Unknown payment term code: %s.', v_row->>'paymentTermCode'));
        end if;
      end if;
      v_ccy := upper(coalesce(v_row->>'currencyCode', v_le_ccy));
      if v_row ? 'currencyCode' and not exists (select 1 from mfin.currency where currency_code = upper(v_row->>'currencyCode')) then
        v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', 'currencyCode',
          format('Unknown currency code: %s.', v_row->>'currencyCode'));
      end if;
    end if;

    if v_entity = 'project' and v_row ? 'customerCode' then
      select c.id, c.payment_term_id into v_customer, v_cust_term from mfin.customer c
      where c.organization_id = v_org and upper(c.customer_code) = upper(v_row->>'customerCode')
      order by c.created_at limit 1;
      if v_customer is null then
        v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', 'customerCode',
          format('Unknown customer code: %s.', v_row->>'customerCode'));
      elsif not (v_row ? 'paymentTermCode') then
        v_term := v_cust_term;   -- a customer's project bills on the customer's terms
      end if;
    end if;

    if v_entity in ('customer','vendor','project','open-ar','open-ap') and v_term is null and not (v_row ? 'paymentTermCode') then
      -- default: NET30, else the shortest active term
      select id into v_term from mfin.payment_term where organization_id = v_org and status = 'ACTIVE'
      order by (upper(term_code) = 'NET30') desc, due_days, term_code limit 1;
      if v_term is null then
        v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', 'paymentTermCode',
          'This organization has no payment terms yet. Run MFIN setup first.');
      end if;
    end if;

    if v_entity in ('customer','vendor') and v_chart is not null then
      select id into v_ctrl from mfin.account
      where chart_of_accounts_id = v_chart and status = 'ACTIVE'
        and account_code = case v_entity when 'customer' then '1100' else '2000' end;
      if v_ctrl is null then
        v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', null,
          format('The chart has no active %s control account (%s).',
                 case v_entity when 'customer' then 'receivable' else 'payable' end,
                 case v_entity when 'customer' then '1100' else '2000' end));
      end if;
    end if;

    if v_entity = 'account' then
      if v_chart is null and v_le is not null then
        v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', null, 'This legal entity has no chart of accounts yet.');
      end if;
      v_type := upper(replace(v_row->>'type', ' ', '_'));
      v_type := case v_type when 'INCOME' then 'REVENUE' when 'COGS' then 'COST_OF_REVENUE' when 'COST' then 'COST_OF_REVENUE'
                            when 'LIABILITIES' then 'LIABILITY' when 'ASSETS' then 'ASSET' when 'EXPENSES' then 'EXPENSE' else v_type end;
      if v_type is not null and v_type not in ('ASSET','LIABILITY','EQUITY','REVENUE','EXPENSE','COST_OF_REVENUE') then
        v_issues := v_issues || mfin.fn_mfin_import_issue('INVALID_VALUE', 'type',
          format('Account type must be Asset, Liability, Equity, Revenue, Expense or Cost of revenue: "%s".', v_row->>'type'));
      end if;
      v_normal := upper(coalesce(v_row->>'normalBalance',
                  case when v_type in ('ASSET','EXPENSE','COST_OF_REVENUE') then 'DEBIT' else 'CREDIT' end));
      if v_normal not in ('DEBIT','CREDIT') then
        v_issues := v_issues || mfin.fn_mfin_import_issue('INVALID_VALUE', 'normalBalance',
          format('Normal balance must be Debit or Credit: "%s".', v_row->>'normalBalance'));
      end if;
      if v_row ? 'parentCode' and v_chart is not null then
        v_parent := coalesce((v_new_codes->>(v_chart::text || ':' || upper(v_row->>'parentCode')))::uuid,
                             (select id from mfin.account where chart_of_accounts_id = v_chart and upper(account_code) = upper(v_row->>'parentCode') limit 1));
        if v_parent is null then
          v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', 'parentCode',
            format('Unknown parent account code: %s (a parent must exist already or appear earlier in the file).', v_row->>'parentCode'));
        end if;
      end if;
    end if;

    -- ── Open items (opening balances): the party, its terms, the GL date ──────
    v_vendor := null; v_party_term := null; v_party_ccy := null; v_book := null; v_period := null;
    v_gl_date := null; v_due := null; v_proj := null; v_ob_acct := null; v_inv_date := null;
    if v_entity in ('open-ar','open-ap') then
      if v_entity = 'open-ar' and v_row ? 'customerCode' then
        select c.id, c.payment_term_id, c.default_currency_code into v_customer, v_party_term, v_party_ccy
        from mfin.customer c where c.organization_id = v_org and upper(c.customer_code) = upper(v_row->>'customerCode')
        order by c.created_at limit 1;
        if v_customer is null then
          v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', 'customerCode',
            format('Unknown customer code: %s. Import customers first.', v_row->>'customerCode'));
        end if;
      elsif v_entity = 'open-ap' and v_row ? 'vendorCode' then
        select v.id, v.payment_term_id, v.default_currency_code into v_vendor, v_party_term, v_party_ccy
        from mfin.vendor v where v.organization_id = v_org and upper(v.vendor_code) = upper(v_row->>'vendorCode')
        order by v.created_at limit 1;
        if v_vendor is null then
          v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', 'vendorCode',
            format('Unknown vendor code: %s. Import vendors first.', v_row->>'vendorCode'));
        end if;
      end if;
      if v_row ? 'currencyCode' and not exists (select 1 from mfin.currency where currency_code = upper(v_row->>'currencyCode')) then
        v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', 'currencyCode',
          format('Unknown currency code: %s.', v_row->>'currencyCode'));
      end if;
      if v_le is not null and (v_row->>'invoiceDate') ~ '^\d{4}-\d{2}-\d{2}$' then
        v_inv_date := (v_row->>'invoiceDate')::date;
        select ab.id into v_book from mfin.accounting_book ab where ab.legal_entity_id = v_le and ab.status = 'ACTIVE'
        order by ab.created_at limit 1;
        -- The GL date is the invoice date when a period covers it. An invoice from
        -- before MFIN's first period is dated the first day of that period: the
        -- balance is what is carried forward, and the due date keeps its age.
        select ap.id, ap.status_code, ap.start_date into v_period, v_period_code, v_first_start
        from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
        join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and ap.status = 'ACTIVE'
        where ab.id = v_book and v_inv_date between ap.start_date and ap.end_date limit 1;
        if v_period is not null then
          v_gl_date := v_inv_date;
        else
          select ap.id, ap.status_code, ap.start_date into v_period, v_period_code, v_first_start
          from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
          join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and ap.status = 'ACTIVE'
          where ab.id = v_book and ap.start_date > v_inv_date order by ap.start_date limit 1;
          v_gl_date := v_first_start;
        end if;
        if v_period is null then
          v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', 'invoiceDate',
            format('No accounting period covers %s or anything after it.', v_inv_date));
        elsif v_period_code <> 'OPEN' then
          v_issues := v_issues || mfin.fn_mfin_import_issue('INVALID_VALUE', 'invoiceDate',
            format('The accounting period for %s is closed.', v_gl_date));
        end if;
        if v_row ? 'dueDate' and (v_row->>'dueDate') ~ '^\d{4}-\d{2}-\d{2}$' then
          v_due := (v_row->>'dueDate')::date;
          if v_due < v_inv_date then
            v_issues := v_issues || mfin.fn_mfin_import_issue('INVALID_VALUE', 'dueDate', 'The due date is before the invoice date.');
          end if;
        elsif v_party_term is not null then
          select v_inv_date + coalesce(pt.due_days, 0) into v_due from mfin.payment_term pt where pt.id = v_party_term;
        end if;
        v_due := coalesce(v_due, v_inv_date);
      end if;
      select id into v_proj from mfin.project where organization_id = v_org and project_code = 'GENERAL' and status = 'ACTIVE'
      order by created_at limit 1;
      if v_proj is null then
        v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', null, 'The organization has no GENERAL project. Run MFIN setup first.');
      end if;
      if v_chart is not null and not p_dry_run then v_ob_acct := mfin.fn_mfin_ensure_opening_equity_account(v_le, v_actor); end if;
    end if;

    -- ── Already in the tenant? ────────────────────────────────────────────────
    if v_key is not null and (
         (v_entity = 'customer' and exists (select 1 from mfin.customer where organization_id = v_org and upper(customer_code) = upper(v_key)))
      or (v_entity = 'vendor'   and exists (select 1 from mfin.vendor   where organization_id = v_org and upper(vendor_code)   = upper(v_key)))
      or (v_entity = 'project'  and exists (select 1 from mfin.project  where organization_id = v_org and upper(project_code)  = upper(v_key)))
      or (v_entity = 'account'  and v_chart is not null
                                and exists (select 1 from mfin.account where chart_of_accounts_id = v_chart and upper(account_code) = upper(v_key)))
      or (v_entity = 'open-ar'  and v_customer is not null
                                and exists (select 1 from mfin.ar_invoice i join mfin.ar_invoice_line l on l.ar_invoice_id = i.id
                                            where i.customer_id = v_customer and i.status_code <> 'VOID'
                                              and l.description = 'Opening balance — ' || v_key))
      or (v_entity = 'open-ap'  and v_vendor is not null
                                and exists (select 1 from mfin.ap_invoice i where i.vendor_id = v_vendor and i.status_code <> 'VOID'
                                              and upper(i.vendor_invoice_number) = upper(v_key)))) then
      v_issues := v_issues || mfin.fn_mfin_import_issue('DUPLICATE_IN_TENANT', case when v_entity like 'open-%' then 'reference' else 'code' end,
        format('"%s" already exists in this organization. Import creates records; it never overwrites one.', v_key));
    end if;

    v_active := coalesce(mfin.fn_mfin_import_bool(v_row->>'active'), true);
    v_new := null;

    -- ── Verdict, then the write in its own subtransaction ─────────────────────
    if jsonb_array_length(v_issues) > 0 then
      v_status := 'REJECTED';
      v_rejected := v_rejected + 1;
    elsif p_dry_run then
      v_status := 'VALID';
      v_valid := v_valid + 1;
      if v_entity = 'account' then
        v_new_codes := v_new_codes || jsonb_build_object(v_chart::text || ':' || upper(v_key), gen_random_uuid());
      end if;
    else
      begin
        if v_entity = 'customer' then
          insert into mfin.customer (organization_id, legal_entity_id, customer_code, customer_name, legal_name,
                                     customer_description, billing_email, tax_identifier, primary_contact_name,
                                     primary_contact_email, primary_contact_phone, address_line_1, postal_code,
                                     default_currency_code, payment_term_id, receivable_account_id, status, created_by, updated_by)
          values (v_org, v_le, v_key, v_row->>'name', v_row->>'legalName', v_row->>'description', v_row->>'billingEmail',
                  v_row->>'taxIdentifier', v_row->>'primaryContactName', v_row->>'primaryContactEmail',
                  v_row->>'primaryContactPhone', v_row->>'addressLine1', v_row->>'postalCode',
                  v_ccy, v_term, v_ctrl, case when v_active then 'ACTIVE' else 'INACTIVE' end, v_actor, v_actor)
          returning id into v_new;
        elsif v_entity = 'vendor' then
          insert into mfin.vendor (organization_id, legal_entity_id, vendor_code, vendor_name, legal_name,
                                   vendor_description, vendor_email, tax_identifier, primary_contact_name,
                                   primary_contact_email, primary_contact_phone, address_line_1, postal_code,
                                   default_currency_code, payment_term_id, payable_account_id, is_1099, w9_status,
                                   status, created_by, updated_by)
          values (v_org, v_le, v_key, v_row->>'name', v_row->>'legalName', v_row->>'description', v_row->>'vendorEmail',
                  v_row->>'taxIdentifier', v_row->>'primaryContactName', v_row->>'primaryContactEmail',
                  v_row->>'primaryContactPhone', v_row->>'addressLine1', v_row->>'postalCode',
                  v_ccy, v_term, v_ctrl, coalesce(mfin.fn_mfin_import_bool(v_row->>'is1099'), false), 'NOT_REQUIRED',
                  case when v_active then 'ACTIVE' else 'INACTIVE' end, v_actor, v_actor)
          returning id into v_new;
        elsif v_entity = 'project' then
          v_start := (v_row->>'startDate')::date;
          v_end := (v_row->>'endDate')::date;
          if v_start is not null and v_end is not null and v_end < v_start then
            raise exception 'The end date is before the start date.';
          end if;
          insert into mfin.project (organization_id, legal_entity_id, customer_id, project_code, project_name,
                                    payment_term_id, billing_currency_code, start_date, end_date, status, created_by, updated_by)
          values (v_org, v_le, v_customer, v_key, v_row->>'name', v_term, v_ccy, v_start, v_end,
                  case when v_active then 'ACTIVE' else 'INACTIVE' end, v_actor, v_actor)
          returning id into v_new;
        elsif v_entity = 'open-ar' then
          -- Through the reviewed create RPC (its own privilege and tenant checks),
          -- one line crediting 3900 Opening Balance Equity, posted at once so a
          -- posting failure fails THIS row rather than the whole file at commit.
          v_new := mfin.fn_mfin_create_ar_invoice(
            jsonb_build_object('legalEntityId', v_le, 'customerId', v_customer, 'accountingBookId', v_book,
              'accountingPeriodId', v_period, 'paymentTermId', coalesce(v_party_term, v_term),
              'invoiceDate', v_gl_date, 'dueDate', greatest(v_due, v_gl_date),
              'transactionCurrencyCode', upper(coalesce(v_row->>'currencyCode', v_party_ccy, v_le_ccy))),
            jsonb_build_array(jsonb_build_object('description', 'Opening balance — ' || v_key
                || case when v_gl_date <> v_inv_date then ' (dated ' || v_inv_date || ')' else '' end,
              'quantity', '1', 'unitPrice', v_row->>'amount', 'taxAmount', '0',
              'projectId', v_proj, 'revenueAccountId', v_ob_acct)));
          perform mfin.fn_mfin_post_document('AR_INVOICE', v_new);
        elsif v_entity = 'open-ap' then
          v_new := mfin.fn_mfin_create_ap_invoice(
            jsonb_build_object('legalEntityId', v_le, 'vendorId', v_vendor, 'accountingBookId', v_book,
              'accountingPeriodId', v_period, 'paymentTermId', coalesce(v_party_term, v_term),
              'vendorInvoiceNumber', v_key, 'invoiceDate', v_gl_date, 'dueDate', greatest(v_due, v_gl_date),
              'transactionCurrencyCode', upper(coalesce(v_row->>'currencyCode', v_party_ccy, v_le_ccy))),
            jsonb_build_array(jsonb_build_object('description', 'Opening balance — ' || v_key
                || case when v_gl_date <> v_inv_date then ' (dated ' || v_inv_date || ')' else '' end,
              'quantity', '1', 'unitPrice', v_row->>'amount', 'taxAmount', '0',
              'projectId', v_proj, 'expenseOrAssetAccountId', v_ob_acct)));
          perform mfin.fn_mfin_post_document('AP_INVOICE', v_new);
        else
          insert into mfin.account (chart_of_accounts_id, parent_account_id, account_code, account_name, account_type_code,
                                    normal_balance_code, allow_posting, allow_manual_posting, status, created_by, updated_by)
          values (v_chart, v_parent, v_key, v_row->>'name', v_type, v_normal,
                  coalesce(mfin.fn_mfin_import_bool(v_row->>'allowPosting'), true),
                  coalesce(mfin.fn_mfin_import_bool(v_row->>'allowPosting'), true),
                  case when v_active then 'ACTIVE' else 'INACTIVE' end, v_actor, v_actor)
          returning id into v_new;
          v_new_codes := v_new_codes || jsonb_build_object(v_chart::text || ':' || upper(v_key), v_new);
        end if;
        v_status := 'CREATED';
        v_created := v_created + 1;
      exception when others then
        v_status := 'FAILED';
        v_failed := v_failed + 1;
        v_new := null;
        v_issues := jsonb_build_array(mfin.fn_mfin_import_issue('WRITE_FAILED', null, sqlerrm));
      end;
    end if;

    if not p_dry_run then
      insert into mfin.import_row (import_job_id, row_number, row_key, status_code, issues, created_record_id, payload)
      values (v_job, v_item.ordinality, v_key, v_status, v_issues, v_new, v_row);
    end if;
    v_out := v_out || jsonb_build_array(jsonb_build_object('rowNumber', v_item.ordinality, 'key', v_key,
               'status', v_status, 'issues', v_issues, 'recordId', v_new));
  end loop;

  if not p_dry_run then
    update mfin.import_job
       set created_rows = v_created, rejected_rows = v_rejected, failed_rows = v_failed,
           status_code = case when v_created = 0 then 'NOTHING_IMPORTED'
                              when v_rejected + v_failed > 0 then 'COMPLETED_WITH_ERRORS' else 'COMPLETED' end
     where id = v_job;
  end if;

  return jsonb_build_object('jobId', v_job, 'entity', v_entity, 'dryRun', p_dry_run, 'total', v_row_count,
    'created', v_created, 'valid', v_valid, 'rejected', v_rejected, 'failed', v_failed, 'rows', v_out);
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 5 — ACLs and post-conditions
-- ═══════════════════════════════════════════════════════════════════════════════
do $acl$
declare v_sig text; v_role text;
begin
  foreach v_sig in array array['mfin.fn_mfin_guard_period_status()', 'mfin.fn_mfin_guard_journal_period()',
      'mfin.fn_mfin_period_of_org(uuid)', 'mfin.fn_mfin_write_journal(bigint,uuid,date,text,text,text,text,jsonb,uuid)',
      'mfin.fn_mfin_next_journal_number(bigint,text,date)', 'mfin.fn_mfin_ensure_opening_equity_account(uuid,uuid)',
      'mfin.fn_mfin_ensure_fiscal_years_from(uuid,date,uuid)', 'mfin.fn_mfin_import_field_spec(text)'] loop
    execute format('revoke all on function %s from public', v_sig);
    foreach v_role in array array['anon','authenticated'] loop
      if exists (select 1 from pg_roles where rolname = v_role) then execute format('revoke all on function %s from %I', v_sig, v_role); end if;
    end loop;
  end loop;
  foreach v_sig in array array['mfin.fn_mfin_close_period(jsonb)', 'mfin.fn_mfin_reopen_period(jsonb)',
      'mfin.fn_mfin_create_manual_journal(jsonb,jsonb)', 'mfin.fn_mfin_reverse_journal_entry(jsonb)',
      'mfin.fn_mfin_post_opening_balances(jsonb)', 'mfin.fn_mfin_opening_balance_status(jsonb)',
      'mfin.fn_mfin_import_run(text,text,jsonb,boolean)'] loop
    execute format('revoke all on function %s from public', v_sig);
    if exists (select 1 from pg_roles where rolname = 'anon') then execute format('revoke all on function %s from anon', v_sig); end if;
    foreach v_role in array array['authenticated','service_role'] loop
      if exists (select 1 from pg_roles where rolname = v_role) then execute format('grant execute on function %s to %I', v_sig, v_role); end if;
    end loop;
  end loop;
end $acl$;

do $post$
declare v_bad text;
begin
  select string_agg(s, ', ') into v_bad from (values
    ('mfin.fn_mfin_close_period(jsonb)'),('mfin.fn_mfin_reopen_period(jsonb)'),('mfin.fn_mfin_create_manual_journal(jsonb,jsonb)'),
    ('mfin.fn_mfin_reverse_journal_entry(jsonb)'),('mfin.fn_mfin_post_opening_balances(jsonb)'),
    ('mfin.fn_mfin_opening_balance_status(jsonb)')) v(s) where to_regprocedure(s) is null;
  if v_bad is not null then raise exception 'POST Q1 FAILED: missing %', v_bad; end if;
  if (select count(*) from pg_trigger where tgname in ('trg_mfin_guard_period_status','trg_mfin_guard_journal_period') and tgenabled = 'O') <> 2 then
    raise exception 'POST Q2 FAILED: period guards missing.';
  end if;
  -- still behind the licence check (20260930235000)
  select string_agg(oid::regprocedure::text, ', ') into v_bad from pg_proc
  where pronamespace = 'mfin'::regnamespace and prosrc like '%admin.fn_has_interface_privilege_in_org(%'
    and proname not in ('fn_mfin_has_privilege','fn_mfin_privileged_orgs');
  if v_bad is not null then raise exception 'POST Q3 FAILED: routines bypass the licence check: %', v_bad; end if;
  if (select count(*) from mfin.fn_mfin_import_field_spec('open-ar')) = 0 then raise exception 'POST Q4 FAILED: open-ar spec.'; end if;
  raise notice 'POST-CONDITIONS PASSED.';
end $post$;

commit;
