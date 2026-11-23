-- C14b-7b — rolled-back test: a void or credit note may not be dated before the document's POSTING date.
-- Paste the whole file into the Supabase SQL Editor and run it once. NOTHING IS SAVED.
--
-- Choose the organization on the line marked ▼ right after BEGIN: 'ZAPPOS' (221) or 'AMAZON' (180).
--
-- STEP 1, as postgres: C14b-7a and C14b-7b must be applied (the four functions read posting_date, with the expected
-- bodies). The period covering today must be OPEN (else STOPPED). D = that period's first day, P = today. An IMPORTER
-- with IMPORT on MFIN_ADM_IMPORT, the customer, vendor and both invoice screens and CREATE on both invoice screens (an
-- OWNER or ACCOUNTANT first, else an MFIN_ADMIN; the message says which was skipped and why).
-- STEP 2, as the importer: an opening invoice and an opening bill dated D, committed while the import passes P as their
-- posting date (mfin.import_posting_date). Then, for each document, a void dated D and a credit note dated D are refused,
-- naming the posting date — where the importer holds UPDATE (void) / CREATE (credit) on that invoice screen; a step it
-- cannot run is reported, not failed. Nothing is voided or credited: every refusal comes before any write.
-- If C14b-7c is applied, its importer sets the posting date itself (D, the invoice's own period date), so the two dates
-- coincide and the refusals are reported as not exercised.
--   ERROR: C14b-7b TEST PASSED (rolled back, nothing saved). REPORT: {...}
--   ERROR: C14b-7b TEST STOPPED (rolled back, nothing saved): <why>
--   ERROR: C14b-7b TEST FAILED: <what>

begin;

-- ▼ CHOOSE THE ORGANIZATION: 'ZAPPOS' or 'AMAZON' ▼
select set_config('c14b7bt.target', 'ZAPPOS', true);

create function pg_temp.c14b7bt_reason(p_uid uuid, p_org bigint)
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
  v_org bigint := case upper(btrim(current_setting('c14b7bt.target'))) when 'ZAPPOS' then 221 when 'AMAZON' then 180 end;
  v_book uuid; v_status text; v_start date; c record; v_reason text; v_user uuid; v_roles text; v_admin uuid; v_admin_roles text;
  v_why text := ''; v_admin_why text := ''; v_bad text;
begin
  if v_org is null then raise exception 'C14b-7b TEST FAILED: c14b7bt.target must be ZAPPOS or AMAZON.'; end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'ar_invoice' and column_name = 'posting_date') then
    raise exception 'C14b-7b TEST FAILED: C14b-7a is not applied.';
  end if;
  select string_agg(x.f || ' ' || coalesce(md5(p.prosrc), 'missing'), ', ') into v_bad
  from (values ('mfin.fn_mfin_void_ar_invoice(jsonb)', '9d86bc0ca53e5779932f4fe6afb62192'), ('mfin.fn_mfin_void_ap_invoice(jsonb)', 'f71dd663becc017f1c2dc37e1c04be4b'),
               ('mfin.fn_mfin_create_ar_credit_note(jsonb,jsonb)', '975983f3223b954322ef60129050896a'),
               ('mfin.fn_mfin_create_ap_credit_note(jsonb,jsonb)', '46e5a608b71715c161cde492fdfdec5c')) as x(f, m)
  left join pg_proc p on p.oid = to_regprocedure(x.f) where md5(p.prosrc) is distinct from x.m;
  if v_bad is not null then raise exception 'C14b-7b TEST FAILED: C14b-7b is not applied, or a function is not as expected: %.', v_bad; end if;

  -- ⚠️ Not fn_mfin_resolve_book (it refuses a caller with no session): its no-code rule, read directly.
  select ab.id into v_book from mfin.accounting_book ab where ab.organization_id = v_org and ab.status = 'ACTIVE' order by ab.created_at, ab.id limit 1;
  if v_book is null then raise exception 'C14b-7b TEST STOPPED (rolled back, nothing saved): org % has no accounting book.', v_org; end if;
  select ap.status_code, ap.start_date into v_status, v_start from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
  join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and ap.status = 'ACTIVE' where ab.id = v_book and current_date between ap.start_date and ap.end_date limit 1;
  if v_status is distinct from 'OPEN' then
    raise exception 'C14b-7b TEST STOPPED (rolled back, nothing saved): the period covering today is %. Nothing was done.', coalesce(v_status, 'missing');
  end if;

  for c in
    select ur.auth_user_id as uid, string_agg(distinct ro.role_code::text, ',' order by ro.role_code::text) as roles,
           bool_or(ro.role_code::text in ('OWNER', 'ACCOUNTANT')) as preferred, bool_or(ro.role_code::text = 'MFIN_ADMIN') as admin
    from admin.user_role ur join admin.role ro on ro.role_id = ur.role_id
    where ur.organization_id = v_org and ur.status and ur.auth_user_id is not null group by 1 order by 1
  loop
    v_reason := pg_temp.c14b7bt_reason(c.uid, v_org);
    if c.preferred then
      if v_reason is null and v_user is null then v_user := c.uid; v_roles := c.roles; elsif v_reason is not null then v_why := v_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason); end if;
    elsif c.admin then
      if v_reason is null and v_admin is null then v_admin := c.uid; v_admin_roles := c.roles; elsif v_reason is not null then v_admin_why := v_admin_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason); end if;
    end if;
  end loop;
  perform set_config('request.jwt.claims', '', true); perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('c14b7bt.preferred', (v_user is not null)::text, true);
  perform set_config('c14b7bt.why', coalesce(nullif(v_why, ''), 'nobody holds the OWNER or ACCOUNTANT role in this organization'), true);
  if v_user is null then v_user := v_admin; v_roles := v_admin_roles; end if;
  if v_user is null then
    raise exception 'C14b-7b TEST STOPPED (rolled back, nothing saved): nobody in org % can import opening invoices. OWNER/ACCOUNTANT: %. MFIN_ADMIN: %', v_org, current_setting('c14b7bt.why'), coalesce(nullif(v_admin_why, ''), 'none');
  end if;
  perform set_config('c14b7bt.org', v_org::text, true);
  perform set_config('c14b7bt.user', v_user::text, true);
  perform set_config('c14b7bt.roles', v_roles, true);
  perform set_config('c14b7bt.d', v_start::text, true);
  perform set_config('c14b7bt.p', current_date::text, true);
  perform set_config('c14b7bt.tag', 'C14B7A-' || upper(left(md5(random()::text), 5)), true);
end $$;

set local role authenticated;
do $$
declare t text := current_setting('c14b7bt.tag'); d text := current_setting('c14b7bt.d'); s jsonb; r jsonb; v_ar uuid; v_ap uuid;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', current_setting('c14b7bt.user'), 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', current_setting('c14b7bt.user'), true);
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'customer', 'rows', jsonb_build_array(jsonb_build_object('code', t || '-C', 'name', t || ' customer'))));
  perform mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'vendor', 'rows', jsonb_build_array(jsonb_build_object('code', t || '-V', 'name', t || ' vendor'))));
  perform mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
  perform set_config('mfin.import_posting_date', current_setting('c14b7bt.p'), true);
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'open-ar', 'rows', jsonb_build_array(jsonb_build_object(
         'customerCode', t || '-C', 'reference', t || '-INV', 'invoiceDate', d, 'dueDate', d, 'amount', '25.00'))));
  r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
  if r->>'outcome' <> 'COMMITTED' then raise exception 'C14b-7b TEST FAILED: the opening invoice was not committed: %.', r; end if;
  v_ar := (r->'rows'->0->>'recordId')::uuid;
  -- The trigger consumes the posting date (one row), so it is passed again for the bill.
  perform set_config('mfin.import_posting_date', current_setting('c14b7bt.p'), true);
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'open-ap', 'rows', jsonb_build_array(jsonb_build_object(
         'vendorCode', t || '-V', 'reference', t || '-BILL', 'invoiceDate', d, 'dueDate', d, 'amount', '40.00'))));
  r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
  if r->>'outcome' <> 'COMMITTED' then raise exception 'C14b-7b TEST FAILED: the opening bill was not committed: %.', r; end if;
  v_ap := (r->'rows'->0->>'recordId')::uuid;
  perform set_config('mfin.import_posting_date', '', true);
  perform set_config('c14b7bt.ar', v_ar::text, true); perform set_config('c14b7bt.ap', v_ap::text, true);
end $$;

-- As postgres, the posting date the two documents got (C14b-7c's importer may have chosen it).
reset role;
select set_config('c14b7bt.pd', (select i.posting_date::text from mfin.ar_invoice i where i.id = current_setting('c14b7bt.ar')::uuid), true);

set local role authenticated;
do $$
declare d text := current_setting('c14b7bt.d'); v_ar uuid := current_setting('c14b7bt.ar')::uuid; v_ap uuid := current_setting('c14b7bt.ap')::uuid;
  v_p date := current_setting('c14b7bt.pd')::date; v_out jsonb := '{}'::jsonb; v_org bigint := current_setting('c14b7bt.org')::bigint; x record;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', current_setting('c14b7bt.user'), 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', current_setting('c14b7bt.user'), true);

  for x in select * from (values
      ('voidInvoice', 'MFIN_MI_INVOICE', 'UPDATE', format('select mfin.fn_mfin_void_ar_invoice(%L)', jsonb_build_object('arInvoiceId', v_ar, 'voidDate', d, 'reason', 'C14b-7b test'))),
      ('voidBill', 'MFIN_MO_INVOICE', 'UPDATE', format('select mfin.fn_mfin_void_ap_invoice(%L)', jsonb_build_object('apInvoiceId', v_ap, 'voidDate', d, 'reason', 'C14b-7b test'))),
      ('creditInvoice', 'MFIN_MI_INVOICE', 'CREATE', format('select mfin.fn_mfin_create_ar_credit_note(%L, %L)', jsonb_build_object('arInvoiceId', v_ar, 'creditDate', d, 'reason', 'C14b-7b test'),
                                                                 jsonb_build_array(jsonb_build_object('description', 'x', 'amount', '1')))),
      ('creditBill', 'MFIN_MO_INVOICE', 'CREATE', format('select mfin.fn_mfin_create_ap_credit_note(%L, %L)', jsonb_build_object('apInvoiceId', v_ap, 'creditDate', d, 'reason', 'C14b-7b test'),
                                                                jsonb_build_array(jsonb_build_object('description', 'x', 'amount', '1'))))
    ) as z(label, code, priv, sql) loop
    if not admin.fn_has_interface_privilege_in_org(v_org, array[x.code], x.priv) then
      v_out := v_out || jsonb_build_object(x.label, format('not exercised: no %s on %s', x.priv, x.code)); continue;
    end if;
    if v_p is not distinct from d::date then
      v_out := v_out || jsonb_build_object(x.label, 'not exercised: the posting date equals the invoice date'); continue;
    end if;
    begin
      execute x.sql;
      raise exception 'C14b-7b TEST FAILED: % dated % (before the posting date %) was accepted.', x.label, d, v_p;
    exception when others then
      if sqlerrm like 'C14b-7b TEST FAILED%' or position('posting date' in sqlerrm) = 0 then
        raise exception 'C14b-7b TEST FAILED: % refused for the wrong reason: %', x.label, sqlerrm;
      end if;
      v_out := v_out || jsonb_build_object(x.label, sqlerrm);
    end;
  end loop;
  perform set_config('c14b7bt.result', v_out::text, true);
end $$;

reset role;
do $$
declare v_res jsonb := current_setting('c14b7bt.result')::jsonb; a record; b record; v_refused int;
begin
  select * into a from mfin.ar_invoice where id = current_setting('c14b7bt.ar')::uuid;
  select * into b from mfin.ap_invoice where id = current_setting('c14b7bt.ap')::uuid;
  if a.status_code = 'VOID' or b.status_code = 'VOID' then raise exception 'C14b-7b TEST FAILED: a document was voided.'; end if;
  select count(*) into v_refused from jsonb_each_text(v_res) e where e.value like '%posting date%' and e.value not like 'not exercised%';
  raise exception 'C14b-7b TEST PASSED (rolled back, nothing saved): as % (%): invoice and bill dated % posting on % / %; % of 4 reversals dated before the posting date were refused naming it; nothing was voided or credited.% REPORT: %',
    current_setting('c14b7bt.user'), current_setting('c14b7bt.roles'), a.invoice_date, a.posting_date, b.posting_date, v_refused,
    case when current_setting('c14b7bt.preferred')::boolean then '' else ' OWNER/ACCOUNTANT not exercised: ' || current_setting('c14b7bt.why') end,
    jsonb_pretty(v_res);
end $$;

rollback;
