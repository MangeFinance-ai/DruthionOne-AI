-- C14b-7c — rolled-back test: opening items keep their true dates and post on the GL date (the cut-over date in a run).
-- Paste the whole file into the Supabase SQL Editor and run it once. NOTHING IS SAVED.
--
-- Choose the organization on the line marked ▼ right after BEGIN: 'ZAPPOS' (221) or 'AMAZON' (180).
--
-- STEP 1, as postgres: C14b-7c must be applied (the four functions with their expected bodies). The primary book must
-- have no migration run yet (one per book) and an OPEN period covering today (else STOPPED). An IMPORTER with IMPORT on
-- MFIN_ADM_IMPORT, the customer, vendor and both invoice screens and CREATE on both invoice screens (an OWNER or
-- ACCOUNTANT first, else an MFIN_ADMIN; the message says which was skipped and why).
-- STEP 2, as the importer: a migration run with cut-over today; an opening invoice and an opening bill IN the run dated 40
-- days ago and due 10 days after that (before the cut-over — the old clamp would have moved it); an item dated after the
-- cut-over (refused by name); an item outside the run dated today; and, while the old path is executable and MFin's
-- first period is OPEN, an old-path item dated the day before that period.
-- STEP 3, as postgres: the run's items keep their invoice and due dates and post — journal included — on the cut-over
-- date; the item outside the run posts on its own date; the old-path item keeps its date and posts on the first period's
-- start.
--   ERROR: C14b-7c TEST PASSED (rolled back, nothing saved). REPORT: {...}
--   ERROR: C14b-7c TEST STOPPED (rolled back, nothing saved): <why>
--   ERROR: C14b-7c TEST FAILED: <what>

begin;

-- ▼ CHOOSE THE ORGANIZATION: 'ZAPPOS' or 'AMAZON' ▼
select set_config('c14b7ct.target', 'ZAPPOS', true);

create function pg_temp.c14b7ct_reason(p_uid uuid, p_org bigint)
returns text
language plpgsql
as $$
declare v_missing text[]; c text;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', p_uid::text, true);
  if admin.fn_session_must_change_password() is true then return 'password change pending'; end if;
  if not admin.fn_session_account_usable() then return 'auth account not usable'; end if;
  if admin.fn_caller_organization_id() is distinct from p_org then
    return format('active organization is %s, not %s', coalesce(admin.fn_caller_organization_id()::text, 'none'), p_org);
  end if;
  foreach c in array array['MFIN_ADM_IMPORT', 'MFIN_MI_CUSTOMER', 'MFIN_MO_VENDOR', 'MFIN_MI_INVOICE', 'MFIN_MO_INVOICE'] loop
    if not admin.fn_has_interface_privilege_in_org(p_org, array[c], 'IMPORT') then v_missing := v_missing || ('IMPORT on ' || c); end if;
  end loop;
  foreach c in array array['MFIN_MI_INVOICE', 'MFIN_MO_INVOICE'] loop
    if not admin.fn_has_interface_privilege_in_org(p_org, array[c], 'CREATE') then v_missing := v_missing || ('CREATE on ' || c); end if;
  end loop;
  return case when v_missing is null then null else 'lacks ' || array_to_string(v_missing, ', ') end;
end $$;

do $$
declare
  v_org bigint := case upper(btrim(current_setting('c14b7ct.target'))) when 'ZAPPOS' then 221 when 'AMAZON' then 180 end;
  v_book uuid; v_status text; v_start date; c record; v_reason text; v_user uuid; v_roles text; v_admin uuid; v_admin_roles text;
  v_why text := ''; v_admin_why text := ''; v_bad text; v_first date; v_first_code text;
begin
  if v_org is null then raise exception 'C14b-7c TEST FAILED: c14b7ct.target must be ZAPPOS or AMAZON.'; end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'ar_invoice' and column_name = 'posting_date') then
    raise exception 'C14b-7c TEST FAILED: C14b-7a is not applied.';
  end if;
  select string_agg(x.f || ' ' || coalesce(md5(p.prosrc), 'missing'), ', ') into v_bad
  from (values ('mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)', 'ff6b3fac7fcf430f5de4d74d120b0fc1'),
               ('mfin.fn_mfin_import_stage_core(text,text,jsonb,boolean)', '31a9010ed039760cac023d60da808ab1'),
               ('mfin.fn_mfin_import_stage(jsonb)', '65ee875b32ce988cca9b4706db96ac46'),
               ('mfin.fn_mfin_import_commit(jsonb)', '7328310900d0506e711eed5fca83665f')) as x(f, m)
  left join pg_proc p on p.oid = to_regprocedure(x.f) where md5(p.prosrc) is distinct from x.m;
  if v_bad is not null then raise exception 'C14b-7c TEST FAILED: C14b-7c is not applied, or a function is not as expected: %.', v_bad; end if;

  -- ⚠️ Not fn_mfin_resolve_book (it refuses a caller with no session): its no-code rule, read directly.
  select ab.id into v_book from mfin.accounting_book ab where ab.organization_id = v_org and ab.status = 'ACTIVE' order by ab.created_at, ab.id limit 1;
  if v_book is null then raise exception 'C14b-7c TEST STOPPED (rolled back, nothing saved): org % has no accounting book.', v_org; end if;
  select ap.status_code, ap.start_date into v_status, v_start from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
  join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and ap.status = 'ACTIVE' where ab.id = v_book and current_date between ap.start_date and ap.end_date limit 1;
  if exists (select 1 from mfin.migration_run where accounting_book_id = v_book) then
    raise exception 'C14b-7c TEST STOPPED (rolled back, nothing saved): book % already has a migration run (one per book), so this test cannot start one. Nothing was done.', v_book;
  end if;
  -- MFin's first period (the old path posts items dated before it on its first day).
  select ap.start_date, ap.status_code into v_first, v_first_code from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
  join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and ap.status = 'ACTIVE' where ab.id = v_book order by ap.start_date limit 1;
  perform set_config('c14b7ct.first_start', coalesce(v_first::text, ''), true);
  perform set_config('c14b7ct.pre_date', case when v_first_code = 'OPEN' then (v_first - 1)::text else '' end, true);
  perform set_config('c14b7ct.pre_why', case when v_first is null then 'the book has no period' when v_first_code <> 'OPEN' then format('the book''s first period (from %s) is %s', v_first, v_first_code) else '' end, true);
  if v_status is distinct from 'OPEN' then
    raise exception 'C14b-7c TEST STOPPED (rolled back, nothing saved): the period covering today is %. Nothing was done.', coalesce(v_status, 'missing');
  end if;

  for c in
    select ur.auth_user_id as uid, string_agg(distinct ro.role_code::text, ',' order by ro.role_code::text) as roles,
           bool_or(ro.role_code::text in ('OWNER', 'ACCOUNTANT')) as preferred, bool_or(ro.role_code::text = 'MFIN_ADMIN') as admin
    from admin.user_role ur join admin.role ro on ro.role_id = ur.role_id
    where ur.organization_id = v_org and ur.status and ur.auth_user_id is not null group by 1 order by 1
  loop
    v_reason := pg_temp.c14b7ct_reason(c.uid, v_org);
    if c.preferred then
      if v_reason is null and v_user is null then v_user := c.uid; v_roles := c.roles; elsif v_reason is not null then v_why := v_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason); end if;
    elsif c.admin then
      if v_reason is null and v_admin is null then v_admin := c.uid; v_admin_roles := c.roles; elsif v_reason is not null then v_admin_why := v_admin_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason); end if;
    end if;
  end loop;
  perform set_config('request.jwt.claims', '', true); perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('c14b7ct.preferred', (v_user is not null)::text, true);
  perform set_config('c14b7ct.why', coalesce(nullif(v_why, ''), 'nobody holds the OWNER or ACCOUNTANT role in this organization'), true);
  if v_user is null then v_user := v_admin; v_roles := v_admin_roles; end if;
  if v_user is null then
    raise exception 'C14b-7c TEST STOPPED (rolled back, nothing saved): nobody in org % can import opening invoices. OWNER/ACCOUNTANT: %. MFIN_ADMIN: %', v_org, current_setting('c14b7ct.why'), coalesce(nullif(v_admin_why, ''), 'none');
  end if;
  perform set_config('c14b7ct.org', v_org::text, true);
  perform set_config('c14b7ct.user', v_user::text, true);
  perform set_config('c14b7ct.roles', v_roles, true);
  perform set_config('c14b7ct.d', v_start::text, true);
  perform set_config('c14b7ct.p', current_date::text, true);
  perform set_config('c14b7ct.tag', 'C14B7A-' || upper(left(md5(random()::text), 5)), true);
end $$;

set local role authenticated;
do $$
declare t text := current_setting('c14b7ct.tag'); v_day date := current_date; v_d0 date := current_date - 40; s jsonb; r jsonb; v_run uuid;
  v_out jsonb := '{}'::jsonb; v_old jsonb;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', current_setting('c14b7ct.user'), 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', current_setting('c14b7ct.user'), true);
  r := mfin.fn_mfin_migration_start(jsonb_build_object('cutoverDate', v_day::text));
  v_run := (r->>'runId')::uuid;
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'customer', 'rows', jsonb_build_array(jsonb_build_object('code', t || '-C', 'name', t || ' customer'))));
  perform mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'vendor', 'rows', jsonb_build_array(jsonb_build_object('code', t || '-V', 'name', t || ' vendor'))));
  perform mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));

  -- In the run: dated 40 days before the cut-over, due 10 days later (still before the cut-over: no clamp any more).
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'open-ar', 'migrationRunId', v_run, 'rows', jsonb_build_array(jsonb_build_object(
         'customerCode', t || '-C', 'reference', t || '-INV', 'invoiceDate', v_d0::text, 'dueDate', (v_d0 + 10)::text, 'amount', '30.00'))));
  r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
  if r->>'outcome' <> 'COMMITTED' then raise exception 'C14b-7c TEST FAILED: the opening invoice in the run was not committed: %.', r; end if;
  v_out := v_out || jsonb_build_object('runInvoice', r->'rows'->0->>'recordId');
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'open-ap', 'migrationRunId', v_run, 'rows', jsonb_build_array(jsonb_build_object(
         'vendorCode', t || '-V', 'reference', t || '-BILL', 'invoiceDate', v_d0::text, 'dueDate', (v_d0 + 10)::text, 'amount', '30.00'))));
  r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
  if r->>'outcome' <> 'COMMITTED' then raise exception 'C14b-7c TEST FAILED: the opening bill in the run was not committed: %.', r; end if;
  v_out := v_out || jsonb_build_object('runBill', r->'rows'->0->>'recordId');
  -- ⚠️ The posting-date setting must not outlive the row it was set for.
  if coalesce(current_setting('mfin.import_posting_date', true), '') <> '' then
    raise exception 'C14b-7c TEST FAILED: after the run''s imports, mfin.import_posting_date is still "%".', current_setting('mfin.import_posting_date', true);
  end if;

  -- In the run, dated after the cut-over: refused by name at staging.
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'open-ar', 'migrationRunId', v_run, 'rows', jsonb_build_array(jsonb_build_object(
         'customerCode', t || '-C', 'reference', t || '-LATE', 'invoiceDate', (v_day + 1)::text, 'amount', '5'))));
  if (s->>'canCommit')::boolean or position('after the migration run''s cut-over' in coalesce(s->'rows'->0->'issues'->0->>'message', '')) = 0 then
    raise exception 'C14b-7c TEST FAILED: an item dated after the cut-over was not refused by name: %.', s;
  end if;
  v_out := v_out || jsonb_build_object('afterCutoverRefused', s->'rows'->0->'issues'->0->>'message');

  -- Outside the run, dated today: posts on its own date.
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'open-ar', 'rows', jsonb_build_array(jsonb_build_object(
         'customerCode', t || '-C', 'reference', t || '-OUT', 'invoiceDate', v_day::text, 'amount', '7'))));
  r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
  if r->>'outcome' <> 'COMMITTED' then raise exception 'C14b-7c TEST FAILED: the opening invoice outside the run was not committed: %.', r; end if;
  v_out := v_out || jsonb_build_object('outsideInvoice', r->'rows'->0->>'recordId');

  -- The old path (until C14b-6), dated before MFin's first period: true dates, posted on the first period's start.
  -- The old path gates on CREATE (on Import, the customer and the invoice screens), not IMPORT.
  if nullif(current_setting('c14b7ct.pre_date'), '') is not null and has_function_privilege('mfin.fn_mfin_import_run(text,text,jsonb,boolean)', 'execute')
     and admin.fn_has_interface_privilege_in_org(current_setting('c14b7ct.org')::bigint, array['MFIN_ADM_IMPORT'], 'CREATE')
     and admin.fn_has_interface_privilege_in_org(current_setting('c14b7ct.org')::bigint, array['MFIN_MI_CUSTOMER'], 'CREATE')
     and admin.fn_has_interface_privilege_in_org(current_setting('c14b7ct.org')::bigint, array['MFIN_MI_INVOICE'], 'CREATE') then
    v_old := mfin.fn_mfin_import_run('open-ar', 'c14b7c-test.csv', jsonb_build_array(jsonb_build_object(
               'customerCode', t || '-C', 'reference', t || '-OLD', 'invoiceDate', current_setting('c14b7ct.pre_date'),
               'dueDate', current_setting('c14b7ct.pre_date'), 'amount', '9')), false);
    if (v_old->>'created')::int <> 1 then raise exception 'C14b-7c TEST FAILED: the old path did not create the pre-period invoice: %.', v_old; end if;
    v_out := v_out || jsonb_build_object('oldPathInvoice', v_old->'rows'->0->>'recordId');
  end if;
  perform set_config('c14b7ct.result', (v_out || jsonb_build_object('run', v_run, 'd0', v_d0))::text, true);
end $$;

-- As postgres: what a normal invoice for that customer needs (read directly; the importer may not read these tables).
reset role;
do $$
declare t text := current_setting('c14b7ct.tag'); c record; v_book uuid; v_period uuid; v_ccy text; v_acct uuid; v_proj uuid;
begin
  select cu.id, cu.legal_entity_id, cu.payment_term_id into c from mfin.customer cu where cu.organization_id = current_setting('c14b7ct.org')::bigint and cu.customer_code = t || '-C';
  select ab.id, ab.functional_currency_code into v_book, v_ccy from mfin.accounting_book ab where ab.organization_id = current_setting('c14b7ct.org')::bigint and ab.status = 'ACTIVE' order by ab.created_at, ab.id limit 1;
  select ap.id into v_period from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
  join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and ap.status = 'ACTIVE' where ab.id = v_book and current_date between ap.start_date and ap.end_date limit 1;
  select a.id into v_acct from mfin.account a join mfin.chart_of_accounts ch on ch.id = a.chart_of_accounts_id
  where ch.legal_entity_id = c.legal_entity_id and a.status = 'ACTIVE' and a.allow_posting and not coalesce(a.control_account, false)
    and upper(a.account_type_code) in ('REVENUE', 'INCOME') order by a.account_code limit 1;
  select p.id into v_proj from mfin.project p where p.organization_id = current_setting('c14b7ct.org')::bigint and p.project_code = 'GENERAL' and p.status = 'ACTIVE' limit 1;
  perform set_config('c14b7ct.normal', jsonb_strip_nulls(jsonb_build_object(
    'header', jsonb_build_object('legalEntityId', c.legal_entity_id, 'customerId', c.id, 'accountingBookId', v_book, 'accountingPeriodId', v_period,
                                 'paymentTermId', c.payment_term_id, 'invoiceDate', current_date, 'dueDate', current_date + 30, 'transactionCurrencyCode', v_ccy),
    'account', v_acct, 'project', v_proj))::text, true);
end $$;

-- As the importer, in the SAME transaction: a normal invoice; then one created while the import context is on (as a later
-- import's would be) — neither may pick up a posting date left over from the run's items.
set local role authenticated;
do $$
declare n jsonb := current_setting('c14b7ct.normal')::jsonb; v_lines jsonb; v_1 uuid; v_2 uuid; v_prev text;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', current_setting('c14b7ct.user'), 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', current_setting('c14b7ct.user'), true);
  if n->>'account' is null then perform set_config('c14b7ct.normal_result', '{"skipped": "no postable revenue account in the chart"}', true); return; end if;
  v_lines := jsonb_build_array(jsonb_strip_nulls(jsonb_build_object('description', 'C14b-7c normal invoice', 'quantity', '1', 'unitPrice', '11.00',
               'taxAmount', '0', 'revenueAccountId', n->>'account', 'projectId', n->>'project')));
  v_1 := mfin.fn_mfin_create_ar_invoice(n->'header', v_lines);
  v_prev := coalesce(current_setting('mfin.import_context', true), '');
  perform set_config('mfin.import_context', 'on', true);
  v_2 := mfin.fn_mfin_create_ar_invoice(n->'header', v_lines);
  perform set_config('mfin.import_context', v_prev, true);
  perform set_config('c14b7ct.normal_result', jsonb_build_object('normal', v_1, 'normalInImportContext', v_2)::text, true);
end $$;

reset role;
do $$
declare v_res jsonb := current_setting('c14b7ct.result')::jsonb; v_cut date := current_date; v_d0 date := (v_res->>'d0')::date;
  a record; b record; o record; p record; v_old text := 'not exercised';
begin
  select i.*, je.journal_date into a from mfin.ar_invoice i left join mfin.journal_entry je on je.id = i.posted_journal_entry_id where i.id = (v_res->>'runInvoice')::uuid;
  select i.*, je.journal_date into b from mfin.ap_invoice i left join mfin.journal_entry je on je.id = i.posted_journal_entry_id where i.id = (v_res->>'runBill')::uuid;
  if a.invoice_date <> v_d0 or a.due_date <> v_d0 + 10 or a.posting_date <> v_cut or a.journal_date is distinct from v_cut then
    raise exception 'C14b-7c TEST FAILED: the run''s invoice is dated % due % posting % journal %; expected % / % / % / %.', a.invoice_date, a.due_date, a.posting_date, a.journal_date, v_d0, v_d0 + 10, v_cut, v_cut;
  end if;
  if b.invoice_date <> v_d0 or b.due_date <> v_d0 + 10 or b.posting_date <> v_cut or b.journal_date is distinct from v_cut then
    raise exception 'C14b-7c TEST FAILED: the run''s bill is dated % due % posting % journal %; expected % / % / % / %.', b.invoice_date, b.due_date, b.posting_date, b.journal_date, v_d0, v_d0 + 10, v_cut, v_cut;
  end if;
  select i.*, je.journal_date into o from mfin.ar_invoice i left join mfin.journal_entry je on je.id = i.posted_journal_entry_id where i.id = (v_res->>'outsideInvoice')::uuid;
  if o.posting_date <> o.invoice_date or o.journal_date is distinct from o.invoice_date then
    raise exception 'C14b-7c TEST FAILED: the invoice outside the run posts on % (journal %), not its own date %.', o.posting_date, o.journal_date, o.invoice_date;
  end if;
  -- Normal invoices created after the run's items, in the same transaction: each posts on its own invoice date.
  if current_setting('c14b7ct.normal_result')::jsonb ? 'normal' then
    if exists (select 1 from mfin.ar_invoice i where i.id in ((current_setting('c14b7ct.normal_result')::jsonb->>'normal')::uuid,
                                                             (current_setting('c14b7ct.normal_result')::jsonb->>'normalInImportContext')::uuid)
               and i.posting_date <> i.invoice_date) then
      raise exception 'C14b-7c TEST FAILED: a normal invoice created after the run''s items did not post on its own date: %.',
        (select jsonb_agg(jsonb_build_object('invoiceDate', i.invoice_date, 'postingDate', i.posting_date)) from mfin.ar_invoice i
         where i.id in ((current_setting('c14b7ct.normal_result')::jsonb->>'normal')::uuid, (current_setting('c14b7ct.normal_result')::jsonb->>'normalInImportContext')::uuid));
    end if;
  end if;
  if v_res ? 'oldPathInvoice' then
    select i.*, je.journal_date into p from mfin.ar_invoice i left join mfin.journal_entry je on je.id = i.posted_journal_entry_id where i.id = (v_res->>'oldPathInvoice')::uuid;
    if p.invoice_date <> current_setting('c14b7ct.pre_date')::date or p.posting_date <> current_setting('c14b7ct.first_start')::date or p.journal_date is distinct from p.posting_date then
      raise exception 'C14b-7c TEST FAILED: the old path''s pre-period invoice is dated % posting % journal %; expected % / %.', p.invoice_date, p.posting_date, p.journal_date,
        current_setting('c14b7ct.pre_date'), current_setting('c14b7ct.first_start');
    end if;
    v_old := format('dated %s, due %s, posted on the first period''s start %s', p.invoice_date, p.due_date, p.posting_date);
  elsif current_setting('c14b7ct.pre_why') <> '' then v_old := 'not exercised: ' || current_setting('c14b7ct.pre_why');
  else v_old := 'not exercised: fn_mfin_import_run is retired (C14b-6), or the importer lacks the old path''s CREATE on Import / customers / invoices';
  end if;
  raise exception 'C14b-7c TEST PASSED (rolled back, nothing saved): as % (%): in a migration run with cut-over %, an invoice and a bill dated % (due %) kept those dates and posted on the cut-over (journals dated %); an item dated after the cut-over was refused by name; outside the run an item posted on its own date; the posting-date setting was cleared after the run''s items, and %; old path, pre-period: %.% REPORT: %',
    current_setting('c14b7ct.user'), current_setting('c14b7ct.roles'), v_cut, v_d0, v_d0 + 10, a.journal_date,
    case when current_setting('c14b7ct.normal_result')::jsonb ? 'normal' then 'two normal invoices created afterwards in the same transaction (one inside an import context) posted on their own date'
         else 'the normal-invoice check was NOT exercised (' || (current_setting('c14b7ct.normal_result')::jsonb->>'skipped') || ')' end, v_old,
    case when current_setting('c14b7ct.preferred')::boolean then '' else ' OWNER/ACCOUNTANT not exercised: ' || current_setting('c14b7ct.why') end,
    jsonb_pretty(v_res - 'd0');
end $$;

rollback;
