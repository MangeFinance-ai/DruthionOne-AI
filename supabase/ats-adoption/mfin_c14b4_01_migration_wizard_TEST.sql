-- C14b-4 — rolled-back test of the migration wizard: a run, typed totals, the source trial balance through the crosswalk,
-- imports in the run, and the live Compare.
-- Paste the whole file into the Supabase SQL Editor and run it once. NOTHING IS SAVED.
--
-- Choose the organization on the line marked ▼ right after BEGIN: 'ZAPPOS' (221) or 'AMAZON' (180).
--
-- STEP 1, as postgres: C14b-4 must be applied. The primary book must have no migration run yet (one per book: a book that
-- has one cannot host this test) and an OPEN period covering today (else STOPPED, nothing done). Two postable non-control
-- accounts. The trial balance at today BEFORE the test (MFin's existing activity is real data; the Compare is checked
-- against it). Whether the book already has a live opening balance (then the opening-tb step is not exercised). An
-- IMPORTER with IMPORT on MFIN_ADM_IMPORT, on the six record-type screens and on MFIN_ACC_JOURNAL, and CREATE on the
-- invoice screens (an OWNER or ACCOUNTANT first, else an MFIN_ADMIN, and the message says which was skipped and why).
-- STEP 2, as the importer: start a run (cut-over today; requestId again returns it; a second run for the book refused);
-- typed totals with a stale version refused; the crosswalk (old A, B, AR, AP mapped; old X unmapped); the source trial
-- balance; a customer and a vendor; an opening invoice and an opening bill IN the run; an opening trial balance in the run
-- (dated on the cut-over date by default; another date refused). Then the Compare.
-- STEP 3, as postgres: every Compare figure equals what the data says: per account MFin = before + the test's postings,
-- source = the test's source lines; b: the run's open invoice = 1100 movement checked against typed AR; c likewise; d: 3900;
-- e: debits = credits. allZero is true only if the book had no other activity.
--   ERROR: C14b-4 TEST PASSED (rolled back, nothing saved). REPORT: {...}
--   ERROR: C14b-4 TEST STOPPED (rolled back, nothing saved): <why>
--   ERROR: C14b-4 TEST FAILED: <what>

begin;

-- ▼ CHOOSE THE ORGANIZATION: 'ZAPPOS' or 'AMAZON' ▼
select set_config('c14b4t.target', 'ZAPPOS', true);

create function pg_temp.c14b4t_reason(p_uid uuid, p_org bigint)
returns text
language plpgsql
as $$
declare v_missing text[]; c text;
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
  foreach c in array array['MFIN_ADM_IMPORT', 'MFIN_MI_CUSTOMER', 'MFIN_MO_VENDOR', 'MFIN_MI_INVOICE', 'MFIN_MO_INVOICE', 'MFIN_ACC_JOURNAL'] loop
    if not admin.fn_has_interface_privilege_in_org(p_org, array[c], 'IMPORT') then v_missing := v_missing || ('IMPORT on ' || c); end if;
  end loop;
  foreach c in array array['MFIN_MI_INVOICE', 'MFIN_MO_INVOICE'] loop
    if not admin.fn_has_interface_privilege_in_org(p_org, array[c], 'CREATE') then v_missing := v_missing || ('CREATE on ' || c); end if;
  end loop;
  return case when v_missing is null then null else 'lacks ' || array_to_string(v_missing, ', ') end;
end $$;

do $$
declare
  v_org bigint := case upper(btrim(current_setting('c14b4t.target'))) when 'ZAPPOS' then 221 when 'AMAZON' then 180 end;
  v_book uuid; v_le uuid; v_period text; v_a1 text; v_a2 text; v_base jsonb;
  c record; v_reason text; v_user uuid; v_roles text; v_admin uuid; v_admin_roles text; v_why text := ''; v_admin_why text := '';
begin
  if v_org is null then raise exception 'C14b-4 TEST FAILED: c14b4t.target must be ZAPPOS or AMAZON.'; end if;
  if to_regprocedure('mfin.fn_mfin_migration_compare(jsonb)') is null then raise exception 'C14b-4 TEST FAILED: C14b-4 is not applied.'; end if;
  -- ⚠️ NOT fn_mfin_resolve_book: since 20261013200000 it refuses (42501) any organization that is not the CALLER's
  --    active one, and this step runs as postgres with no session. The same rule as its no-code branch, read directly:
  --    the organization's oldest ACTIVE book.
  select ab.id into v_book from mfin.accounting_book ab
  where ab.organization_id = v_org and ab.status = 'ACTIVE' order by ab.created_at, ab.id limit 1;
  if v_book is null then raise exception 'C14b-4 TEST STOPPED (rolled back, nothing saved): org % has no accounting book.', v_org; end if;
  if exists (select 1 from mfin.migration_run where accounting_book_id = v_book) then
    raise exception 'C14b-4 TEST STOPPED (rolled back, nothing saved): book % already has a migration run (one per book), so this test cannot start one. Nothing was done.', v_book;
  end if;
  select ab.legal_entity_id into v_le from mfin.accounting_book ab where ab.id = v_book;
  select ap.status_code into v_period from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
  join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and ap.status = 'ACTIVE' where ab.id = v_book and current_date between ap.start_date and ap.end_date limit 1;
  if v_period is distinct from 'OPEN' then
    raise exception 'C14b-4 TEST STOPPED (rolled back, nothing saved): the period covering today is %; the test posts as of today. Nothing was done.', coalesce(v_period, 'missing');
  end if;
  select min(a.account_code), max(a.account_code) into v_a1, v_a2
  from (select a.account_code from mfin.account a join mfin.chart_of_accounts ch on ch.id = a.chart_of_accounts_id
        where ch.legal_entity_id = v_le and a.status = 'ACTIVE' and a.allow_posting and not coalesce(a.control_account, false) and a.account_code <> '3900'
        order by a.account_code limit 2) a;
  if v_a1 is null or v_a1 = v_a2 then raise exception 'C14b-4 TEST STOPPED (rolled back, nothing saved): fewer than two postable non-control accounts.'; end if;
  select coalesce(jsonb_object_agg(g.account_code, g.bal), '{}'::jsonb) into v_base
  from (select account_code, round(sum(coalesce(debit, 0) - coalesce(credit, 0)), 2) as bal from mfin.fn_mfin_gl_lines(v_book, null, current_date) group by 1) g;

  for c in
    select ur.auth_user_id as uid, string_agg(distinct ro.role_code::text, ',' order by ro.role_code::text) as roles,
           bool_or(ro.role_code::text in ('OWNER', 'ACCOUNTANT')) as preferred, bool_or(ro.role_code::text = 'MFIN_ADMIN') as admin
    from admin.user_role ur join admin.role ro on ro.role_id = ur.role_id
    where ur.organization_id = v_org and ur.status and ur.auth_user_id is not null group by 1 order by 1
  loop
    v_reason := pg_temp.c14b4t_reason(c.uid, v_org);
    if c.preferred then
      if v_reason is null and v_user is null then v_user := c.uid; v_roles := c.roles; elsif v_reason is not null then v_why := v_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason); end if;
    elsif c.admin then
      if v_reason is null and v_admin is null then v_admin := c.uid; v_admin_roles := c.roles; elsif v_reason is not null then v_admin_why := v_admin_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason); end if;
    end if;
  end loop;
  perform set_config('request.jwt.claims', '', true); perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('c14b4t.preferred', (v_user is not null)::text, true);
  perform set_config('c14b4t.why', coalesce(nullif(v_why, ''), 'nobody holds the OWNER or ACCOUNTANT role in this organization'), true);
  if v_user is null then v_user := v_admin; v_roles := v_admin_roles; end if;
  if v_user is null then
    raise exception 'C14b-4 TEST STOPPED (rolled back, nothing saved): nobody in org % can run a migration. OWNER/ACCOUNTANT: %. MFIN_ADMIN: %', v_org, current_setting('c14b4t.why'), coalesce(nullif(v_admin_why, ''), 'none');
  end if;
  perform set_config('c14b4t.org', v_org::text, true);
  perform set_config('c14b4t.book', v_book::text, true);
  perform set_config('c14b4t.user', v_user::text, true);
  perform set_config('c14b4t.roles', v_roles, true);
  perform set_config('c14b4t.a1', v_a1, true);
  perform set_config('c14b4t.a2', v_a2, true);
  perform set_config('c14b4t.base', v_base::text, true);
  perform set_config('c14b4t.ob', exists (select 1 from mfin.journal_entry je where je.accounting_book_id = v_book and je.source_document_type = 'OPENING_BALANCE'
                                          and je.reversal_journal_entry_id is null and je.journal_number not like '%-REV')::text, true);
  perform set_config('c14b4t.tag', 'C14B4-' || upper(left(md5(random()::text), 5)), true);
end $$;

set local role authenticated;
do $$
declare
  t text := current_setting('c14b4t.tag'); v_a1 text := current_setting('c14b4t.a1'); v_a2 text := current_setting('c14b4t.a2');
  v_ob boolean := current_setting('c14b4t.ob')::boolean; v_day text := current_date::text; v_req uuid := gen_random_uuid();
  r jsonb; s jsonb; v_run uuid; v_ver int; v_refused jsonb := '{}'::jsonb; v_out jsonb := '{}'::jsonb;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', current_setting('c14b4t.user'), 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', current_setting('c14b4t.user'), true);

  -- The run.
  r := mfin.fn_mfin_migration_start(jsonb_build_object('cutoverDate', v_day, 'requestId', v_req));
  if r->>'status' <> 'IN_PROGRESS' or r->>'cutoverDate' <> v_day then raise exception 'C14b-4 TEST FAILED: start returned %.', r; end if;
  v_run := (r->>'runId')::uuid;
  r := mfin.fn_mfin_migration_start(jsonb_build_object('cutoverDate', v_day, 'requestId', v_req));
  if (r->>'alreadyStarted')::boolean is not true or (r->>'runId')::uuid <> v_run then raise exception 'C14b-4 TEST FAILED: the same requestId returned %.', r; end if;
  begin
    perform mfin.fn_mfin_migration_start(jsonb_build_object('cutoverDate', v_day));
    raise exception 'C14b-4 TEST FAILED: a second run for the book was started.';
  exception when others then
    if sqlerrm like 'C14b-4 TEST FAILED%' or sqlerrm not like '%already has a migration run%' then raise exception 'C14b-4 TEST FAILED: a second run refused for the wrong reason: %', sqlerrm; end if;
    v_refused := v_refused || jsonb_build_object('secondRun', sqlerrm);
  end;

  -- Typed totals: AR 30, AP 80, TB 180 / 180 (the source lines below). A stale version is refused.
  r := mfin.fn_mfin_migration_update(jsonb_build_object('runId', v_run, 'expectedVersion', 1, 'sourceTbDebits', '180', 'sourceTbCredits', '180.00', 'sourceArTotal', 30, 'sourceApTotal', '80'));
  v_ver := (r->>'version')::int;
  begin
    perform mfin.fn_mfin_migration_update(jsonb_build_object('runId', v_run, 'expectedVersion', 1, 'sourceArTotal', '31'));
    raise exception 'C14b-4 TEST FAILED: a stale version was saved.';
  exception when others then
    if sqlerrm like 'C14b-4 TEST FAILED%' or sqlerrm not like 'This run was changed by someone else%' then raise exception 'C14b-4 TEST FAILED: stale version refused for the wrong reason: %', sqlerrm; end if;
    v_refused := v_refused || jsonb_build_object('staleVersion', sqlerrm);
  end;

  -- Crosswalk and the source trial balance (old codes).
  perform mfin.fn_mfin_crosswalk_save(jsonb_build_object('entries', jsonb_build_array(
    jsonb_build_object('sourceCode', t || '-A', 'accountCode', v_a1), jsonb_build_object('sourceCode', t || '-B', 'accountCode', v_a2),
    jsonb_build_object('sourceCode', t || '-AR', 'accountCode', '1100'), jsonb_build_object('sourceCode', t || '-AP', 'accountCode', '2000'),
    jsonb_build_object('sourceCode', t || '-X'))));
  r := mfin.fn_mfin_migration_set_source_tb(jsonb_build_object('runId', v_run, 'expectedVersion', v_ver, 'lines', jsonb_build_array(
    jsonb_build_object('sourceCode', t || '-A', 'debit', '150'), jsonb_build_object('sourceCode', t || '-B', 'credit', '100'),
    jsonb_build_object('sourceCode', t || '-AR', 'debit', '30'), jsonb_build_object('sourceCode', t || '-AP', 'credit', '80'),
    jsonb_build_object('sourceCode', t || '-X', 'debit', '0'))));
  if (r->>'sourceTbLines')::int <> 5 then raise exception 'C14b-4 TEST FAILED: set_source_tb returned %.', r; end if;

  -- Masters (not in the run), then open items and the trial balance IN the run.
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'customer', 'rows', jsonb_build_array(jsonb_build_object('code', t || '-C', 'name', 'C14b-4 customer'))));
  perform mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'vendor', 'rows', jsonb_build_array(jsonb_build_object('code', t || '-V', 'name', 'C14b-4 vendor'))));
  perform mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'open-ar', 'migrationRunId', v_run,
         'rows', jsonb_build_array(jsonb_build_object('customerCode', t || '-C', 'reference', t || '-INV', 'invoiceDate', v_day, 'amount', '30.00'))));
  r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
  if r->>'outcome' <> 'COMMITTED' or s->>'migrationRunId' <> v_run::text then raise exception 'C14b-4 TEST FAILED: open-ar in the run: % / %.', s, r; end if;
  s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'open-ap', 'migrationRunId', v_run,
         'rows', jsonb_build_array(jsonb_build_object('vendorCode', t || '-V', 'reference', t || '-BILL', 'invoiceDate', v_day, 'amount', '80.00'))));
  r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
  if r->>'outcome' <> 'COMMITTED' then raise exception 'C14b-4 TEST FAILED: open-ap in the run: %.', r; end if;
  begin
    perform mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'opening-tb', 'migrationRunId', v_run, 'asOfDate', (current_date - 1)::text,
      'rows', jsonb_build_array(jsonb_build_object('accountCode', v_a1, 'debit', '150'))));
    raise exception 'C14b-4 TEST FAILED: an opening-tb dated off the cut-over date was staged in the run.';
  exception when others then
    if sqlerrm like 'C14b-4 TEST FAILED%' or position('dated on its cut-over date' in sqlerrm) = 0 then raise exception 'C14b-4 TEST FAILED: off-date opening-tb refused for the wrong reason: %', sqlerrm; end if;
    v_refused := v_refused || jsonb_build_object('openingTbOffCutover', sqlerrm);
  end;
  if not v_ob then
    s := mfin.fn_mfin_import_stage(jsonb_build_object('importType', 'opening-tb', 'migrationRunId', v_run,
           'rows', jsonb_build_array(jsonb_build_object('accountCode', v_a1, 'debit', '150'), jsonb_build_object('accountCode', v_a2, 'credit', '100'))));
    if s->>'asOfDate' <> v_day then raise exception 'C14b-4 TEST FAILED: the run''s opening-tb is not dated on the cut-over date: %.', s; end if;
    r := mfin.fn_mfin_import_commit(jsonb_build_object('jobId', s->'jobId'));
    if r->>'outcome' <> 'COMMITTED' then raise exception 'C14b-4 TEST FAILED: opening-tb in the run: %.', r; end if;
  end if;

  r := mfin.fn_mfin_migration_compare(jsonb_build_object('runId', v_run));
  v_out := jsonb_build_object('runId', v_run, 'compare', r, 'get', mfin.fn_mfin_migration_get(jsonb_build_object('runId', v_run)));
  perform set_config('c14b4t.result', jsonb_build_object('out', v_out, 'refused', v_refused)::text, true);
end $$;

reset role;
do $$
declare
  v_res jsonb := current_setting('c14b4t.result')::jsonb; c jsonb := v_res->'out'->'compare'; b jsonb := current_setting('c14b4t.base')::jsonb;
  v_ob boolean := current_setting('c14b4t.ob')::boolean; t text := current_setting('c14b4t.tag');
  a1 text := current_setting('c14b4t.a1'); a2 text := current_setting('c14b4t.a2'); v_bad text;
  v_post jsonb; v_expect_zero boolean;
begin
  -- What the test posted: open invoice Dr 1100 30 / Cr 3900 30; open bill Dr 3900 80 / Cr 2000 80; trial balance a1 +150, a2 -100, 3900 -50.
  v_post := jsonb_build_object(a1, case when v_ob then 0 else 150 end, a2, case when v_ob then 0 else -100 end, '1100', 30, '2000', -80,
                               '3900', -30 + 80 + case when v_ob then 0 else -50 end);
  -- (a) per account: mfin = before + posted, source = the test's lines (a1 150, a2 -100, 1100 30, 2000 -80), difference = mfin - source.
  select string_agg(format('%s mfin %s≠%s or source %s≠%s', k.code, e->>'mfin', coalesce((b->>k.code)::numeric, 0) + coalesce((v_post->>k.code)::numeric, 0),
                           e->>'source', k.src), '; ') into v_bad
  from (values (a1, 150::numeric), (a2, -100), ('1100', 30), ('2000', -80)) as k(code, src)
  left join lateral (select x from jsonb_array_elements(c->'checks'->'a'->'accounts') x where x->>'accountCode' = k.code) y(e) on true
  where coalesce((e->>'mfin')::numeric, 0) <> coalesce((b->>k.code)::numeric, 0) + coalesce((v_post->>k.code)::numeric, 0)
     or coalesce((e->>'source')::numeric, 0) <> k.src
     or coalesce((e->>'difference')::numeric, 0) <> coalesce((e->>'mfin')::numeric, 0) - coalesce((e->>'source')::numeric, 0);
  if v_bad is not null then raise exception 'C14b-4 TEST FAILED: Compare (a) per account is wrong: %. Compare: %', v_bad, c->'checks'->'a'; end if;
  if not exists (select 1 from jsonb_array_elements(c->'checks'->'a'->'unmapped') u where u->>'sourceCode' = t || '-X' and (u->>'balance')::numeric = 0) then
    raise exception 'C14b-4 TEST FAILED: the unmapped zero line is not listed: %.', c->'checks'->'a'->'unmapped';
  end if;
  -- (b) open AR items of the run = 30; 1100 = before + 30; typed 30.  (c) open AP items = 80; 2000 credit = -(before) + 80; typed 80.  (d) 3900.  (e) debits = credits.
  if (c->'checks'->'b'->>'openItems')::numeric <> 30 or (c->'checks'->'b'->>'controlBalance1100')::numeric <> coalesce((b->>'1100')::numeric, 0) + 30
     or (c->'checks'->'b'->>'sourceTyped')::numeric <> 30 or (c->'checks'->'b'->>'pass')::boolean <> (coalesce((b->>'1100')::numeric, 0) = 0) then
    raise exception 'C14b-4 TEST FAILED: Compare (b) is %.', c->'checks'->'b';
  end if;
  if (c->'checks'->'c'->>'openItems')::numeric <> 80 or (c->'checks'->'c'->>'controlBalance2000')::numeric <> -coalesce((b->>'2000')::numeric, 0) + 80
     or (c->'checks'->'c'->>'pass')::boolean <> (coalesce((b->>'2000')::numeric, 0) = 0) then
    raise exception 'C14b-4 TEST FAILED: Compare (c) is %.', c->'checks'->'c';
  end if;
  if (c->'checks'->'d'->>'balance3900')::numeric <> coalesce((b->>'3900')::numeric, 0) + (v_post->>'3900')::numeric then
    raise exception 'C14b-4 TEST FAILED: Compare (d) is % (before %, posted %).', c->'checks'->'d', b->>'3900', v_post->>'3900';
  end if;
  if (c->'checks'->'e'->>'mfinDebits')::numeric <> (c->'checks'->'e'->>'mfinCredits')::numeric or (c->'checks'->'e'->>'sourceFileDebits')::numeric <> 180
     or (c->'checks'->'e'->>'sourceFileCredits')::numeric <> 180 or (c->'checks'->'e'->>'pass')::boolean is not true then
    raise exception 'C14b-4 TEST FAILED: Compare (e) is %.', c->'checks'->'e';
  end if;
  v_expect_zero := not v_ob and not exists (select 1 from jsonb_each_text(b) where value::numeric <> 0) and (v_post->>'3900')::numeric = 0;
  if (c->>'allZero')::boolean <> v_expect_zero then raise exception 'C14b-4 TEST FAILED: allZero is %, expected %.', c->>'allZero', v_expect_zero; end if;
  if (select count(*) from mfin.audit_event where entity_id = (v_res->'out'->>'runId')::uuid and event_type like 'MIGRATION_%' and occurred_at >= now()) <> 3 then
    raise exception 'C14b-4 TEST FAILED: expected MIGRATION_STARTED, _UPDATED and _SOURCE_TB_SET for the run.';
  end if;
  raise exception 'C14b-4 TEST PASSED (rolled back, nothing saved): as % (%): run started (idempotent; a second run refused), typed totals (stale version refused), crosswalk, source trial balance, open invoice and bill in the run, %; the live Compare matched the data on every check (allZero %, because the book % other activity).% REPORT: %',
    current_setting('c14b4t.user'), current_setting('c14b4t.roles'),
    case when v_ob then 'opening trial balance NOT exercised (the book already has one)' else 'an opening trial balance on the cut-over date (another date refused)' end,
    c->>'allZero', case when v_expect_zero then 'had no' else 'has' end,
    case when current_setting('c14b4t.preferred')::boolean then '' else ' OWNER/ACCOUNTANT not exercised: ' || current_setting('c14b4t.why') end,
    jsonb_pretty(v_res->'refused' || jsonb_build_object('checks', jsonb_build_object('a', c->'checks'->'a'->>'pass', 'b', c->'checks'->'b', 'c', c->'checks'->'c', 'd', c->'checks'->'d', 'e', c->'checks'->'e')));
end $$;

rollback;
