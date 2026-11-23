-- ═══════════════════════════════════════════════════════════════════════════════
-- 20260930232000  —  MFIN REPORTING, DASHBOARD AND LEDGER READS
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- THE DEFECT
--   The Dashboard, the six reports, Journal Entries, Posting Batches, General
--   Ledger, Collections and Expenses have screens and a frontend contract but no
--   backend: the gateway answers "not connected" for all of them. journal_entry,
--   journal_entry_line and posting_batch carry RLS with NO policy, so the
--   browser cannot read them directly either.
--
-- WHAT THIS MIGRATION DOES
--   Read-only SECURITY DEFINER RPCs, each gated exactly like the write RPCs
--   (auth.uid() · active app user · the caller's current organization ·
--   READ on ONE interface code), returning the frontend contract's shapes:
--
--     fn_mfin_run_report(key, query)        MFIN_RPT_TB / _BS / _IS / _AR / _AP / _MARGIN
--         trial-balance · balance-sheet · income-statement · ar-aging · ap-aging · project-margin
--     fn_mfin_dashboard_summary(query)      MFIN_DASHBOARD
--     fn_mfin_list_journal_entries(query)   MFIN_ACC_JOURNAL   (+ fn_mfin_get_journal_entry(id))
--     fn_mfin_list_posting_batches(query)   MFIN_ACC_BATCH     (+ fn_mfin_get_posting_batch(id))
--     fn_mfin_general_ledger(query)         MFIN_ACC_LEDGER
--     fn_mfin_list_collections(query)       MFIN_MI_COLLECTIONS (+ fn_mfin_collections_summary(query))
--     fn_mfin_list_expenses(query)          MFIN_MO_EXPENSE
--
--   GL figures come from POSTED, ACTIVE journal entries of ONE accounting book
--   (query.bookCode, else the organization's primary book); the book's
--   functional currency is returned as `currency`. Account classes are read from
--   account_type_code by prefix, case-insensitively (ASSET, LIABILIT, EQUITY,
--   REVENUE/INCOME, COST, EXPENSE) — the same convention the frontend uses.
--   Ageing buckets: current (not yet due), 1–30, 31–60, 61–90, 90+ days past due.
--
-- ⚠️ NOTHING HERE WRITES. Every function is STABLE.
--
-- APPLY:    after 20260930231000, as postgres
-- ROLLBACK: supabase/rollbacks/20260930232000_mfin_reporting_and_dashboard_rollback.sql
-- VERIFY:   supabase/probes/mfin_reporting_verify.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

do $pre$
declare v_bad text;
begin
  if current_user <> 'postgres' then
    raise exception 'PREFLIGHT P0 FAILED: apply as postgres, not %.', current_user;
  end if;
  if to_regprocedure('mfin.fn_mfin_post_document(text,uuid)') is null then
    raise exception 'PREFLIGHT P1 FAILED: 20260930231000_mfin_gl_posting has not been applied.';
  end if;
  select string_agg(i.code, ', ' order by i.code) into v_bad
  from (values ('MFIN_RPT_TB'),('MFIN_RPT_BS'),('MFIN_RPT_IS'),('MFIN_RPT_AR'),('MFIN_RPT_AP'),('MFIN_RPT_MARGIN'),
               ('MFIN_DASHBOARD'),('MFIN_ACC_JOURNAL'),('MFIN_ACC_BATCH'),('MFIN_ACC_LEDGER'),
               ('MFIN_MI_COLLECTIONS'),('MFIN_MO_EXPENSE')) as i(code)
  where not exists (select 1 from admin.application_interface ai where ai.interface_code = i.code and ai.status = true);
  if v_bad is not null then
    raise exception 'PREFLIGHT P2 FAILED: interface code(s) not registered and active: %', v_bad;
  end if;
  raise notice 'PREFLIGHT PASSED.';
end $pre$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 1 — SHARED HELPERS (internal)
-- ═══════════════════════════════════════════════════════════════════════════════

-- The caller's organization, once the caller holds READ on p_interface there.
create or replace function mfin.fn_mfin_read_org(p_interface text)
returns bigint
language plpgsql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_org bigint;
begin
  if auth.uid() is null then raise exception 'Not authenticated.' using errcode = '28000'; end if;
  if not mfin.fn_mfin_is_active_app_user() then
    raise exception 'No active app user for the current session.' using errcode = '42501';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;
  -- ⚠️ ONE code, never an array of alternatives: the helper ORs its array.
  if not admin.fn_has_interface_privilege_in_org(v_org, array[p_interface], 'READ') then
    raise exception 'You do not have permission to view this in the current organization.' using errcode = '42501';
  end if;
  return v_org;
end $$;

-- The accounting book a read is about: by code, else the primary (earliest active).
create or replace function mfin.fn_mfin_resolve_book(p_organization_id bigint, p_book_code text)
returns uuid
language plpgsql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_book uuid; v_code text := nullif(btrim(coalesce(p_book_code, '')), '');
begin
  if v_code is not null then
    select ab.id into v_book from mfin.accounting_book ab
    where ab.organization_id = p_organization_id and upper(ab.book_code) = upper(v_code)
    order by (ab.status = 'ACTIVE') desc, ab.created_at limit 1;
    if v_book is null then
      raise exception 'No accounting book with code "%" exists in this organization.', v_code using errcode = 'no_data_found';
    end if;
    return v_book;
  end if;
  select ab.id into v_book from mfin.accounting_book ab
  where ab.organization_id = p_organization_id and ab.status = 'ACTIVE'
  order by ab.created_at, ab.id limit 1;
  return v_book;
end $$;

-- Account class from the source's own type word.
create or replace function mfin.fn_mfin_account_class(p_type text)
returns text
language sql
immutable
as $$
  select case
    when upper(btrim(coalesce(p_type, ''))) like 'ASSET%'    then 'ASSET'
    when upper(btrim(coalesce(p_type, ''))) like 'LIABILIT%' then 'LIABILITY'
    when upper(btrim(coalesce(p_type, ''))) like 'EQUITY%'   then 'EQUITY'
    when upper(btrim(coalesce(p_type, ''))) like 'REVENUE%'
      or upper(btrim(coalesce(p_type, ''))) like 'INCOME%'   then 'REVENUE'
    when upper(btrim(coalesce(p_type, ''))) like 'COST%'     then 'COST'
    when upper(btrim(coalesce(p_type, ''))) like 'EXPENSE%'  then 'EXPENSE'
    else 'OTHER' end
$$;

-- Posted GL lines of one book, dated in [p_from, p_to] (either bound may be null).
create or replace function mfin.fn_mfin_gl_lines(p_book uuid, p_from date, p_to date)
returns table (entry_id uuid, line_id uuid, journal_date date, journal_number text, line_number int,
               account_id uuid, account_code text, account_name text, account_type text, account_class text,
               description text, debit numeric, credit numeric, customer_id uuid, vendor_id uuid, project_id uuid)
language sql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
  select je.id, l.id, je.journal_date, je.journal_number, l.line_number,
         a.id, a.account_code, a.account_name, a.account_type_code, mfin.fn_mfin_account_class(a.account_type_code),
         l.description, l.debit_amount, l.credit_amount, l.customer_id, l.vendor_id, l.project_id
  from mfin.journal_entry je
  join mfin.journal_entry_line l on l.journal_entry_id = je.id and l.status = 'ACTIVE'
  join mfin.account a on a.id = l.account_id
  where je.accounting_book_id = p_book and je.status = 'ACTIVE' and je.status_code = 'POSTED'
    and (p_from is null or je.journal_date >= p_from)
    and (p_to is null or je.journal_date <= p_to)
$$;

create or replace function mfin.fn_mfin_query_date(p_query jsonb, p_key text)
returns date
language plpgsql
immutable
as $$
declare v text := nullif(btrim(coalesce(p_query->>p_key, '')), '');
begin
  if v is null then return null; end if;
  return v::date;
exception when others then
  raise exception 'Invalid date for %: "%".', p_key, v using errcode = '22007';
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 2 — REPORTS
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_run_report(p_report_key text, p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_key text := lower(btrim(coalesce(p_report_key, '')));
  v_q jsonb := coalesce(p_query, '{}'::jsonb);
  v_code text; v_org bigint; v_book uuid; v_book_code text; v_book_name text; v_ccy text; v_le uuid;
  v_as_of date; v_from date; v_to date; v_fy_start date;
  v_rows jsonb := '[]'::jsonb; v_cols jsonb; v_caption text;
  v_a numeric; v_l numeric; v_e numeric; v_earn numeric; v_o numeric;
  v_rev numeric; v_cost numeric; v_exp numeric;
  r record;
begin
  v_code := case v_key
    when 'trial-balance' then 'MFIN_RPT_TB' when 'balance-sheet' then 'MFIN_RPT_BS'
    when 'income-statement' then 'MFIN_RPT_IS' when 'ar-aging' then 'MFIN_RPT_AR'
    when 'ap-aging' then 'MFIN_RPT_AP' when 'project-margin' then 'MFIN_RPT_MARGIN' end;
  if v_code is null then
    raise exception 'Unknown report "%".', p_report_key using errcode = 'invalid_parameter_value';
  end if;
  v_org := mfin.fn_mfin_read_org(v_code);

  v_book := mfin.fn_mfin_resolve_book(v_org, v_q->>'bookCode');
  if v_book is null then
    return jsonb_build_object('columns', '[]'::jsonb, 'rows', '[]'::jsonb, 'currency', null,
      'caption', 'MFIN is not set up for this organization yet — no accounting book exists.');
  end if;
  select ab.book_code, ab.book_name, ab.functional_currency_code, ab.legal_entity_id
    into v_book_code, v_book_name, v_ccy, v_le
  from mfin.accounting_book ab where ab.id = v_book;

  v_as_of := coalesce(mfin.fn_mfin_query_date(v_q, 'asOf'), mfin.fn_mfin_query_date(v_q, 'dateTo'), current_date);
  v_to    := coalesce(mfin.fn_mfin_query_date(v_q, 'dateTo'), mfin.fn_mfin_query_date(v_q, 'asOf'), current_date);
  select fy.start_date into v_fy_start
  from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
  where ab.id = v_book and v_to between fy.start_date and fy.end_date limit 1;
  v_from  := coalesce(mfin.fn_mfin_query_date(v_q, 'dateFrom'), v_fy_start, date_trunc('year', v_to)::date);
  if v_from > v_to then
    raise exception 'The start date % is after the end date %.', v_from, v_to using errcode = 'invalid_parameter_value';
  end if;

  -- ── Trial balance ─────────────────────────────────────────────────────────
  if v_key = 'trial-balance' then
    v_cols := '[{"key":"code","label":"Code"},{"key":"account","label":"Account"},
                {"key":"debit","label":"Debit","align":"right","money":true},
                {"key":"credit","label":"Credit","align":"right","money":true}]'::jsonb;
    select coalesce(jsonb_agg(jsonb_build_object('key', x.account_id, 'depth', 0, 'cells',
             jsonb_build_object('code', x.account_code, 'account', x.account_name,
                                'debit', case when x.bal > 0 then x.bal else 0 end,
                                'credit', case when x.bal < 0 then -x.bal else 0 end))
             order by x.account_code), '[]'::jsonb)
      into v_rows
    from (select g.account_id, g.account_code, g.account_name, sum(g.debit - g.credit) bal
          from mfin.fn_mfin_gl_lines(v_book, null, v_as_of) g
          group by 1, 2, 3 having sum(g.debit - g.credit) <> 0) x;
    select coalesce(sum(case when (e->'cells'->>'debit')::numeric > 0 then (e->'cells'->>'debit')::numeric else 0 end), 0),
           coalesce(sum((e->'cells'->>'credit')::numeric), 0)
      into v_a, v_l from jsonb_array_elements(v_rows) e;
    v_rows := v_rows || jsonb_build_array(jsonb_build_object('key', 'total', 'emphasis', true, 'cells',
                jsonb_build_object('code', null, 'account', 'Total', 'debit', v_a, 'credit', v_l)));
    v_caption := format('Trial balance as of %s · %s (%s)', to_char(v_as_of, 'DD Mon YYYY'), v_book_name, v_book_code);

  -- ── Balance sheet ─────────────────────────────────────────────────────────
  elsif v_key = 'balance-sheet' then
    v_cols := '[{"key":"account","label":"Account"},{"key":"amount","label":"Amount","align":"right","money":true}]'::jsonb;
    for r in
      select s.cls, s.label, s.sign from (values ('ASSET','Assets',1,1),('LIABILITY','Liabilities',-1,2),('EQUITY','Equity',-1,3))
        as s(cls, label, sign, ord) order by s.ord
    loop
      v_rows := v_rows || jsonb_build_array(jsonb_build_object('key', 'h-' || r.cls, 'emphasis', true, 'depth', 0,
                  'cells', jsonb_build_object('account', r.label, 'amount', null)));
      v_rows := v_rows || coalesce((
        select jsonb_agg(jsonb_build_object('key', x.account_id, 'depth', 1,
                 'cells', jsonb_build_object('account', x.account_code || ' · ' || x.account_name, 'amount', x.bal))
                 order by x.account_code)
        from (select g.account_id, g.account_code, g.account_name, r.sign * sum(g.debit - g.credit) bal
              from mfin.fn_mfin_gl_lines(v_book, null, v_as_of) g where g.account_class = r.cls
              group by 1, 2, 3 having sum(g.debit - g.credit) <> 0) x), '[]'::jsonb);
      if r.cls = 'EQUITY' then
        select coalesce(sum(g.credit - g.debit), 0) into v_earn
        from mfin.fn_mfin_gl_lines(v_book, null, v_as_of) g where g.account_class in ('REVENUE','COST','EXPENSE');
        v_rows := v_rows || jsonb_build_array(jsonb_build_object('key', 'earnings', 'depth', 1,
                    'cells', jsonb_build_object('account', 'Earnings to date (not yet closed)', 'amount', v_earn)));
      end if;
      select coalesce(r.sign * sum(g.debit - g.credit), 0) into v_o
      from mfin.fn_mfin_gl_lines(v_book, null, v_as_of) g where g.account_class = r.cls;
      if r.cls = 'ASSET' then v_a := v_o; elsif r.cls = 'LIABILITY' then v_l := v_o; else v_e := v_o + v_earn; v_o := v_e; end if;
      v_rows := v_rows || jsonb_build_array(jsonb_build_object('key', 't-' || r.cls, 'emphasis', true, 'depth', 0,
                  'cells', jsonb_build_object('account', 'Total ' || lower(r.label), 'amount', v_o)));
    end loop;
    v_rows := v_rows || jsonb_build_array(jsonb_build_object('key', 't-le', 'emphasis', true, 'depth', 0,
                'cells', jsonb_build_object('account', 'Total liabilities and equity', 'amount', v_l + v_e)));
    select coalesce(sum(g.debit - g.credit), 0) into v_o
    from mfin.fn_mfin_gl_lines(v_book, null, v_as_of) g where g.account_class = 'OTHER';
    if v_o <> 0 then
      v_rows := v_rows || jsonb_build_array(jsonb_build_object('key', 'unclassified', 'emphasis', true, 'depth', 0,
                  'cells', jsonb_build_object('account', 'Unclassified accounts (net debit) — set an account type', 'amount', v_o)));
    end if;
    v_caption := format('Balance sheet as of %s · %s (%s)', to_char(v_as_of, 'DD Mon YYYY'), v_book_name, v_book_code);

  -- ── Income statement ──────────────────────────────────────────────────────
  elsif v_key = 'income-statement' then
    v_cols := '[{"key":"account","label":"Account"},{"key":"amount","label":"Amount","align":"right","money":true}]'::jsonb;
    for r in
      select s.cls, s.label, s.sign from (values ('REVENUE','Revenue',-1,1),('COST','Cost of revenue',1,2),('EXPENSE','Operating expenses',1,3))
        as s(cls, label, sign, ord) order by s.ord
    loop
      v_rows := v_rows || jsonb_build_array(jsonb_build_object('key', 'h-' || r.cls, 'emphasis', true, 'depth', 0,
                  'cells', jsonb_build_object('account', r.label, 'amount', null)));
      v_rows := v_rows || coalesce((
        select jsonb_agg(jsonb_build_object('key', x.account_id, 'depth', 1,
                 'cells', jsonb_build_object('account', x.account_code || ' · ' || x.account_name, 'amount', x.bal))
                 order by x.account_code)
        from (select g.account_id, g.account_code, g.account_name, r.sign * sum(g.debit - g.credit) bal
              from mfin.fn_mfin_gl_lines(v_book, v_from, v_to) g where g.account_class = r.cls
              group by 1, 2, 3 having sum(g.debit - g.credit) <> 0) x), '[]'::jsonb);
      select coalesce(r.sign * sum(g.debit - g.credit), 0) into v_o
      from mfin.fn_mfin_gl_lines(v_book, v_from, v_to) g where g.account_class = r.cls;
      if r.cls = 'REVENUE' then v_rev := v_o; elsif r.cls = 'COST' then v_cost := v_o; else v_exp := v_o; end if;
      v_rows := v_rows || jsonb_build_array(jsonb_build_object('key', 't-' || r.cls, 'emphasis', true, 'depth', 0,
                  'cells', jsonb_build_object('account', 'Total ' || lower(r.label), 'amount', v_o)));
      if r.cls = 'COST' then
        v_rows := v_rows || jsonb_build_array(jsonb_build_object('key', 'gross', 'emphasis', true, 'depth', 0,
                    'cells', jsonb_build_object('account', 'Gross profit', 'amount', v_rev - v_cost)));
      end if;
    end loop;
    v_rows := v_rows || jsonb_build_array(jsonb_build_object('key', 'net', 'emphasis', true, 'depth', 0,
                'cells', jsonb_build_object('account', 'Net income', 'amount', v_rev - v_cost - v_exp)));
    v_caption := format('Income statement %s – %s · %s (%s)', to_char(v_from, 'DD Mon YYYY'), to_char(v_to, 'DD Mon YYYY'),
                        v_book_name, v_book_code);

  -- ── AR / AP ageing ────────────────────────────────────────────────────────
  elsif v_key in ('ar-aging', 'ap-aging') then
    v_cols := jsonb_build_array(
      jsonb_build_object('key', 'party', 'label', case when v_key = 'ar-aging' then 'Customer' else 'Vendor' end),
      jsonb_build_object('key', 'current', 'label', 'Current', 'align', 'right', 'money', true),
      jsonb_build_object('key', 'd1_30', 'label', '1–30 days', 'align', 'right', 'money', true),
      jsonb_build_object('key', 'd31_60', 'label', '31–60 days', 'align', 'right', 'money', true),
      jsonb_build_object('key', 'd61_90', 'label', '61–90 days', 'align', 'right', 'money', true),
      jsonb_build_object('key', 'd90p', 'label', '90+ days', 'align', 'right', 'money', true),
      jsonb_build_object('key', 'total', 'label', 'Total', 'align', 'right', 'money', true));
    with docs as (
      select i.customer_id party_id, c.customer_name party, i.due_date, i.outstanding_txn_amount * coalesce(i.exchange_rate, 1) amt
      from mfin.ar_invoice i join mfin.customer c on c.id = i.customer_id
      where v_key = 'ar-aging' and i.organization_id = v_org and i.accounting_book_id = v_book and i.status = 'ACTIVE'
        and i.outstanding_txn_amount > 0 and i.invoice_date <= v_as_of
      union all
      select i.vendor_id, v.vendor_name, i.due_date, i.outstanding_txn_amount * coalesce(i.exchange_rate, 1)
      from mfin.ap_invoice i join mfin.vendor v on v.id = i.vendor_id
      where v_key = 'ap-aging' and i.organization_id = v_org and i.accounting_book_id = v_book and i.status = 'ACTIVE'
        and i.outstanding_txn_amount > 0 and i.invoice_date <= v_as_of),
    b as (
      select party_id, party,
             sum(case when v_as_of - due_date <= 0 then amt else 0 end) cur,
             sum(case when v_as_of - due_date between 1 and 30 then amt else 0 end) d1,
             sum(case when v_as_of - due_date between 31 and 60 then amt else 0 end) d2,
             sum(case when v_as_of - due_date between 61 and 90 then amt else 0 end) d3,
             sum(case when v_as_of - due_date > 90 then amt else 0 end) d4,
             sum(amt) tot
      from docs group by 1, 2)
    select coalesce(jsonb_agg(jsonb_build_object('key', b.party_id, 'depth', 0, 'cells',
             jsonb_build_object('party', b.party, 'current', round(b.cur, 2), 'd1_30', round(b.d1, 2), 'd31_60', round(b.d2, 2),
                                'd61_90', round(b.d3, 2), 'd90p', round(b.d4, 2), 'total', round(b.tot, 2)))
             order by b.party), '[]'::jsonb)
           || jsonb_build_array(jsonb_build_object('key', 'total', 'emphasis', true, 'cells',
             jsonb_build_object('party', 'Total', 'current', round(coalesce(sum(b.cur), 0), 2), 'd1_30', round(coalesce(sum(b.d1), 0), 2),
                                'd31_60', round(coalesce(sum(b.d2), 0), 2), 'd61_90', round(coalesce(sum(b.d3), 0), 2),
                                'd90p', round(coalesce(sum(b.d4), 0), 2), 'total', round(coalesce(sum(b.tot), 0), 2))))
      into v_rows from b;
    v_caption := format('%s ageing as of %s · %s (%s) · days past due date',
                        case when v_key = 'ar-aging' then 'Receivables' else 'Payables' end,
                        to_char(v_as_of, 'DD Mon YYYY'), v_book_name, v_book_code);

  -- ── Project margin ────────────────────────────────────────────────────────
  else
    v_cols := '[{"key":"project","label":"Project"},
                {"key":"revenue","label":"Revenue","align":"right","money":true},
                {"key":"cost","label":"Cost","align":"right","money":true},
                {"key":"margin","label":"Margin","align":"right","money":true},
                {"key":"marginPct","label":"Margin %","align":"right"}]'::jsonb;
    with m as (
      select g.project_id,
             sum(case when g.account_class = 'REVENUE' then g.credit - g.debit else 0 end) rev,
             sum(case when g.account_class in ('COST','EXPENSE') then g.debit - g.credit else 0 end) cost
      from mfin.fn_mfin_gl_lines(v_book, v_from, v_to) g
      where g.project_id is not null
      group by 1)
    select coalesce(jsonb_agg(jsonb_build_object('key', m.project_id, 'depth', 0, 'cells',
             jsonb_build_object('project', p.project_code || ' · ' || p.project_name, 'revenue', m.rev, 'cost', m.cost,
                                'margin', m.rev - m.cost,
                                'marginPct', case when m.rev = 0 then null else round(100 * (m.rev - m.cost) / m.rev, 1) end))
             order by p.project_code), '[]'::jsonb)
           || jsonb_build_array(jsonb_build_object('key', 'total', 'emphasis', true, 'cells',
             jsonb_build_object('project', 'Total', 'revenue', coalesce(sum(m.rev), 0), 'cost', coalesce(sum(m.cost), 0),
                                'margin', coalesce(sum(m.rev - m.cost), 0),
                                'marginPct', case when coalesce(sum(m.rev), 0) = 0 then null
                                                  else round(100 * sum(m.rev - m.cost) / sum(m.rev), 1) end)))
      into v_rows
    from m join mfin.project p on p.id = m.project_id;
    v_caption := format('Project margin %s – %s · %s (%s) · revenue less cost of revenue and expenses tagged to each project',
                        to_char(v_from, 'DD Mon YYYY'), to_char(v_to, 'DD Mon YYYY'), v_book_name, v_book_code);
  end if;

  return jsonb_build_object('columns', v_cols, 'rows', v_rows, 'caption', v_caption, 'currency', v_ccy);
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 3 — DASHBOARD
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_dashboard_summary(p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_book uuid; v_ccy text; v_le uuid; v_as_of date;
  v_ar numeric; v_ar_over numeric; v_ap numeric; v_ap_over numeric; v_cash numeric;
  v_rev numeric; v_exp numeric; v_flow jsonb; v_age jsonb; v_counts jsonb; v_ar_n int; v_ap_n int;
begin
  v_org := mfin.fn_mfin_read_org('MFIN_DASHBOARD');
  v_as_of := coalesce(mfin.fn_mfin_query_date(p_query, 'asOf'), current_date);
  v_book := mfin.fn_mfin_resolve_book(v_org, p_query->>'bookCode');
  if v_book is null then
    return jsonb_build_object('connected', true, 'setUp', false, 'currency', null, 'asOf', v_as_of);
  end if;
  select ab.functional_currency_code, ab.legal_entity_id into v_ccy, v_le from mfin.accounting_book ab where ab.id = v_book;

  select coalesce(sum(i.outstanding_txn_amount * coalesce(i.exchange_rate, 1)), 0),
         coalesce(sum(case when i.due_date < v_as_of then i.outstanding_txn_amount * coalesce(i.exchange_rate, 1) else 0 end), 0),
         count(*) filter (where i.outstanding_txn_amount > 0)
    into v_ar, v_ar_over, v_ar_n
  from mfin.ar_invoice i where i.organization_id = v_org and i.accounting_book_id = v_book and i.status = 'ACTIVE';

  select coalesce(sum(i.outstanding_txn_amount * coalesce(i.exchange_rate, 1)), 0),
         coalesce(sum(case when i.due_date < v_as_of then i.outstanding_txn_amount * coalesce(i.exchange_rate, 1) else 0 end), 0),
         count(*) filter (where i.outstanding_txn_amount > 0)
    into v_ap, v_ap_over, v_ap_n
  from mfin.ap_invoice i where i.organization_id = v_org and i.accounting_book_id = v_book and i.status = 'ACTIVE';

  -- Cash position: GL balance of the bank and cash accounts — the subtree under
  -- account 1000 plus any account a receipt or payment has used as bank/cash.
  with recursive cash(id) as (
    select a.id from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id
    where c.legal_entity_id = v_le and a.account_code = '1000'
    union
    select a.id from mfin.account a join cash on a.parent_account_id = cash.id),
  used as (
    select bank_or_cash_account_id id from mfin.receipt where organization_id = v_org and accounting_book_id = v_book
    union select bank_or_cash_account_id from mfin.payment where organization_id = v_org and accounting_book_id = v_book)
  select coalesce(sum(g.debit - g.credit), 0) into v_cash
  from mfin.fn_mfin_gl_lines(v_book, null, v_as_of) g
  where g.account_id in (select id from cash union select id from used);

  select coalesce(sum(case when g.account_class = 'REVENUE' then g.credit - g.debit else 0 end), 0),
         coalesce(sum(case when g.account_class in ('COST','EXPENSE') then g.debit - g.credit else 0 end), 0)
    into v_rev, v_exp
  from mfin.fn_mfin_gl_lines(v_book, date_trunc('month', v_as_of)::date, v_as_of) g;

  -- Six calendar months of cash in (receipts) and out (payments), oldest first.
  select jsonb_agg(jsonb_build_object('month', to_char(m.m, 'YYYY-MM'), 'label', to_char(m.m, 'Mon YYYY'),
           'inflow', coalesce((select sum(r.functional_amount) from mfin.receipt r
                               where r.organization_id = v_org and r.accounting_book_id = v_book and r.status = 'ACTIVE'
                                 and date_trunc('month', r.receipt_date) = m.m), 0),
           'outflow', coalesce((select sum(p.functional_amount) from mfin.payment p
                                where p.organization_id = v_org and p.accounting_book_id = v_book and p.status = 'ACTIVE'
                                  and date_trunc('month', p.payment_date) = m.m), 0)) order by m.m)
    into v_flow
  from generate_series(date_trunc('month', v_as_of) - interval '5 months', date_trunc('month', v_as_of), interval '1 month') as m(m);

  select jsonb_agg(jsonb_build_object('key', b.key, 'label', b.label,
           'amount', coalesce((select round(sum(i.outstanding_txn_amount * coalesce(i.exchange_rate, 1)), 2)
                               from mfin.ar_invoice i
                               where i.organization_id = v_org and i.accounting_book_id = v_book and i.status = 'ACTIVE'
                                 and i.outstanding_txn_amount > 0 and (v_as_of - i.due_date) between b.lo and b.hi), 0),
           'count', (select count(*) from mfin.ar_invoice i
                     where i.organization_id = v_org and i.accounting_book_id = v_book and i.status = 'ACTIVE'
                       and i.outstanding_txn_amount > 0 and (v_as_of - i.due_date) between b.lo and b.hi)) order by b.ord)
    into v_age
  from (values (1,'current','Current',-100000,0),(2,'1-30','1–30 days',1,30),(3,'31-60','31–60 days',31,60),
               (4,'61-90','61–90 days',61,90),(5,'90+','90+ days',91,100000)) as b(ord, key, label, lo, hi);

  select jsonb_build_object(
    'customers', (select count(*) from mfin.customer where organization_id = v_org and status = 'ACTIVE'),
    'vendors', (select count(*) from mfin.vendor where organization_id = v_org and status = 'ACTIVE'),
    'openInvoices', v_ar_n, 'openBills', v_ap_n,
    'documents', (select count(*) from mfin.ar_invoice where organization_id = v_org and accounting_book_id = v_book)
               + (select count(*) from mfin.ap_invoice where organization_id = v_org and accounting_book_id = v_book)
               + (select count(*) from mfin.receipt where organization_id = v_org and accounting_book_id = v_book)
               + (select count(*) from mfin.payment where organization_id = v_org and accounting_book_id = v_book))
    into v_counts;

  return jsonb_build_object(
    'connected', true, 'setUp', true, 'currency', v_ccy, 'asOf', v_as_of,
    'totalReceivables', round(v_ar, 2), 'overdueReceivables', round(v_ar_over, 2),
    'totalPayables', round(v_ap, 2), 'overduePayables', round(v_ap_over, 2),
    'netOperatingPosition', round(v_ar - v_ap, 2), 'cashPosition', round(v_cash, 2),
    'revenueThisMonth', round(v_rev, 2), 'expensesThisMonth', round(v_exp, 2),
    'cashFlow', coalesce(v_flow, '[]'::jsonb), 'receivablesAgeing', coalesce(v_age, '[]'::jsonb), 'counts', v_counts);
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 4 — JOURNALS, BATCHES, LEDGER
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_journal_entry_json(p_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
  select jsonb_build_object(
    'id', je.id, 'organizationId', je.organization_id,
    'accountingBookId', je.accounting_book_id, 'accountingBookLabel', ab.book_code,
    'accountingPeriodId', je.accounting_period_id, 'accountingPeriodLabel', ap.period_name,
    'postingBatchId', je.posting_batch_id, 'postingBatchLabel', pb.batch_number,
    'entryNumber', je.journal_number, 'entryDate', je.journal_date,
    'sourceModuleCode', je.source_module_code, 'sourceDocumentType', je.source_document_type,
    'sourceDocumentId', je.source_document_id, 'description', je.description,
    'transactionCurrencyCode', je.transaction_currency_code, 'functionalCurrencyCode', je.functional_currency_code,
    'exchangeRate', je.exchange_rate, 'status', je.status_code, 'postedAt', je.posted_at,
    'reversalJournalEntryId', je.reversal_journal_entry_id,
    'totalDebit', coalesce((select sum(l.debit_amount) from mfin.journal_entry_line l where l.journal_entry_id = je.id and l.status = 'ACTIVE'), 0),
    'totalCredit', coalesce((select sum(l.credit_amount) from mfin.journal_entry_line l where l.journal_entry_id = je.id and l.status = 'ACTIVE'), 0),
    'lines', coalesce((
      select jsonb_agg(jsonb_build_object(
        'lineId', l.id, 'lineNumber', l.line_number, 'accountId', l.account_id,
        'accountCode', a.account_code, 'accountName', a.account_name, 'description', l.description,
        'debit', l.debit_amount, 'credit', l.credit_amount,
        'customerId', l.customer_id, 'customerName', c.customer_name,
        'vendorId', l.vendor_id, 'vendorName', v.vendor_name,
        'projectId', l.project_id, 'projectLabel', p.project_code) order by l.line_number)
      from mfin.journal_entry_line l
      join mfin.account a on a.id = l.account_id
      left join mfin.customer c on c.id = l.customer_id
      left join mfin.vendor v on v.id = l.vendor_id
      left join mfin.project p on p.id = l.project_id
      where l.journal_entry_id = je.id and l.status = 'ACTIVE'), '[]'::jsonb))
  from mfin.journal_entry je
  left join mfin.accounting_book ab on ab.id = je.accounting_book_id
  left join mfin.accounting_period ap on ap.id = je.accounting_period_id
  left join mfin.posting_batch pb on pb.id = je.posting_batch_id
  where je.id = p_id
$$;

create or replace function mfin.fn_mfin_list_journal_entries(p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_q jsonb := coalesce(p_query, '{}'::jsonb);
  v_page int := greatest(1, coalesce(nullif(v_q->>'page', '')::int, 1));
  v_size int := least(200, greatest(1, coalesce(nullif(v_q->>'pageSize', '')::int, 20)));
  v_search text := nullif(btrim(coalesce(v_q->>'search', '')), '');
  v_from date := mfin.fn_mfin_query_date(v_q, 'dateFrom'); v_to date := mfin.fn_mfin_query_date(v_q, 'dateTo');
  v_asc boolean := lower(coalesce(v_q->>'sortDir', 'desc')) = 'asc';
  v_total int; v_rows jsonb; v_ccy text;
begin
  v_org := mfin.fn_mfin_read_org('MFIN_ACC_JOURNAL');
  select ab.functional_currency_code into v_ccy from mfin.accounting_book ab where ab.id = mfin.fn_mfin_resolve_book(v_org, null);

  select count(*) into v_total from mfin.journal_entry je
  where je.organization_id = v_org and je.status = 'ACTIVE'
    and (v_from is null or je.journal_date >= v_from) and (v_to is null or je.journal_date <= v_to)
    and (v_search is null or je.journal_number ilike '%' || v_search || '%' or je.description ilike '%' || v_search || '%');

  select coalesce(jsonb_agg(mfin.fn_mfin_journal_entry_json(x.id) order by x.rn), '[]'::jsonb) into v_rows
  from (select je.id, row_number() over (order by
          case when v_asc then je.journal_date end asc, case when not v_asc then je.journal_date end desc,
          case when v_asc then je.journal_number end asc, case when not v_asc then je.journal_number end desc) rn
        from mfin.journal_entry je
        where je.organization_id = v_org and je.status = 'ACTIVE'
          and (v_from is null or je.journal_date >= v_from) and (v_to is null or je.journal_date <= v_to)
          and (v_search is null or je.journal_number ilike '%' || v_search || '%' or je.description ilike '%' || v_search || '%')
        order by rn offset (v_page - 1) * v_size limit v_size) x;

  return jsonb_build_object('rows', v_rows, 'total', v_total, 'page', v_page, 'pageSize', v_size, 'currency', v_ccy);
end $$;

create or replace function mfin.fn_mfin_get_journal_entry(p_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_org bigint;
begin
  v_org := mfin.fn_mfin_read_org('MFIN_ACC_JOURNAL');
  if not exists (select 1 from mfin.journal_entry je where je.id = p_id and je.organization_id = v_org) then
    return null;
  end if;
  return mfin.fn_mfin_journal_entry_json(p_id);
end $$;

create or replace function mfin.fn_mfin_posting_batch_json(p_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
  select jsonb_build_object(
    'id', pb.id, 'organizationId', pb.organization_id, 'accountingBookId', pb.accounting_book_id,
    'accountingBookLabel', ab.book_code, 'batchNumber', pb.batch_number, 'batchDate', pb.batch_date,
    'sourceModuleCode', pb.source_module_code, 'status', pb.status_code, 'postedAt', pb.posted_at,
    'postedBy', (select au.display_name from admin.app_user au where au.auth_user_id = pb.posted_by limit 1),
    'entryCount', (select count(*) from mfin.journal_entry je where je.posting_batch_id = pb.id and je.status = 'ACTIVE'),
    'totalDebit', coalesce((select sum(l.debit_amount) from mfin.journal_entry je join mfin.journal_entry_line l on l.journal_entry_id = je.id
                            where je.posting_batch_id = pb.id and je.status = 'ACTIVE' and l.status = 'ACTIVE'), 0),
    'totalCredit', coalesce((select sum(l.credit_amount) from mfin.journal_entry je join mfin.journal_entry_line l on l.journal_entry_id = je.id
                             where je.posting_batch_id = pb.id and je.status = 'ACTIVE' and l.status = 'ACTIVE'), 0))
  from mfin.posting_batch pb left join mfin.accounting_book ab on ab.id = pb.accounting_book_id
  where pb.id = p_id
$$;

create or replace function mfin.fn_mfin_list_posting_batches(p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_q jsonb := coalesce(p_query, '{}'::jsonb);
  v_page int := greatest(1, coalesce(nullif(v_q->>'page', '')::int, 1));
  v_size int := least(200, greatest(1, coalesce(nullif(v_q->>'pageSize', '')::int, 20)));
  v_search text := nullif(btrim(coalesce(v_q->>'search', '')), '');
  v_from date := mfin.fn_mfin_query_date(v_q, 'dateFrom'); v_to date := mfin.fn_mfin_query_date(v_q, 'dateTo');
  v_total int; v_rows jsonb; v_ccy text;
begin
  v_org := mfin.fn_mfin_read_org('MFIN_ACC_BATCH');
  select ab.functional_currency_code into v_ccy from mfin.accounting_book ab where ab.id = mfin.fn_mfin_resolve_book(v_org, null);
  select count(*) into v_total from mfin.posting_batch pb
  where pb.organization_id = v_org and pb.status = 'ACTIVE'
    and (v_from is null or pb.batch_date >= v_from) and (v_to is null or pb.batch_date <= v_to)
    and (v_search is null or pb.batch_number ilike '%' || v_search || '%');
  select coalesce(jsonb_agg(mfin.fn_mfin_posting_batch_json(x.id) order by x.batch_date desc, x.batch_number desc), '[]'::jsonb)
    into v_rows
  from (select pb.id, pb.batch_date, pb.batch_number from mfin.posting_batch pb
        where pb.organization_id = v_org and pb.status = 'ACTIVE'
          and (v_from is null or pb.batch_date >= v_from) and (v_to is null or pb.batch_date <= v_to)
          and (v_search is null or pb.batch_number ilike '%' || v_search || '%')
        order by pb.batch_date desc, pb.batch_number desc offset (v_page - 1) * v_size limit v_size) x;
  return jsonb_build_object('rows', v_rows, 'total', v_total, 'page', v_page, 'pageSize', v_size, 'currency', v_ccy);
end $$;

create or replace function mfin.fn_mfin_get_posting_batch(p_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_org bigint;
begin
  v_org := mfin.fn_mfin_read_org('MFIN_ACC_BATCH');
  if not exists (select 1 from mfin.posting_batch pb where pb.id = p_id and pb.organization_id = v_org) then
    return null;
  end if;
  return mfin.fn_mfin_posting_batch_json(p_id);
end $$;

-- One row per posted line, with a running balance per account (debit − credit)
-- computed over the account's whole history in this book, then filtered.
create or replace function mfin.fn_mfin_general_ledger(p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_q jsonb := coalesce(p_query, '{}'::jsonb); v_book uuid; v_ccy text;
  v_page int := greatest(1, coalesce(nullif(v_q->>'page', '')::int, 1));
  v_size int := least(500, greatest(1, coalesce(nullif(v_q->>'pageSize', '')::int, 50)));
  v_search text := nullif(btrim(coalesce(v_q->>'search', '')), '');
  v_from date := mfin.fn_mfin_query_date(v_q, 'dateFrom'); v_to date := mfin.fn_mfin_query_date(v_q, 'dateTo');
  v_total int; v_rows jsonb;
begin
  v_org := mfin.fn_mfin_read_org('MFIN_ACC_LEDGER');
  v_book := mfin.fn_mfin_resolve_book(v_org, v_q->>'bookCode');
  if v_book is null then
    return jsonb_build_object('rows', '[]'::jsonb, 'total', 0, 'page', v_page, 'pageSize', v_size, 'currency', null);
  end if;
  select ab.functional_currency_code into v_ccy from mfin.accounting_book ab where ab.id = v_book;

  with g as (
    select l.*, sum(l.debit - l.credit) over (partition by l.account_id
             order by l.journal_date, l.journal_number, l.line_number rows unbounded preceding) running
    from mfin.fn_mfin_gl_lines(v_book, null, v_to) l),
  f as (
    select * from g
    where (v_from is null or g.journal_date >= v_from)
      and (v_search is null or g.account_code ilike v_search || '%' or g.account_name ilike '%' || v_search || '%'
           or g.journal_number ilike '%' || v_search || '%' or g.description ilike '%' || v_search || '%'))
  select (select count(*) from f),
         coalesce((select jsonb_agg(jsonb_build_object('id', x.line_id, 'entryDate', x.journal_date, 'entryNumber', x.journal_number,
                     'accountCode', x.account_code, 'accountName', x.account_name, 'description', x.description,
                     'debit', x.debit, 'credit', x.credit, 'balance', x.running)
                     order by x.account_code, x.journal_date, x.journal_number, x.line_number)
                   from (select * from f order by account_code, journal_date, journal_number, line_number
                         offset (v_page - 1) * v_size limit v_size) x), '[]'::jsonb)
    into v_total, v_rows;
  return jsonb_build_object('rows', v_rows, 'total', v_total, 'page', v_page, 'pageSize', v_size, 'currency', v_ccy);
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 5 — COLLECTIONS AND EXPENSES
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_aging_bucket(p_days int)
returns text
language sql
immutable
as $$
  select case when p_days <= 0 then 'current' when p_days <= 30 then '1-30' when p_days <= 60 then '31-60'
              when p_days <= 90 then '61-90' else '90+' end
$$;

create or replace function mfin.fn_mfin_list_collections(p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_q jsonb := coalesce(p_query, '{}'::jsonb); v_ccy text;
  v_page int := greatest(1, coalesce(nullif(v_q->>'page', '')::int, 1));
  v_size int := least(200, greatest(1, coalesce(nullif(v_q->>'pageSize', '')::int, 20)));
  v_search text := nullif(btrim(coalesce(v_q->>'search', '')), '');
  v_party text := nullif(btrim(coalesce(v_q->>'partyId', '')), '');
  v_from date := mfin.fn_mfin_query_date(v_q, 'dateFrom'); v_to date := mfin.fn_mfin_query_date(v_q, 'dateTo');
  v_total int; v_rows jsonb;
begin
  v_org := mfin.fn_mfin_read_org('MFIN_MI_COLLECTIONS');
  select ab.functional_currency_code into v_ccy from mfin.accounting_book ab where ab.id = mfin.fn_mfin_resolve_book(v_org, null);
  v_party := case when v_party ~* '^[a-z]+:' then regexp_replace(v_party, '^[a-z]+:', '', 'i') else v_party end;

  with c as (
    select i.id, i.invoice_number, i.customer_id, cu.customer_name, i.invoice_date, i.due_date,
           i.total_txn_amount, i.outstanding_txn_amount, (current_date - i.due_date) days
    from mfin.ar_invoice i join mfin.customer cu on cu.id = i.customer_id
    where i.organization_id = v_org and i.status = 'ACTIVE' and i.outstanding_txn_amount > 0
      and (v_party is null or i.customer_id::text = v_party)
      and (v_from is null or i.invoice_date >= v_from) and (v_to is null or i.invoice_date <= v_to)
      and (v_search is null or i.invoice_number ilike '%' || v_search || '%' or cu.customer_name ilike '%' || v_search || '%'))
  select (select count(*) from c),
         coalesce((select jsonb_agg(jsonb_build_object('invoiceId', x.id, 'invoiceNumber', x.invoice_number,
                     'customerKey', x.customer_id, 'customerName', x.customer_name, 'issueDate', x.invoice_date,
                     'dueDate', x.due_date, 'amount', x.total_txn_amount, 'amountOutstanding', x.outstanding_txn_amount,
                     'daysOverdue', x.days, 'agingBucket', mfin.fn_mfin_aging_bucket(x.days),
                     'collectionStatus', case when x.days > 0 then 'overdue'
                                              when x.outstanding_txn_amount < x.total_txn_amount then 'partially-paid'
                                              else 'not-due' end) order by x.days desc, x.invoice_number)
                   from (select * from c order by days desc, invoice_number offset (v_page - 1) * v_size limit v_size) x), '[]'::jsonb)
    into v_total, v_rows;
  return jsonb_build_object('rows', v_rows, 'total', v_total, 'page', v_page, 'pageSize', v_size, 'currency', v_ccy);
end $$;

create or replace function mfin.fn_mfin_collections_summary(p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_org bigint; v_ccy text; v_res jsonb;
begin
  v_org := mfin.fn_mfin_read_org('MFIN_MI_COLLECTIONS');
  select ab.functional_currency_code into v_ccy from mfin.accounting_book ab where ab.id = mfin.fn_mfin_resolve_book(v_org, null);
  with c as (
    select i.outstanding_txn_amount amt, mfin.fn_mfin_aging_bucket(current_date - i.due_date) bucket
    from mfin.ar_invoice i where i.organization_id = v_org and i.status = 'ACTIVE' and i.outstanding_txn_amount > 0)
  select jsonb_build_object(
    'totalOutstanding', coalesce((select sum(amt) from c), 0),
    'overdueAmount', coalesce((select sum(amt) from c where bucket <> 'current'), 0),
    'invoiceCount', (select count(*) from c),
    'currency', v_ccy,
    'buckets', (select jsonb_agg(jsonb_build_object('key', b.key, 'label', b.label,
                  'amount', coalesce((select sum(amt) from c where c.bucket = b.key), 0),
                  'count', (select count(*) from c where c.bucket = b.key)) order by b.ord)
                from (values (1,'current','Current'),(2,'1-30','1–30 days'),(3,'31-60','31–60 days'),
                             (4,'61-90','61–90 days'),(5,'90+','90+ days')) as b(ord, key, label)))
    into v_res;
  return v_res;
end $$;

create or replace function mfin.fn_mfin_list_expenses(p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
declare
  v_org bigint; v_q jsonb := coalesce(p_query, '{}'::jsonb); v_ccy text;
  v_page int := greatest(1, coalesce(nullif(v_q->>'page', '')::int, 1));
  v_size int := least(200, greatest(1, coalesce(nullif(v_q->>'pageSize', '')::int, 20)));
  v_search text := nullif(btrim(coalesce(v_q->>'search', '')), '');
  v_party text := nullif(btrim(coalesce(v_q->>'partyId', '')), '');
  v_from date := mfin.fn_mfin_query_date(v_q, 'dateFrom'); v_to date := mfin.fn_mfin_query_date(v_q, 'dateTo');
  v_total int; v_rows jsonb;
begin
  v_org := mfin.fn_mfin_read_org('MFIN_MO_EXPENSE');
  select ab.functional_currency_code into v_ccy from mfin.accounting_book ab where ab.id = mfin.fn_mfin_resolve_book(v_org, null);
  v_party := case when v_party ~* '^[a-z]+:' then regexp_replace(v_party, '^[a-z]+:', '', 'i') else v_party end;

  with e as (
    select l.id, i.internal_document_number, i.vendor_invoice_number, i.invoice_date, a.account_type_code,
           l.description, l.line_amount + l.tax_amount amount, a.account_code, a.account_name,
           i.vendor_id, v.vendor_name, i.outstanding_txn_amount, i.total_txn_amount, i.status_code, l.line_number
    from mfin.ap_invoice i
    join mfin.ap_invoice_line l on l.ap_invoice_id = i.id and l.status = 'ACTIVE'
    join mfin.account a on a.id = l.expense_or_asset_account_id
    join mfin.vendor v on v.id = i.vendor_id
    where i.organization_id = v_org and i.status = 'ACTIVE'
      and (v_party is null or i.vendor_id::text = v_party)
      and (v_from is null or i.invoice_date >= v_from) and (v_to is null or i.invoice_date <= v_to)
      and (v_search is null or l.description ilike '%' || v_search || '%' or v.vendor_name ilike '%' || v_search || '%'
           or i.internal_document_number ilike '%' || v_search || '%' or a.account_name ilike '%' || v_search || '%'))
  select (select count(*) from e),
         coalesce((select jsonb_agg(jsonb_build_object('id', x.id,
                     'reference', x.internal_document_number || coalesce(' / ' || x.vendor_invoice_number, ''),
                     'expenseDate', x.invoice_date, 'category', initcap(replace(lower(coalesce(x.account_type_code, '')), '_', ' ')),
                     'description', x.description, 'amount', x.amount, 'accountCode', x.account_code, 'accountName', x.account_name,
                     'vendorKey', x.vendor_id, 'vendorName', x.vendor_name,
                     'status', case when x.outstanding_txn_amount <= 0 then 'paid'
                                    when x.outstanding_txn_amount < x.total_txn_amount then 'partially_paid'
                                    else lower(x.status_code) end)
                     order by x.invoice_date desc, x.internal_document_number desc, x.line_number)
                   from (select * from e order by invoice_date desc, internal_document_number desc, line_number
                         offset (v_page - 1) * v_size limit v_size) x), '[]'::jsonb)
    into v_total, v_rows;
  return jsonb_build_object('rows', v_rows, 'total', v_total, 'page', v_page, 'pageSize', v_size, 'currency', v_ccy);
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 6 — ACLs AND POST-CONDITIONS
-- ═══════════════════════════════════════════════════════════════════════════════
do $acl$
declare v_sig text; v_role text;
begin
  -- internal helpers
  foreach v_sig in array array['mfin.fn_mfin_read_org(text)', 'mfin.fn_mfin_resolve_book(bigint,text)',
      'mfin.fn_mfin_gl_lines(uuid,date,date)', 'mfin.fn_mfin_journal_entry_json(uuid)', 'mfin.fn_mfin_posting_batch_json(uuid)',
      'mfin.fn_mfin_account_class(text)', 'mfin.fn_mfin_query_date(jsonb,text)', 'mfin.fn_mfin_aging_bucket(integer)'] loop
    execute format('revoke all on function %s from public', v_sig);
    foreach v_role in array array['anon','authenticated'] loop
      if exists (select 1 from pg_roles where rolname = v_role) then
        execute format('revoke all on function %s from %I', v_sig, v_role);
      end if;
    end loop;
    if exists (select 1 from pg_roles where rolname = 'service_role') then
      execute format('grant execute on function %s to service_role', v_sig);
    end if;
  end loop;
  -- entry points
  foreach v_sig in array array['mfin.fn_mfin_run_report(text,jsonb)', 'mfin.fn_mfin_dashboard_summary(jsonb)',
      'mfin.fn_mfin_list_journal_entries(jsonb)', 'mfin.fn_mfin_get_journal_entry(uuid)',
      'mfin.fn_mfin_list_posting_batches(jsonb)', 'mfin.fn_mfin_get_posting_batch(uuid)', 'mfin.fn_mfin_general_ledger(jsonb)',
      'mfin.fn_mfin_list_collections(jsonb)', 'mfin.fn_mfin_collections_summary(jsonb)', 'mfin.fn_mfin_list_expenses(jsonb)'] loop
    execute format('revoke all on function %s from public', v_sig);
    if exists (select 1 from pg_roles where rolname = 'anon') then
      execute format('revoke all on function %s from anon', v_sig);
    end if;
    foreach v_role in array array['authenticated','service_role'] loop
      if exists (select 1 from pg_roles where rolname = v_role) then
        execute format('grant execute on function %s to %I', v_sig, v_role);
      end if;
    end loop;
  end loop;
end $acl$;

do $post$
declare v_bad text;
begin
  select string_agg(p.oid::regprocedure::text, ', ') into v_bad
  from pg_proc p where p.pronamespace = 'mfin'::regnamespace
    and p.proname in ('fn_mfin_run_report','fn_mfin_dashboard_summary','fn_mfin_list_journal_entries','fn_mfin_get_journal_entry',
                      'fn_mfin_list_posting_batches','fn_mfin_get_posting_batch','fn_mfin_general_ledger',
                      'fn_mfin_list_collections','fn_mfin_collections_summary','fn_mfin_list_expenses','fn_mfin_read_org')
    and (not p.prosecdef or p.provolatile <> 's' or pg_get_userbyid(p.proowner) <> 'postgres'
         or has_function_privilege('public', p.oid, 'EXECUTE'));
  if v_bad is not null then raise exception 'POST Q1 FAILED: posture wrong on %', v_bad; end if;

  -- Q2. every entry point gates through fn_mfin_read_org
  select string_agg(p.proname, ', ') into v_bad
  from pg_proc p where p.pronamespace = 'mfin'::regnamespace
    and p.proname in ('fn_mfin_run_report','fn_mfin_dashboard_summary','fn_mfin_list_journal_entries','fn_mfin_get_journal_entry',
                      'fn_mfin_list_posting_batches','fn_mfin_get_posting_batch','fn_mfin_general_ledger',
                      'fn_mfin_list_collections','fn_mfin_collections_summary','fn_mfin_list_expenses')
    and position('mfin.fn_mfin_read_org(' in pg_get_functiondef(p.oid)) = 0;
  if v_bad is not null then raise exception 'POST Q2 FAILED: ungated read(s): %', v_bad; end if;
  raise notice 'POST-CONDITIONS PASSED.';
end $post$;

commit;
