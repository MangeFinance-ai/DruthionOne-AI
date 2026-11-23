-- C16-1 — rolled-back test: an invoice or bill must sit in a period that covers its posting date.
-- Run AFTER mfin_c16_1_01_document_period_covers_PROPOSED.sql, in the Supabase SQL Editor, as postgres. Everything is rolled
-- back: the last statement always raises. Read the result from the error text:
--   ERROR: C16-1 TEST PASSED (rolled back, nothing saved): ...
--   ERROR: C16-1 TEST STOPPED (rolled back, nothing saved): <why>
--   ERROR: C16-1 TEST FAILED: <what>
--
-- What it does, inside one transaction that is always rolled back:
--   AR (and AP, if the organization has a bill): copies an existing document into a new one with a fresh number and no
--   posting date (the C14b-7a trigger fills it with the invoice date), then
--     1. inserts it in a period of the same book that does NOT contain that date  → must be refused (23514, "does not cover");
--     2. inserts it in the period that DOES contain it                              → must be accepted;
--     3. moves an existing document to the wrong period                           → must be refused.
--   The guard is a trigger, so this is the same check every create path meets (the create cores, the importers, the
--   recurring-proposal functions).

begin;

-- ▼ CHOOSE THE ORGANIZATION: 'ZAPPOS' or 'AMAZON' ▼
select set_config('c161t.target', 'ZAPPOS', true);

do $$
declare
  v_org bigint := case upper(btrim(current_setting('c161t.target'))) when 'ZAPPOS' then 221 when 'AMAZON' then 180 end;
  v_kind text; v_table regclass; v_number_col text; i jsonb; v_book uuid; v_date date; v_right uuid; v_wrong uuid; v_wrong_name text;
  v_new jsonb; v_msg text; v_state text; v_done text := ''; v_skipped text := ''; v_outside int;
begin
  if v_org is null then raise exception 'C16-1 TEST FAILED: c161t.target must be ZAPPOS or AMAZON.'; end if;
  if to_regprocedure('mfin.fn_mfin_guard_document_period()') is null then
    raise exception 'C16-1 TEST FAILED: C16-1 is not applied (mfin.fn_mfin_guard_document_period() is missing).';
  end if;

  foreach v_kind in array array['AR', 'AP'] loop
    v_table := case v_kind when 'AR' then 'mfin.ar_invoice'::regclass else 'mfin.ap_invoice'::regclass end;
    v_number_col := case v_kind when 'AR' then 'invoice_number' else 'internal_document_number' end;
    execute format('select to_jsonb(x) from %s x where x.organization_id = $1 and x.status = ''ACTIVE'' order by x.invoice_date desc, x.id limit 1', v_table)
      into i using v_org;
    if i is null then v_skipped := v_skipped || format('%s: org %s has none; ', v_kind, v_org); continue; end if;
    v_book := (i->>'accounting_book_id')::uuid;
    v_date := (i->>'invoice_date')::date;
    -- The period of this book's calendar that contains the date, and one that does not.
    select ap.id into v_right from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
      join mfin.accounting_period ap on ap.fiscal_year_id = fy.id
      where ab.id = v_book and v_date between ap.start_date and ap.end_date order by ap.period_number limit 1;
    select ap.id, ap.period_name into v_wrong, v_wrong_name from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
      join mfin.accounting_period ap on ap.fiscal_year_id = fy.id
      where ab.id = v_book and v_date not between ap.start_date and ap.end_date order by abs(ap.start_date - v_date) limit 1;
    if v_right is null or v_wrong is null then
      v_skipped := v_skipped || format('%s: the book has no %s period around %s; ', v_kind, case when v_right is null then 'covering' else 'other' end, v_date);
      continue;
    end if;

    -- ⚠️ Every unique number is new and random per run: invoice_number (AR, unique per legal entity), and for a bill both
    --    internal_document_number and vendor_invoice_number (unique per legal entity + vendor) — copying the source
    --    bill's vendor number hit ap_invoice_entity_vendor_number_uq in production.
    v_new := i - 'id' - 'posting_date' - 'posted_journal_entry_id' - 'reversal_journal_entry_id' - 'voided_at' - 'voided_by' - 'void_reason'
           || jsonb_build_object('id', gen_random_uuid(), v_number_col, 'C16-1-TEST-' || upper(left(md5(random()::text || clock_timestamp()::text), 10)),
                                 'status_code', 'DRAFT')
           || case when v_kind = 'AP' then jsonb_build_object('vendor_invoice_number', 'C16-1-TEST-V-' || upper(left(md5(random()::text || clock_timestamp()::text), 10)))
                   else '{}'::jsonb end;

    -- 1. The wrong period: refused.
    begin
      execute format('insert into %s select * from jsonb_populate_record(null::%s, $1)', v_table, v_table)
        using v_new || jsonb_build_object('accounting_period_id', v_wrong);
      raise exception 'C16-1 TEST FAILED: % accepted a new % dated % in period % (which does not contain it).', v_kind, lower(v_kind), v_date, v_wrong_name;
    exception when others then
      get stacked diagnostics v_msg = message_text, v_state = returned_sqlstate;
      if v_msg like 'C16-1 TEST FAILED%' then raise; end if;
      if v_state <> '23514' or position('does not cover' in v_msg) = 0 then
        raise exception 'C16-1 TEST STOPPED (rolled back, nothing saved): % insert in the wrong period was refused, but not by C16-1: [%] %', v_kind, v_state, v_msg;
      end if;
    end;

    -- 2. The right period: accepted (another rule refusing it stops the test, with that rule's words).
    begin
      execute format('insert into %s select * from jsonb_populate_record(null::%s, $1)', v_table, v_table)
        using v_new || jsonb_build_object('accounting_period_id', v_right);
    exception when others then
      get stacked diagnostics v_msg = message_text, v_state = returned_sqlstate;
      if position('does not cover' in v_msg) > 0 or position('another book' in v_msg) > 0 then
        raise exception 'C16-1 TEST FAILED: % insert in the covering period was refused by C16-1: %', v_kind, v_msg;
      end if;
      raise exception 'C16-1 TEST STOPPED (rolled back, nothing saved): % insert in the covering period was refused by another rule: [%] %', v_kind, v_state, v_msg;
    end;

    -- 3. Moving an existing document to the wrong period: refused.
    begin
      execute format('update %s set accounting_period_id = $1 where id = $2', v_table) using v_wrong, (i->>'id')::uuid;
      raise exception 'C16-1 TEST FAILED: % accepted moving % to period % (which does not contain its posting date).', v_kind, i->>v_number_col, v_wrong_name;
    exception when others then
      get stacked diagnostics v_msg = message_text, v_state = returned_sqlstate;
      if v_msg like 'C16-1 TEST FAILED%' then raise; end if;
      if v_state <> '23514' or position('does not cover' in v_msg) = 0 then
        raise exception 'C16-1 TEST STOPPED (rolled back, nothing saved): % move to the wrong period was refused, but not by C16-1: [%] %', v_kind, v_state, v_msg;
      end if;
    end;
    v_done := v_done || format('%s: dated %s — period %s refused, covering period accepted, move of %s refused; ', v_kind, v_date, v_wrong_name, i->>v_number_col);
  end loop;

  if v_done = '' then raise exception 'C16-1 TEST STOPPED (rolled back, nothing saved): nothing to exercise in org %: %', v_org, v_skipped; end if;
  select count(*) into v_outside from (
    select i2.id from mfin.ar_invoice i2 left join mfin.accounting_period ap on ap.id = i2.accounting_period_id
    where i2.organization_id = v_org and (ap.id is null or i2.posting_date not between ap.start_date and ap.end_date)
    union all
    select i2.id from mfin.ap_invoice i2 left join mfin.accounting_period ap on ap.id = i2.accounting_period_id
    where i2.organization_id = v_org and (ap.id is null or i2.posting_date not between ap.start_date and ap.end_date)) x;
  raise exception 'C16-1 TEST PASSED (rolled back, nothing saved): org %. %Skipped: %. Existing documents in this organization outside their period (not changed; VERIFY query 2): %.',
    v_org, v_done, coalesce(nullif(v_skipped, ''), 'none'), v_outside;
end $$;

rollback;
