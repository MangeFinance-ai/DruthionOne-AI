-- C14b-3 — rolled-back test of the opening trial balance through the staged path (Import Center and Getting Started).
-- Paste the whole file into the Supabase SQL Editor and run it once. NOTHING IS SAVED: staged jobs, the opening journal and
-- every audit row are rolled back.
--
-- Choose the organization on the line marked ▼ right after BEGIN: 'ZAPPOS' (221) or 'AMAZON' (180).
--
-- STEP 1, as postgres: C14b-3 must be applied. The organization's primary book; the period covering today must be OPEN
-- (else STOPPED, nothing done). From the book's chart: two postable non-control accounts, a control account, and a heading
-- or inactive account if any. Whether the book already has a live opening balance (then the post itself cannot be
-- exercised and the PASSED message says so). An IMPORTER with IMPORT on MFIN_ADM_IMPORT and on MFIN_ACC_JOURNAL (an OWNER
-- or ACCOUNTANT first, else an MFIN_ADMIN, and the message says which was skipped and why). Then, directly, every row
-- rule of the validator (so they are checked even when staging is refused for the book).
-- STEP 2, as the importer: the opening-tb template; a file of bad rows staged (every row's problem named) and its commit
-- refused (nothing posted); asOfDate missing and in the future refused; then, from Getting Started (origin), a good file
-- staged, previewed and committed: one journal, the difference to 3900; a second file refused as OPENING_BALANCE_EXISTS;
-- if the book already had an opening balance, the good file is refused as OPENING_BALANCE_EXISTS instead. A session with
-- no app user is refused.
-- STEP 3, as postgres: the journal's lines and the audit trail.
--   ERROR: C14b-3 TEST PASSED (rolled back, nothing saved). REPORT: {...}
--   ERROR: C14b-3 TEST STOPPED (rolled back, nothing saved): <why>
--   ERROR: C14b-3 TEST FAILED: <what>

begin;

-- ▼ CHOOSE THE ORGANIZATION: 'ZAPPOS' or 'AMAZON' ▼
select set_config('c14b3t.target', 'ZAPPOS', true);

create function pg_temp.c14b3t_reason(p_uid uuid, p_org bigint)
returns text
language plpgsql
as $$
declare v_missing text[];
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', p_uid::text, true);
  if admin.fn_session_must_change_password() is true then return 'password change pending'; end if;
  -- ⚠️ admin.fn_session_account_usable(), the check every MFIN RPC makes since 20261007210000 (Auth account usable). NOT
  --    mfin.fn_mfin_is_active_app_user(): 20261007220000 dropped it with admin.app_user, so the repo holds no current body.
  if not admin.fn_session_account_usable() then return 'auth account not usable'; end if;
  if admin.fn_caller_organization_id() is distinct from p_org then
    return format('active organization is %s, not %s', coalesce(admin.fn_caller_organization_id()::text, 'none'), p_org);
  end if;
  if not admin.fn_has_interface_privilege_in_org(p_org, array['MFIN_ADM_IMPORT'], 'IMPORT') then v_missing := v_missing || 'IMPORT on MFIN_ADM_IMPORT'::text; end if;
  if not admin.fn_has_interface_privilege_in_org(p_org, array['MFIN_ACC_JOURNAL'], 'IMPORT') then v_missing := v_missing || 'IMPORT on MFIN_ACC_JOURNAL'::text; end if;
  return case when v_missing is null then null else 'lacks ' || array_to_string(v_missing, ', ') end;
end $$;

do $$
declare
  v_org bigint := case upper(btrim(current_setting('c14b3t.target'))) when 'ZAPPOS' then 221 when 'AMAZON' then 180 end;
  v_book uuid; v_le uuid; v_code text; v_period text; v_a1 text; v_a2 text; v_ctl text; v_head text; v_ob boolean;
  c record; v_reason text; v_user uuid; v_roles text; v_admin uuid; v_admin_roles text; v_why text := ''; v_admin_why text := '';
  r jsonb; v_issue text; x record;
begin
  if v_org is null then raise exception 'C14b-3 TEST FAILED: c14b3t.target must be ZAPPOS or AMAZON.'; end if;
  if to_regprocedure('mfin.fn_mfin_import_tb_check(bigint,uuid,date,jsonb)') is null then raise exception 'C14b-3 TEST FAILED: C14b-3 is not applied.'; end if;
  -- ⚠️ NOT fn_mfin_resolve_book: since 20261013200000 it refuses (42501) any organization that is not the CALLER's
  --    active one, and this step runs as postgres with no session. The same rule as its no-code branch, read directly:
  --    the organization's oldest ACTIVE book.
  select ab.id into v_book from mfin.accounting_book ab
  where ab.organization_id = v_org and ab.status = 'ACTIVE' order by ab.created_at, ab.id limit 1;
  if v_book is null then raise exception 'C14b-3 TEST STOPPED (rolled back, nothing saved): org % has no accounting book.', v_org; end if;
  select ab.legal_entity_id, to_jsonb(ab) ->> 'book_code' into v_le, v_code from mfin.accounting_book ab where ab.id = v_book;
  select ap.status_code into v_period
  from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
  join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and ap.status = 'ACTIVE'
  where ab.id = v_book and current_date between ap.start_date and ap.end_date limit 1;
  if v_period is distinct from 'OPEN' then
    raise exception 'C14b-3 TEST STOPPED (rolled back, nothing saved): in org %, book %, the period covering today (%) is %; the test posts as of today. Nothing was done.',
      v_org, v_code, current_date, coalesce(v_period, 'missing');
  end if;
  select min(a.account_code), max(a.account_code) into v_a1, v_a2
  from (select a.account_code from mfin.account a join mfin.chart_of_accounts ch on ch.id = a.chart_of_accounts_id
        where ch.legal_entity_id = v_le and a.status = 'ACTIVE' and a.allow_posting and not coalesce(a.control_account, false) and a.account_code <> '3900'
        order by a.account_code limit 2) a;
  select a.account_code into v_ctl from mfin.account a join mfin.chart_of_accounts ch on ch.id = a.chart_of_accounts_id
  where ch.legal_entity_id = v_le and a.control_account order by a.account_code limit 1;
  select a.account_code into v_head from mfin.account a join mfin.chart_of_accounts ch on ch.id = a.chart_of_accounts_id
  where ch.legal_entity_id = v_le and (a.status <> 'ACTIVE' or not coalesce(a.allow_posting, false)) order by a.account_code limit 1;
  if v_a1 is null or v_a1 = v_a2 then raise exception 'C14b-3 TEST STOPPED (rolled back, nothing saved): the book''s chart has fewer than two postable non-control accounts.'; end if;
  v_ob := exists (select 1 from mfin.journal_entry je where je.accounting_book_id = v_book and je.source_document_type = 'OPENING_BALANCE'
                  and je.reversal_journal_entry_id is null and je.journal_number not like '%-REV');

  -- Every row rule, directly (D3).
  r := mfin.fn_mfin_import_tb_check(v_org, v_book, current_date, jsonb_build_array(
         jsonb_build_object('accountCode', v_a1, 'debit', '100'),
         jsonb_build_object('debit', '1'),
         jsonb_build_object('accountCode', '3900', 'credit', '1'),
         jsonb_build_object('accountCode', 'NO-SUCH-C14B3', 'debit', '1'),
         jsonb_build_object('accountCode', lower(v_a1), 'credit', '2'),
         jsonb_build_object('accountCode', v_a2, 'debit', 'abc'),
         jsonb_build_object('accountCode', v_a2, 'debit', '1', 'credit', '1'),
         jsonb_build_object('accountCode', v_a2, 'debit', '-5'))
       || case when v_ctl is null then '[]'::jsonb else jsonb_build_array(jsonb_build_object('accountCode', v_ctl, 'debit', '5')) end
       || case when v_head is null then '[]'::jsonb else jsonb_build_array(jsonb_build_object('accountCode', v_head, 'debit', '5')) end);
  for x in select * from (values (1, 'VALID', null), (2, 'REJECTED', 'REQUIRED_VALUE_MISSING'), (3, 'REJECTED', 'INVALID_VALUE'), (4, 'REJECTED', 'UNRESOLVED_REFERENCE'),
                                 (5, 'REJECTED', 'DUPLICATE_IN_FILE'), (6, 'REJECTED', 'INVALID_VALUE'), (7, 'REJECTED', 'INVALID_VALUE'), (8, 'REJECTED', 'INVALID_VALUE')) as z(n, st, code) loop
    if r->'rows'->(x.n - 1)->>'status' <> x.st
       or (x.code is not null and not exists (select 1 from jsonb_array_elements(r->'rows'->(x.n - 1)->'issues') i where i->>'code' = x.code)) then
      raise exception 'C14b-3 TEST FAILED: validator row % gave %, expected % %.', x.n, r->'rows'->(x.n - 1), x.st, x.code;
    end if;
  end loop;
  if v_ctl is not null and (r->'rows'->8->>'status' <> 'REJECTED' or position('control account' in r->'rows'->8->'issues'->0->>'message') = 0) then
    raise exception 'C14b-3 TEST FAILED: a control account was not rejected: %.', r->'rows'->8;
  end if;
  if v_head is not null and (r->'rows'->(case when v_ctl is null then 8 else 9 end)->>'status') <> 'REJECTED' then
    raise exception 'C14b-3 TEST FAILED: a heading / inactive account was not rejected.';
  end if;

  for c in
    select ur.auth_user_id as uid, string_agg(distinct ro.role_code::text, ',' order by ro.role_code::text) as roles,
           bool_or(ro.role_code::text in ('OWNER', 'ACCOUNTANT')) as preferred, bool_or(ro.role_code::text = 'MFIN_ADMIN') as admin
    from admin.user_role ur join admin.role ro on ro.role_id = ur.role_id
    where ur.organization_id = v_org and ur.status and ur.auth_user_id is not null group by 1 order by 1
  loop
    v_reason := pg_temp.c14b3t_reason(c.uid, v_org);
    if c.preferred then
      if v_reason is null and v_user is null then v_user := c.uid; v_roles := c.roles; elsif v_reason is not null then v_why := v_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason); end if;
    elsif c.admin then
      if v_reason is null and v_admin is null then v_admin := c.uid; v_admin_roles := c.roles; elsif v_reason is not null then v_admin_why := v_admin_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason); end if;
    end if;
  end loop;
  perform set_config('request.jwt.claims', '', true); perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('c14b3t.preferred', (v_user is not null)::text, true);
  perform set_config('c14b3t.why', coalesce(nullif(v_why, ''), 'nobody holds the OWNER or ACCOUNTANT role in this organization'), true);
  if v_user is null then v_user := v_admin; v_roles := v_admin_roles; end if;
  if v_user is null then
    raise exception 'C14b-3 TEST STOPPED (rolled back, nothing saved): nobody in org % can stage an opening trial balance. OWNER/ACCOUNTANT: %. MFIN_ADMIN: %', v_org, current_setting('c14b3t.why'), coalesce(nullif(v_admin_why, ''), 'none');
  end if;
  perform set_config('c14b3t.org', v_org::text, true);
  perform set_config('c14b3t.book', v_book::text, true);
  perform set_config('c14b3t.user', v_user::text, true);
  perform set_config('c14b3t.roles', v_roles, true);
  perform set_config('c14b3t.a1', v_a1, true);
  perform set_config('c14b3t.a2', v_a2, true);
  perform set_config('c14b3t.ob', v_ob::text, true);
  perform set_config('c14b3t.journals', (select count(*) from mfin.journal_entry)::text, true);
  perform set_config('c14b3t.result', '{}', true);
end $$;

set local role authenticated;
do $$
declare
  v_a1 text := current_setting('c14b3t.a1'); v_a2 text := current_setting('c14b3t.a2'); v_ob boolean := current_setting('c14b3t.ob')::boolean;
  v_day text := current_date::text; r jsonb; s jsonb; p jsonb; v_out jsonb := '{}'::jsonb; v_refused jsonb := '{}'::jsonb; v_msg text; v_tag text := left(md5(random()::text), 4);
begin
  perform set_config('request.jwt.claims', json_build_object('sub', current_setting('c14b3t.user'), 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', current_setting('c14b3t.user'), true);

  r := mfin.fn_mfin_import_template('{"importType": "opening-tb"}'::jsonb);
  if r->'templates'->0->>'csvHeader' <> 'accountCode,debit,credit' or (r->'templates'->0->'fields'->0->>'required')::boolean is not true then
    raise exception 'C14b-3 TEST FAILED: the opening-tb template is %.', r;
  end if;

  -- Job rules raised before anything is staged.
  foreach v_msg in array array['missing', 'future'] loop
    begin
      perform mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'opening-tb', 'rows', jsonb_build_array(jsonb_build_object('accountCode', v_a1, 'debit', '1')))
        || case when v_msg = 'future' then jsonb_build_object('asOfDate', (current_date + 1)::text) else '{}'::jsonb end);
      raise exception 'C14b-3 TEST FAILED: asOfDate % was accepted.', v_msg;
    exception when others then
      if sqlerrm like 'C14b-3 TEST FAILED%' or (v_msg = 'missing' and sqlerrm not like 'Give the cut-over date%') or (v_msg = 'future' and sqlerrm not like '%cannot be in the future%') then
        raise exception 'C14b-3 TEST FAILED: asOfDate % refused for the wrong reason: %', v_msg, sqlerrm;
      end if;
      v_refused := v_refused || jsonb_build_object('asOfDate_' || v_msg, sqlerrm);
    end;
  end loop;

  if not v_ob then
    -- Bad rows: staged with every problem; commit refused; nothing posted.
    s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'opening-tb', 'asOfDate', v_day, 'rows', jsonb_build_array(
           jsonb_build_object('accountCode', v_a1, 'debit', '100'), jsonb_build_object('accountCode', '3900', 'credit', '1'),
           jsonb_build_object('accountCode', v_a2, 'debit', 'x' || v_tag))));
    if s->>'outcome' <> 'STAGED' or (s->>'rejected')::int <> 2 or (s->>'canCommit')::boolean is not false then raise exception 'C14b-3 TEST FAILED: staging bad rows returned %.', s; end if;
    r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
    if r->>'outcome' <> 'REFUSED' or r->'refusal'->>'code' <> 'VALIDATION_FAILED' or r->'rows'->0->>'status' <> 'NOT_COMMITTED' then
      raise exception 'C14b-3 TEST FAILED: committing bad rows returned %.', r;
    end if;
    v_refused := v_refused || jsonb_build_object('badRows', r->'refusal');

    -- Getting Started: a good file, staged, previewed, committed.
    s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'opening-tb', 'asOfDate', v_day, 'origin', 'GETTING_STARTED', 'fileName', 'opening-tb-' || v_tag || '.csv',
           'rows', jsonb_build_array(jsonb_build_object('accountCode', ' ' || v_a1 || ' ', 'debit', '150.00'), jsonb_build_object('accountCode', v_a2, 'credit', '100.00'))));
    if s->>'outcome' <> 'STAGED' or (s->>'valid')::int <> 2 or (s->>'canCommit')::boolean is not true or s->>'origin' <> 'GETTING_STARTED' or s->>'asOfDate' <> v_day then
      raise exception 'C14b-3 TEST FAILED: staging the good file returned %.', s;
    end if;
    p := mfin.fn_mfin_import_preview(jsonb_build_object('jobId', s->'jobId'));
    if p->'rows'->0->'data'->>'accountCode' <> v_a1 then raise exception 'C14b-3 TEST FAILED: preview returned %.', p; end if;
    r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
    if r->>'outcome' <> 'COMMITTED' or r->>'journalEntryId' is null then raise exception 'C14b-3 TEST FAILED: committing the good file returned %.', r; end if;
    v_out := v_out || jsonb_build_object('journalEntryId', r->'journalEntryId', 'journalNumber', r->'journalNumber', 'jobId', s->'jobId');
    r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
    if (r->>'alreadyCommitted')::boolean is not true then raise exception 'C14b-3 TEST FAILED: a second commit returned %.', r; end if;
  end if;

  -- A further trial balance for the book: refused while an opening balance is live.
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'opening-tb', 'asOfDate', v_day,
         'rows', jsonb_build_array(jsonb_build_object('accountCode', v_a1, 'debit', '7.' || length(v_tag)), jsonb_build_object('accountCode', v_a2, 'credit', '7.' || length(v_tag)))));
  if s->>'outcome' <> 'REFUSED' or s->'refusal'->>'code' <> 'OPENING_BALANCE_EXISTS' then raise exception 'C14b-3 TEST FAILED: a second trial balance returned %.', s; end if;
  v_refused := v_refused || jsonb_build_object('openingBalanceExists', s->'refusal');

  v_msg := gen_random_uuid()::text;
  perform set_config('request.jwt.claims', json_build_object('sub', v_msg, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', v_msg, true);
  begin
    perform mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'opening-tb', 'asOfDate', v_day, 'rows', jsonb_build_array(jsonb_build_object('accountCode', v_a1, 'debit', '1'))));
    raise exception 'C14b-3 TEST FAILED: a session with no app user staged a trial balance.';
  exception when others then
    if sqlerrm like 'C14b-3 TEST FAILED%' then raise; end if;
    v_refused := v_refused || jsonb_build_object('sessionWithoutAppUser', sqlerrm);
  end;
  perform set_config('c14b3t.result', jsonb_build_object('out', v_out, 'refused', v_refused)::text, true);
end $$;

reset role;
do $$
declare v_res jsonb := current_setting('c14b3t.result')::jsonb; v_ob boolean := current_setting('c14b3t.ob')::boolean; v_lines jsonb; v_audit jsonb; v_want jsonb; v_j int;
begin
  v_j := (select count(*) from mfin.journal_entry) - current_setting('c14b3t.journals')::int;
  if v_j <> (case when v_ob then 0 else 1 end) then raise exception 'C14b-3 TEST FAILED: % journal(s) were written.', v_j; end if;
  if not v_ob then
    select jsonb_object_agg(a.account_code, coalesce(l.debit_amount, 0) - coalesce(l.credit_amount, 0)) into v_lines
    from mfin.journal_entry_line l join mfin.account a on a.id = l.account_id
    where l.journal_entry_id = (v_res->'out'->>'journalEntryId')::uuid and (coalesce(l.debit_amount, 0) <> 0 or coalesce(l.credit_amount, 0) <> 0);
    if (v_lines->>current_setting('c14b3t.a1'))::numeric <> 150 or (v_lines->>current_setting('c14b3t.a2'))::numeric <> -100 or (v_lines->>'3900')::numeric <> -50 then
      raise exception 'C14b-3 TEST FAILED: the opening journal''s lines are %; expected % +150, % -100, 3900 -50.', v_lines, current_setting('c14b3t.a1'), current_setting('c14b3t.a2');
    end if;
  end if;
  select coalesce(jsonb_object_agg(k, n), '{}'::jsonb) into v_audit
  from (select e.event_type || coalesce(':' || (e.detail->>'refusal'), '') as k, count(*) as n from mfin.audit_event e
        where e.actor = current_setting('c14b3t.user')::uuid and e.occurred_at >= now() and e.event_type like 'IMPORT_%' and e.detail->>'importType' = 'opening-tb'
        group by 1) x;
  v_want := case when v_ob then '{"IMPORT_REFUSED:OPENING_BALANCE_EXISTS": 1}'::jsonb
                 else jsonb_build_object('IMPORT_STAGED', (v_audit->>'IMPORT_STAGED')::int, 'IMPORT_REFUSED:VALIDATION_FAILED', 1, 'IMPORT_COMMITTED', 1,
                                         'IMPORT_REFUSED:OPENING_BALANCE_EXISTS', 1) end;
  if v_audit <> v_want or (not v_ob and (v_audit->>'IMPORT_STAGED')::int <> 2) then raise exception 'C14b-3 TEST FAILED: audit rows are %.', v_audit; end if;
  raise exception 'C14b-3 TEST PASSED (rolled back, nothing saved): as % (%): every row rule checked directly; asOfDate missing / future refused; %; a second trial balance refused as OPENING_BALANCE_EXISTS; audit rows exact.% REPORT: %',
    current_setting('c14b3t.user'), current_setting('c14b3t.roles'),
    case when v_ob then 'the post was NOT exercised: the book already has a live opening balance' else 'bad rows staged and refused; a Getting Started file staged, previewed and committed as one journal (difference to 3900)' end,
    case when current_setting('c14b3t.preferred')::boolean then '' else ' OWNER/ACCOUNTANT not exercised: ' || current_setting('c14b3t.why') end,
    jsonb_pretty(v_res || jsonb_build_object('auditRows', v_audit, 'journalsWritten', v_j));
end $$;

rollback;
