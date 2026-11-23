-- C14b-7a — rolled-back test of the posting date.
-- Paste the whole file into the Supabase SQL Editor and run it once. NOTHING IS SAVED.
--
-- Choose the organization on the line marked ▼ right after BEGIN: 'ZAPPOS' (221) or 'AMAZON' (180).
--
-- STEP 1, as postgres: C14b-7a must be applied; every invoice and bill has a posting date on or after its invoice date;
-- the three rebuilt functions have their expected bodies. The primary book's period covering today must be OPEN (else
-- STOPPED). D = that period's first day (the invoice date), P = today (the posting date). An IMPORTER with IMPORT on
-- MFIN_ADM_IMPORT, MFIN_MI_CUSTOMER and MFIN_MI_INVOICE and CREATE on MFIN_MI_INVOICE (an OWNER or ACCOUNTANT first, else
-- an MFIN_ADMIN, and the message says which was skipped and why).
-- STEP 2, as the importer: a customer, then an opening invoice dated D, committed through the staged import while the
-- import passes P as its posting date (mfin.import_posting_date — what C14b-7c's importers set). If C14b-7c is applied its
-- importer sets the posting date itself (D, the invoice's own period), and the test expects that instead.
-- STEP 3, as postgres: the invoice keeps invoice_date D and its due date, posts on the posting date, and its journal is
-- dated on the posting date; AR ageing (if the importer may read it) leaves it out as of the day before it posts and
-- includes it once it has; its posting date cannot change now that it has posted.
--   ERROR: C14b-7a TEST PASSED (rolled back, nothing saved). REPORT: {...}
--   ERROR: C14b-7a TEST STOPPED (rolled back, nothing saved): <why>
--   ERROR: C14b-7a TEST FAILED: <what>

begin;

-- ▼ CHOOSE THE ORGANIZATION: 'ZAPPOS' or 'AMAZON' ▼
select set_config('c14b7at.target', 'ZAPPOS', true);

create function pg_temp.c14b7at_reason(p_uid uuid, p_org bigint)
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
  foreach c in array array['MFIN_ADM_IMPORT', 'MFIN_MI_CUSTOMER', 'MFIN_MI_INVOICE'] loop
    if not admin.fn_has_interface_privilege_in_org(p_org, array[c], 'IMPORT') then v_missing := v_missing || ('IMPORT on ' || c); end if;
  end loop;
  if not admin.fn_has_interface_privilege_in_org(p_org, array['MFIN_MI_INVOICE'], 'CREATE') then v_missing := v_missing || 'CREATE on MFIN_MI_INVOICE'::text; end if;
  return case when v_missing is null then null else 'lacks ' || array_to_string(v_missing, ', ') end;
end $$;

do $$
declare
  v_org bigint := case upper(btrim(current_setting('c14b7at.target'))) when 'ZAPPOS' then 221 when 'AMAZON' then 180 end;
  v_book uuid; v_status text; v_start date; c record; v_reason text; v_user uuid; v_roles text; v_admin uuid; v_admin_roles text;
  v_why text := ''; v_admin_why text := ''; v_bad text;
begin
  if v_org is null then raise exception 'C14b-7a TEST FAILED: c14b7at.target must be ZAPPOS or AMAZON.'; end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'ar_invoice' and column_name = 'posting_date') then
    raise exception 'C14b-7a TEST FAILED: C14b-7a is not applied.';
  end if;
  if exists (select 1 from mfin.ar_invoice where posting_date is null or posting_date < invoice_date)
     or exists (select 1 from mfin.ap_invoice where posting_date is null or posting_date < invoice_date) then
    raise exception 'C14b-7a TEST FAILED: a document has no posting date, or posts before its invoice date.';
  end if;
  select string_agg(x.f || ' ' || coalesce(md5(p.prosrc), 'missing'), ', ') into v_bad
  from (values ('mfin.fn_mfin_post_document(text,uuid)', 'e63335424cdb2bbd5fe5dc7dc5cc0ae9'), ('mfin.fn_mfin_close_period(jsonb)', '8977a41a4b899f4245f2a5153a146cc5'),
               ('mfin.fn_mfin_run_report(text,jsonb)', 'c06d4622b0335be9f7fabf8a2393c756')) as x(f, m)
  left join pg_proc p on p.oid = to_regprocedure(x.f) where md5(p.prosrc) is distinct from x.m;
  if v_bad is not null then raise exception 'C14b-7a TEST FAILED: rebuilt function(s) not as expected: %.', v_bad; end if;

  -- ⚠️ Not fn_mfin_resolve_book (it refuses a caller with no session): its no-code rule, read directly.
  select ab.id into v_book from mfin.accounting_book ab where ab.organization_id = v_org and ab.status = 'ACTIVE' order by ab.created_at, ab.id limit 1;
  if v_book is null then raise exception 'C14b-7a TEST STOPPED (rolled back, nothing saved): org % has no accounting book.', v_org; end if;
  select ap.status_code, ap.start_date into v_status, v_start from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
  join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and ap.status = 'ACTIVE' where ab.id = v_book and current_date between ap.start_date and ap.end_date limit 1;
  if v_status is distinct from 'OPEN' then
    raise exception 'C14b-7a TEST STOPPED (rolled back, nothing saved): the period covering today is %. Nothing was done.', coalesce(v_status, 'missing');
  end if;

  for c in
    select ur.auth_user_id as uid, string_agg(distinct ro.role_code::text, ',' order by ro.role_code::text) as roles,
           bool_or(ro.role_code::text in ('OWNER', 'ACCOUNTANT')) as preferred, bool_or(ro.role_code::text = 'MFIN_ADMIN') as admin
    from admin.user_role ur join admin.role ro on ro.role_id = ur.role_id
    where ur.organization_id = v_org and ur.status and ur.auth_user_id is not null group by 1 order by 1
  loop
    v_reason := pg_temp.c14b7at_reason(c.uid, v_org);
    if c.preferred then
      if v_reason is null and v_user is null then v_user := c.uid; v_roles := c.roles; elsif v_reason is not null then v_why := v_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason); end if;
    elsif c.admin then
      if v_reason is null and v_admin is null then v_admin := c.uid; v_admin_roles := c.roles; elsif v_reason is not null then v_admin_why := v_admin_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason); end if;
    end if;
  end loop;
  perform set_config('request.jwt.claims', '', true); perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('c14b7at.preferred', (v_user is not null)::text, true);
  perform set_config('c14b7at.why', coalesce(nullif(v_why, ''), 'nobody holds the OWNER or ACCOUNTANT role in this organization'), true);
  if v_user is null then v_user := v_admin; v_roles := v_admin_roles; end if;
  if v_user is null then
    raise exception 'C14b-7a TEST STOPPED (rolled back, nothing saved): nobody in org % can import opening invoices. OWNER/ACCOUNTANT: %. MFIN_ADMIN: %', v_org, current_setting('c14b7at.why'), coalesce(nullif(v_admin_why, ''), 'none');
  end if;
  perform set_config('c14b7at.org', v_org::text, true);
  perform set_config('c14b7at.user', v_user::text, true);
  perform set_config('c14b7at.roles', v_roles, true);
  perform set_config('c14b7at.d', v_start::text, true);
  perform set_config('c14b7at.p', current_date::text, true);
  -- C14b-7c's importers set the posting date themselves (the invoice's own period date here).
  perform set_config('c14b7at.c7c', exists (select 1 from pg_proc where oid = 'mfin.fn_mfin_import_stage_core(text,text,jsonb,boolean)'::regprocedure and prosrc like '%mfin.import_posting_date%')::text, true);
  perform set_config('c14b7at.tag', 'C14B7A-' || upper(left(md5(random()::text), 5)), true);
end $$;

set local role authenticated;
do $$
declare t text := current_setting('c14b7at.tag'); s jsonb; r jsonb; v_aging_before jsonb; v_aging_after jsonb; v_can_read boolean;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', current_setting('c14b7at.user'), 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', current_setting('c14b7at.user'), true);
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'customer', 'rows', jsonb_build_array(jsonb_build_object('code', t || '-C', 'name', t || ' customer'))));
  r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
  if r->>'outcome' <> 'COMMITTED' then raise exception 'C14b-7a TEST FAILED: the customer was not committed: %.', r; end if;
  -- The posting date the import passes (C14b-7c's importers set this themselves, per row).
  perform set_config('mfin.import_posting_date', current_setting('c14b7at.p'), true);
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'open-ar', 'rows', jsonb_build_array(jsonb_build_object(
         'customerCode', t || '-C', 'reference', t || '-INV', 'invoiceDate', current_setting('c14b7at.d'), 'dueDate', current_setting('c14b7at.d'), 'amount', '25.00'))));
  r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
  perform set_config('mfin.import_posting_date', '', true);
  if r->>'outcome' <> 'COMMITTED' then raise exception 'C14b-7a TEST FAILED: the opening invoice was not committed: %.', r; end if;
  perform set_config('c14b7at.invoice', r->'rows'->0->>'recordId', true);
  v_can_read := admin.fn_has_interface_privilege_in_org(current_setting('c14b7at.org')::bigint, array['MFIN_RPT_AR'], 'READ');
  if v_can_read then
    v_aging_before := mfin.fn_mfin_run_report('ar-aging', jsonb_build_object('asOf', (current_setting('c14b7at.p')::date - 1)::text));
    v_aging_after := mfin.fn_mfin_run_report('ar-aging', jsonb_build_object('asOf', current_setting('c14b7at.p')));
  end if;
  perform set_config('c14b7at.aging', jsonb_build_object('read', v_can_read, 'before', v_aging_before, 'after', v_aging_after)::text, true);
end $$;

reset role;
do $$
declare
  v_id uuid := current_setting('c14b7at.invoice')::uuid; i record; v_je_date date; v_expect date; v_aging jsonb := current_setting('c14b7at.aging')::jsonb;
  t text := current_setting('c14b7at.tag'); v_in_before boolean; v_in_after boolean; v_aging_text text := 'not checked (the importer has no READ on MFIN_RPT_AR)';
  v_immutable text; v_d date := current_setting('c14b7at.d')::date; v_p date := current_setting('c14b7at.p')::date;
begin
  select * into i from mfin.ar_invoice where id = v_id;
  v_expect := case when current_setting('c14b7at.c7c')::boolean then v_d else v_p end;
  if i.invoice_date <> v_d or i.due_date <> v_d then
    raise exception 'C14b-7a TEST FAILED: the invoice is dated % / due %, expected % / %.', i.invoice_date, i.due_date, v_d, v_d;
  end if;
  if i.posting_date <> v_expect then raise exception 'C14b-7a TEST FAILED: the invoice posts on %, expected %.', i.posting_date, v_expect; end if;
  select je.journal_date into v_je_date from mfin.journal_entry je where je.id = i.posted_journal_entry_id;
  if v_je_date is distinct from i.posting_date then raise exception 'C14b-7a TEST FAILED: the invoice''s journal is dated %, its posting date is %.', v_je_date, i.posting_date; end if;
  if (v_aging->>'read')::boolean and i.posting_date > i.invoice_date then
    v_in_before := position(t || ' customer' in coalesce(v_aging->>'before', '')) > 0;
    v_in_after := position(t || ' customer' in coalesce(v_aging->>'after', '')) > 0;
    if v_in_before or not v_in_after then
      raise exception 'C14b-7a TEST FAILED: AR ageing included the invoice before it posted (%) or left it out after (%).', v_in_before, not v_in_after;
    end if;
    v_aging_text := format('left out as of %s, included as of %s', i.posting_date - 1, i.posting_date);
  elsif (v_aging->>'read')::boolean then
    v_aging_text := 'not exercised (posting date = invoice date)';
  end if;
  begin
    update mfin.ar_invoice set posting_date = posting_date + 1 where id = v_id;
    raise exception 'C14b-7a TEST FAILED: a posted invoice''s posting date changed.';
  exception when others then
    if sqlerrm like 'C14b-7a TEST FAILED%' or position('cannot change' in sqlerrm) = 0 then raise exception 'C14b-7a TEST FAILED: posting-date guard: %', sqlerrm; end if;
    v_immutable := sqlerrm;
  end;
  raise exception 'C14b-7a TEST PASSED (rolled back, nothing saved): as % (%): an opening invoice dated % (due %) posted on % (%), its journal dated %; AR ageing: %; a posted document''s posting date is fixed.% REPORT: %',
    current_setting('c14b7at.user'), current_setting('c14b7at.roles'), i.invoice_date, i.due_date, i.posting_date,
    case when current_setting('c14b7at.c7c')::boolean then 'C14b-7c''s importer chose it' when i.posting_date > i.invoice_date then 'the date the import passed' else 'today is the period''s first day, so the two dates coincide' end,
    v_je_date, v_aging_text,
    case when current_setting('c14b7at.preferred')::boolean then '' else ' OWNER/ACCOUNTANT not exercised: ' || current_setting('c14b7at.why') end,
    jsonb_build_object('invoice', v_id, 'immutable', v_immutable);
end $$;

rollback;
