-- Bank reconciliation — rolled-back end-to-end test (C11 engine, C11b baseline, C12 workflow).
-- Paste the whole file into the Supabase SQL Editor and run it once. NOTHING IS SAVED.
--
-- ============================================================================
-- CHOOSE THE TARGET: the one line marked ▼ below, right after BEGIN
-- ============================================================================
--   'ZAPPOS'  Zappos (Test), org 221, fixture C8z (bank account 22100000-c8c8-4c8c-8c8c-000000000001,
--             statement 22100000-c8c8-4c8c-8c8c-000000000002); preparer riley.testadmin@amazon.com.
--   'AMAZON'  AMAZON 001, org 180, fixture C8 (bank account 0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0001,
--             statement 0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0002); preparer = first qualifying org-180
--             user (preference below).
-- Lines are looked up by line_number; the period end is the statement's period_to.
--
-- ============================================================================
-- WHAT YOU WILL SEE, AND WHY IT IS AN "ERROR"
-- ============================================================================
-- The SQL Editor only shows the result of the LAST statement, and the last statement must be
-- ROLLBACK, so the final block reports through an exception (which also guarantees the rollback):
--   ERROR: RECON TEST PASSED (rolled back, nothing saved). REPORT: {...}
--   ERROR: RECON TEST STOPPED BEFORE APPROVAL (rolled back, nothing saved): <why>. REPORT: {...}
--   ERROR: RECON TEST FAILED: <which expectation, and what was found>
--
-- ============================================================================
-- THE USERS, AND WHY
-- ============================================================================
-- STEP 1 runs as the SQL Editor's own role (postgres). A user is accepted only if, with its
-- JWT claims set, the REAL functions agree: admin.fn_has_interface_privilege_in_org on
-- MFIN_ACC_BANK_RECON for every privilege needed (the oracle the functions themselves use;
-- FULL_ACCESS counts as CREATE/READ/UPDATE/DELETE and NEVER as APPROVE), no password change
-- pending, mfin.fn_mfin_is_active_app_user(), and admin.fn_caller_organization_id() = the
-- target organization. Role assignments are PER INTERFACE: a role's grant on the screen only
-- reaches a user with an active admin.user_role row on MFIN_ACC_BANK_RECON itself.
--   Preparer (READ, CREATE, UPDATE): ZAPPOS = Riley; AMAZON = ACCOUNTANT > OWNER > MFIN_ADMIN >
--     FINAD > any role on the screen, ties by auth_user_id.
--   Approver (READ, APPROVE), a DIFFERENT user of the same organization: CONTROLLER first (the
--     role C7 grants APPROVE to), then any other role on the screen, ties by auth_user_id.
-- Every rejected candidate is listed with its auth_user_id and the first failing rule. If no
-- approver qualifies, the test still runs everything up to submit and the RCN-008 refusal,
-- then stops and names the candidates. It never edits a user, an assignment or a grant.
--
-- ============================================================================
-- OPTIONAL, TEST-ONLY: LIFT THE APPROVER'S PASSWORD-CHANGE FLAG FOR THIS RUN
-- ============================================================================
-- A session whose account carries auth.users.raw_app_meta_data.must_change_password = true
-- holds NO privilege at all, so such a user cannot be the approver. If the second line marked
-- ▼ below is set to 'true', and the ONLY reason the best approver candidate fails is that flag,
-- STEP 1 removes the key from that one user's raw_app_meta_data INSIDE THIS TRANSACTION and
-- re-checks them. Nothing else is touched. The final ROLLBACK (and the aborting exception
-- before it) undoes it; the report names the user under approverPasswordFlagLiftedForThisRunOnly.
-- Check afterwards that it is back:
--   select id, raw_app_meta_data ->> 'must_change_password' from auth.users where id = '<that id>';
-- Leave it 'false' unless you mean it.
--
-- ============================================================================
-- EXPECTED RESULT (needs C11, C11b, C12, C12b and the target's opening-balance journal)
-- ============================================================================
--   start          one DRAFT reconciliation, HIGH_ONLY.
--   auto_match     lines 1 (+25,000.00) and 2 (-12,000.00) CONFIRMED by R2; lines 3 (-500.00) and
--                  4 (+3,000.00) unmatched; a second run changes nothing.
--   summary        baseline holds (GL at 2026-01-31 = opening 50,000.00), difference 0.00, unmatched
--                  bank 2,500.00, only gate RCN-006.
--   exceptions     line 3 BANK_CHARGE, line 4 UNIDENTIFIED (notes). Gate RCN-006 clears; the two
--                  lines STAY in unmatched bank items (2,500.00, never netted); difference 0.00.
--   submit         as the preparer -> SUBMITTED.
--   approve        as the preparer -> refused with RCN-008 (maker-checker).
--   approve        as the approver -> APPROVED with a SHA-256 snapshot hash.
--   certificate    re-hashes the stored snapshot: verified, same hash.
--   after          lines 1-2 bank_statement_line.status = MATCHED naming exactly one document (their
--                  fixture journal, matched_journal_entry_id); lines 3-4 stay UNMATCHED with none (the
--                  exceptions are the record); the statement is RECONCILED and locked (an UPDATE is
--                  refused); no journal row created or changed.
-- Without the opening journal the run stops after the summary with gates RCN-010 and RCN-005.

begin;

-- ▼ CHOOSE THE TARGET: 'ZAPPOS' or 'AMAZON' ▼
select set_config('rtest.target', 'ZAPPOS', true);
-- ▼ OPTIONAL, TEST-ONLY, ROLLED BACK: 'true' lifts the chosen approver's must_change_password flag for this run (see above) ▼
select set_config('rtest.lift_approver_password_flag', 'false', true);

-- ============================================================================
-- STEP 0 — a transaction-local helper: why can't <user> do <privileges> in <org>? (null = they can)
-- ============================================================================
create function pg_temp.rtest_reason(p_uid uuid, p_org bigint, p_privs text[], p_app bigint, p_iface bigint)
returns text
language plpgsql
as $$
declare v_missing text[]; v_screen_roles text; v_priv text;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', p_uid::text, true);
  foreach v_priv in array p_privs loop
    if not admin.fn_has_interface_privilege_in_org(p_org, array['MFIN_ACC_BANK_RECON'], v_priv) then
      v_missing := v_missing || v_priv;
    end if;
  end loop;
  if v_missing is not null then
    select string_agg(distinct r.role_code::text, ',') into v_screen_roles
    from admin.user_role ur join admin.role r on r.role_id = ur.role_id
    where ur.auth_user_id = p_uid and ur.organization_id = p_org and ur.status = true and ur.interface_id = p_iface;
    if admin.fn_session_must_change_password() is true then
      return 'password change pending (a flagged session holds no privilege at all)';
    elsif to_regprocedure('admin.fn_is_organization_effectively_active(bigint)') is not null and not admin.fn_is_organization_effectively_active(p_org) then
      return format('org %s is not effectively active', p_org);
    elsif to_regprocedure('admin.fn_effective_organization_application(bigint,bigint)') is not null and not admin.fn_effective_organization_application(p_org, p_app) then
      return format('MFIN is not effectively provisioned to org %s', p_org);
    elsif v_screen_roles is null then
      return format('no active admin.user_role row on MFIN_ACC_BANK_RECON (interface_id %s) in org %s; role assignments are per interface', p_iface, p_org);
    end if;
    return format('assigned on MFIN_ACC_BANK_RECON as %s, but lacks %s there%s', v_screen_roles, array_to_string(v_missing, ', '),
                  case when 'APPROVE' = any (v_missing) then ' (FULL_ACCESS never includes APPROVE; CONTROLLER holds it)' else '' end);
  end if;
  if admin.fn_session_must_change_password() is true then return 'password change pending'; end if;
  if not mfin.fn_mfin_is_active_app_user() then return 'not an active app user (mfin.fn_mfin_is_active_app_user() is false)'; end if;
  if admin.fn_caller_organization_id() is distinct from p_org then
    return format('active organization is %s, not %s (admin.fn_caller_organization_id()); switch it in the app',
                  coalesce(admin.fn_caller_organization_id()::text, 'none'), p_org);
  end if;
  return null;
end $$;

-- ============================================================================
-- STEP 1 — as postgres: target, preconditions, preparer and approver.
-- ============================================================================
do $$
declare
  v_target text := upper(btrim(current_setting('rtest.target')));
  v_org bigint; v_account uuid; v_statement uuid; v_email text; v_email_uid uuid;
  v_period_end date; v_lines uuid[]; v_app bigint; v_iface bigint;
  c record; v_reason text; v_why text := ''; v_pick uuid; v_roles text; v_seen int := 0;
  v_appr uuid; v_appr_roles text; v_appr_why text := ''; v_lifted text := '';
  v_bank_ccy text; v_book_ccy text;
begin
  case v_target
    when 'ZAPPOS' then v_org := 221; v_email := 'riley.testadmin@amazon.com';
      v_account := '22100000-c8c8-4c8c-8c8c-000000000001'; v_statement := '22100000-c8c8-4c8c-8c8c-000000000002';
    when 'AMAZON' then v_org := 180; v_email := null;
      v_account := '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0001'; v_statement := '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0002';
    else raise exception 'RECON TEST FAILED: rtest.target must be ZAPPOS or AMAZON, not %.', v_target;
  end case;

  if to_regprocedure('mfin.fn_mfin_bank_recon_start(uuid, uuid, date, text)') is null then
    raise exception 'RECON TEST FAILED: C11 is not applied.';
  end if;
  if not exists (select 1 from mfin.business_error where error_code = 'RCN-010') then
    raise exception 'RECON TEST FAILED: C11b is not applied.';
  end if;
  if to_regprocedure('mfin.fn_mfin_bank_recon_approve(uuid, integer)') is null
     or (select md5(p.prosrc) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_bank_recon_summary')
        is distinct from 'f4ef478c9d98bc2a500554bb97e0f05b' then
    raise exception 'RECON TEST FAILED: C12 is not applied.';
  end if;
  if to_regprocedure('mfin.fn_mfin_bank_recon_mark_statement(uuid, uuid)') is null then
    raise exception 'RECON TEST FAILED: C12b is not applied (without it approval fails on bank_statement_line_match_ck).';
  end if;
  select bs.period_to into v_period_end from mfin.bank_statement bs where bs.id = v_statement and bs.bank_account_id = v_account and bs.organization_id = v_org;
  if v_period_end is null then raise exception 'RECON TEST FAILED: target % has no fixture statement % in org %.', v_target, v_statement, v_org; end if;
  select array_agg(l.id order by l.line_number) into v_lines from mfin.bank_statement_line l where l.statement_id = v_statement and l.line_number between 1 and 4;
  if coalesce(array_length(v_lines, 1), 0) <> 4 or (select count(*) from mfin.bank_statement_line where statement_id = v_statement) <> 4 then
    raise exception 'RECON TEST FAILED: the fixture statement does not have exactly its 4 lines.';
  end if;
  if exists (select 1 from mfin.bank_reconciliation where statement_id = v_statement and status in ('DRAFT', 'SUBMITTED', 'APPROVED')) then
    raise exception 'RECON TEST FAILED: the fixture statement already has a saved reconciliation; this test needs it unreconciled.';
  end if;
  select ba.currency_code, ab.functional_currency_code into v_bank_ccy, v_book_ccy
  from mfin.bank_account ba left join mfin.accounting_book ab on ab.legal_entity_id = ba.legal_entity_id and ab.organization_id = ba.organization_id
       and ab.book_type = 'PRIMARY' and ab.status = 'ACTIVE'
  where ba.id = v_account;
  if v_bank_ccy is distinct from v_book_ccy then
    raise exception 'RECON TEST FAILED: bank account in % but book in % (RCN-011).', v_bank_ccy, v_book_ccy;
  end if;
  if v_email is not null then
    select u.id into v_email_uid from auth.users u where lower(u.email) = lower(v_email);
    if v_email_uid is null then raise exception 'RECON TEST FAILED: no auth user with email %.', v_email; end if;
  end if;
  select application_id into v_app from admin.application where application_code = 'MFIN' and status = true;
  select interface_id into v_iface from admin.application_interface where interface_code = 'MFIN_ACC_BANK_RECON' and status = true;

  -- Preparer.
  for c in
    select u.uid, min(array_position(array['ACCOUNTANT', 'OWNER', 'MFIN_ADMIN', 'FINAD'], r.role_code::text)) as rank,
           coalesce(string_agg(distinct r.role_code::text, ','), 'no active role here') as roles
    from (select v_email_uid as uid where v_email_uid is not null
          union
          select ur.auth_user_id from admin.user_role ur where v_email_uid is null and ur.organization_id = v_org
            and ur.status = true and ur.auth_user_id is not null) u
    left join admin.user_role ur on ur.auth_user_id = u.uid and ur.organization_id = v_org and ur.status = true
    left join admin.role r on r.role_id = ur.role_id
    group by u.uid
    having v_email_uid is not null
        or min(array_position(array['ACCOUNTANT', 'OWNER', 'MFIN_ADMIN', 'FINAD'], r.role_code::text)) is not null
        or bool_or(ur.interface_id = v_iface)
    order by 2 nulls last, 1
  loop
    v_seen := v_seen + 1;
    v_reason := pg_temp.rtest_reason(c.uid, v_org, array['READ', 'CREATE', 'UPDATE'], v_app, v_iface);
    if v_reason is null then v_pick := c.uid; v_roles := c.roles; exit; end if;
    v_why := v_why || format(E'\n  - %s (%s): %s', c.uid, c.roles, v_reason);
  end loop;
  if v_pick is null then
    raise exception 'RECON TEST FAILED: no preparer for target % (org %). Candidates evaluated:%', v_target, v_org,
      coalesce(nullif(v_why, ''), ' none (no user holds ACCOUNTANT/OWNER/MFIN_ADMIN/FINAD or any role on MFIN_ACC_BANK_RECON)');
  end if;

  -- Approver: a different user of the same organization with READ + APPROVE.
  for c in
    select ur.auth_user_id as uid, min(case when r.role_code::text = 'CONTROLLER' then 0 else 1 end) as rank,
           string_agg(distinct r.role_code::text, ',') as roles
    from admin.user_role ur join admin.role r on r.role_id = ur.role_id
    where ur.organization_id = v_org and ur.status = true and ur.auth_user_id is not null and ur.auth_user_id <> v_pick
    group by ur.auth_user_id
    having bool_or(ur.interface_id = v_iface) or bool_or(r.role_code::text = 'CONTROLLER')
    order by 2, 1
  loop
    v_reason := pg_temp.rtest_reason(c.uid, v_org, array['READ', 'APPROVE'], v_app, v_iface);
    if v_reason like 'password change pending%' and current_setting('rtest.lift_approver_password_flag') = 'true' then
      -- TEST-ONLY, rolled back with this transaction: lift this one user's flag, then re-check.
      update auth.users set raw_app_meta_data = raw_app_meta_data - 'must_change_password' where id = c.uid;
      v_lifted := v_lifted || c.uid::text || ' ';
      v_reason := pg_temp.rtest_reason(c.uid, v_org, array['READ', 'APPROVE'], v_app, v_iface);
    end if;
    if v_reason is null then v_appr := c.uid; v_appr_roles := c.roles; exit; end if;
    v_appr_why := v_appr_why || format(E'\n  - %s (%s): %s', c.uid, c.roles, v_reason);
  end loop;

  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('rtest.org', v_org::text, true);
  perform set_config('rtest.account', v_account::text, true);
  perform set_config('rtest.statement', v_statement::text, true);
  perform set_config('rtest.period_end', v_period_end::text, true);
  perform set_config('rtest.lines', array_to_string(v_lines, ','), true);
  perform set_config('rtest.user', v_pick::text, true);
  perform set_config('rtest.roles', v_roles, true);
  perform set_config('rtest.approver', coalesce(v_appr::text, ''), true);
  perform set_config('rtest.approver_roles', coalesce(v_appr_roles, ''), true);
  perform set_config('rtest.lifted', btrim(v_lifted), true);
  perform set_config('rtest.approver_why', coalesce(nullif(v_appr_why, ''),
    format(E'\n  - none: no other org-%s user holds CONTROLLER or any role on MFIN_ACC_BANK_RECON', v_org)), true);
  perform set_config('rtest.opening', (exists (select 1 from mfin.journal_entry where organization_id = v_org
                                               and source_document_type = 'TEST_FIXTURE_OPENING' and status_code = 'POSTED'))::text, true);
  perform set_config('rtest.journals', (select count(*) from mfin.journal_entry)::text || '/' || (select count(*) from mfin.journal_entry_line)::text, true);
  perform set_config('rtest.report', '{}', true);
  perform set_config('rtest.recon', '', true);
  perform set_config('rtest.version', '', true);
end $$;

-- ============================================================================
-- STEP 2 — become the preparer (transaction-local).
-- ============================================================================
select set_config('request.jwt.claims', json_build_object('sub', current_setting('rtest.user'), 'role', 'authenticated', 'aud', 'authenticated')::text, true),
       set_config('request.jwt.claim.sub', current_setting('rtest.user'), true);
set local role authenticated;

-- ============================================================================
-- STEP 3 — preparer: start, auto_match x2, summary; exceptions, submit, RCN-008 refusal.
-- ============================================================================
do $$
declare
  v_lines text[] := string_to_array(current_setting('rtest.lines'), ',');
  v_opening boolean := current_setting('rtest.opening')::boolean;
  v_start jsonb; v_id uuid; v_m1 jsonb; v_m2 jsonb; v_sum jsonb; v_sum2 jsonb; v_sub jsonb;
  v_confirmed jsonb; v_unmatched text[]; v_gates text[]; v_refusal text;
begin
  if auth.uid()::text is distinct from current_setting('rtest.user') or current_user <> 'authenticated' then
    raise exception 'RECON TEST FAILED: not running as the preparer under role authenticated.';
  end if;

  v_start := mfin.fn_mfin_bank_recon_start(current_setting('rtest.account')::uuid, current_setting('rtest.statement')::uuid, current_setting('rtest.period_end')::date);
  v_id := (v_start->>'reconciliationId')::uuid;
  if v_start->>'status' <> 'DRAFT' or v_start->>'autoConfirmLevel' <> 'HIGH_ONLY' then raise exception 'RECON TEST FAILED: start returned %.', v_start; end if;

  v_m1 := mfin.fn_mfin_bank_recon_auto_match(v_id);
  select coalesce(jsonb_agg(m order by m->>'amount'), '[]'::jsonb) into v_confirmed from jsonb_array_elements(v_m1->'matches') m where m->>'status' = 'CONFIRMED';
  if jsonb_array_length(v_confirmed) <> 2
     or exists (select 1 from jsonb_array_elements(v_confirmed) m where m->>'ruleCode' <> 'R2' or m->>'confidence' <> 'HIGH')
     or (select array_agg(m->>'statementLineId' order by m->>'statementLineId') from jsonb_array_elements(v_confirmed) m)
        <> (select array_agg(x order by x) from unnest(v_lines[1:2]) x) then
    raise exception 'RECON TEST FAILED: expected lines 1 and 2 CONFIRMED by R2 HIGH; auto_match returned %.', v_m1;
  end if;
  if exists (select 1 from jsonb_array_elements(v_m1->'matches') m where m->>'statementLineId' = any (v_lines[3:4])) then
    raise exception 'RECON TEST FAILED: lines 3/4 got a match or suggestion: %.', v_m1->'matches';
  end if;
  v_m2 := mfin.fn_mfin_bank_recon_auto_match(v_id);
  if (v_m2->>'changed')::boolean then raise exception 'RECON TEST FAILED: second auto_match changed something: %.', v_m2; end if;

  v_sum := mfin.fn_mfin_bank_recon_summary(v_id);
  select array_agg(i->>'statementLineId' order by i->>'statementLineId') into v_unmatched from jsonb_array_elements(v_sum->'unmatchedBank'->'items') i;
  if v_unmatched is distinct from (select array_agg(x order by x) from unnest(v_lines[3:4]) x) or (v_sum->'unmatchedBank'->>'total')::numeric <> 2500 then
    raise exception 'RECON TEST FAILED: expected lines 3 and 4 unmatched, total 2500; summary %.', v_sum;
  end if;
  if (v_sum->>'difference')::numeric <> (v_sum->>'statementClosing')::numeric + (v_sum->'outstandingGl'->>'total')::numeric
                                        - (v_sum->'unmatchedBank'->>'total')::numeric - (v_sum->>'glBalance')::numeric then
    raise exception 'RECON TEST FAILED: difference does not follow C + U_gl - U_st - G: %.', v_sum;
  end if;
  select coalesce(array_agg(g->>'code' order by g->>'code'), '{}') into v_gates from jsonb_array_elements(v_sum->'gates') g;

  perform set_config('rtest.report', jsonb_build_object(
    'target', current_setting('rtest.target'),
    'preparer', jsonb_build_object('authUserId', current_setting('rtest.user'), 'roles', current_setting('rtest.roles')),
    'start', v_start, 'autoMatch1', v_m1 - 'matches' || jsonb_build_object('confirmed', v_confirmed),
    'autoMatch2Changed', v_m2->'changed', 'summary', v_sum, 'gates', v_gates)::text, true);
  perform set_config('rtest.recon', v_id::text, true);

  if not v_opening then
    if not (v_gates @> array['RCN-010', 'RCN-005', 'RCN-006']) then
      raise exception 'RECON TEST FAILED: without an opening journal expected gates RCN-010, RCN-005, RCN-006; summary %.', v_sum;
    end if;
    return;   -- STEP 5 reports the stop: nothing can be submitted without the opening balance
  end if;
  if (v_sum->>'difference')::numeric <> 0 or v_gates <> array['RCN-006'] or (v_sum->'baseline'->>'baselineMatches')::boolean is not true then
    raise exception 'RECON TEST FAILED: with the opening journal expected difference 0.00, baseline holding and only RCN-006; summary %.', v_sum;
  end if;

  perform mfin.fn_mfin_bank_recon_set_exception(v_id, v_lines[3]::uuid, 'BANK_CHARGE', 'TEST: bank charge on the February statement (fixture line 3)');
  perform mfin.fn_mfin_bank_recon_set_exception(v_id, v_lines[4]::uuid, 'UNIDENTIFIED', 'TEST: unidentified deposit under investigation (fixture line 4)');
  v_sum2 := mfin.fn_mfin_bank_recon_summary(v_id);
  if jsonb_array_length(v_sum2->'gates') <> 0 or not (v_sum2->>'submittable')::boolean or (v_sum2->>'difference')::numeric <> 0
     or (v_sum2->'unmatchedBank'->>'total')::numeric <> 2500 or (v_sum2->'unmatchedBank'->>'documented')::int <> 2 then
    raise exception 'RECON TEST FAILED: after two exceptions expected no gate, submittable, difference 0.00 and both lines still in unmatched bank (2500, documented 2); summary %.', v_sum2;
  end if;

  v_sub := mfin.fn_mfin_bank_recon_submit(v_id);
  if v_sub->>'status' <> 'SUBMITTED' then raise exception 'RECON TEST FAILED: submit returned %.', v_sub; end if;

  begin
    perform mfin.fn_mfin_bank_recon_approve(v_id, (v_sub->>'version')::int);
    raise exception 'RECON TEST FAILED: the preparer was allowed to approve their own reconciliation.';
  exception when others then
    if sqlerrm not like 'RCN-008%' then raise exception 'RECON TEST FAILED: the preparer''s approval was refused for the wrong reason: %', sqlerrm; end if;
    v_refusal := sqlerrm;
  end;

  perform set_config('rtest.version', v_sub->>'version', true);
  perform set_config('rtest.report', (current_setting('rtest.report')::jsonb || jsonb_build_object(
    'summaryAfterExceptions', jsonb_build_object('gates', v_sum2->'gates', 'submittable', v_sum2->'submittable', 'difference', v_sum2->'difference',
                                                 'unmatchedBank', v_sum2->'unmatchedBank'),
    'submit', v_sub, 'preparerApproveRefused', v_refusal))::text, true);
end $$;

-- ============================================================================
-- STEP 4 — approver (if there is one): approve, certificate.
-- ============================================================================
do $$
declare v_id uuid; v_ap jsonb; v_cert jsonb; v_rep jsonb; v_row jsonb;
begin
  if current_setting('rtest.approver') = '' or current_setting('rtest.version') = '' then return; end if;
  perform set_config('request.jwt.claims', json_build_object('sub', current_setting('rtest.approver'), 'role', 'authenticated', 'aud', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', current_setting('rtest.approver'), true);
  v_id := current_setting('rtest.recon')::uuid;
  v_ap := mfin.fn_mfin_bank_recon_approve(v_id, current_setting('rtest.version')::int);
  if v_ap->>'status' <> 'APPROVED' or coalesce(v_ap->>'snapshotSha256', '') !~ '^[0-9a-f]{64}$' then
    raise exception 'RECON TEST FAILED: approve returned %.', v_ap;
  end if;
  v_cert := mfin.fn_mfin_bank_recon_certificate(v_id);
  if not (v_cert->>'verified')::boolean or v_cert->>'snapshotSha256' <> v_ap->>'snapshotSha256' or v_cert->>'recomputedSha256' <> v_ap->>'snapshotSha256' then
    raise exception 'RECON TEST FAILED: certificate did not verify: %.', v_cert - 'snapshot';
  end if;
  -- C13 (if applied): the reconciliation report lists it as APPROVED with the same, still-verifying hash.
  if to_regprocedure('mfin.fn_mfin_bank_recon_report(jsonb)') is not null then
    v_rep := mfin.fn_mfin_bank_recon_report('{}'::jsonb);
    select r into v_row from jsonb_array_elements(v_rep->'rows') r where r->>'key' = v_id::text;
    if v_row is null or v_row->'cells'->>'status' <> 'APPROVED' or v_row->'cells'->>'certificateSha256' <> v_ap->>'snapshotSha256'
       or v_row->'cells'->>'certificateVerifies' <> 'Yes' then
      raise exception 'RECON TEST FAILED: the reconciliation report does not show this approval: %.', v_row;
    end if;
  end if;
  perform set_config('rtest.report', (current_setting('rtest.report')::jsonb || jsonb_build_object(
    'reconciliationReportRow', v_row,
    'approver', jsonb_build_object('authUserId', current_setting('rtest.approver'), 'roles', current_setting('rtest.approver_roles')),
    'approverPasswordFlagLiftedForThisRunOnly', nullif(current_setting('rtest.lifted'), ''),
    'approve', v_ap, 'certificate', v_cert - 'snapshot',
    'snapshotSections', (select jsonb_object_agg(k, case jsonb_typeof(v_cert->'snapshot'->k) when 'array' then to_jsonb(jsonb_array_length(v_cert->'snapshot'->k)) else to_jsonb(jsonb_typeof(v_cert->'snapshot'->k)) end)
                         from jsonb_object_keys(v_cert->'snapshot') k)))::text, true);
  perform set_config('rtest.approved', 'true', true);
end $$;

-- ============================================================================
-- STEP 5 — back to postgres: line status, statement lock, journals; report; roll back.
-- ============================================================================
reset role;
do $$
declare
  v_lines text[] := string_to_array(current_setting('rtest.lines'), ',');
  v_status text[]; v_lock text; v_docs text; v_stmt_status text;
begin
  if (select count(*) from mfin.journal_entry)::text || '/' || (select count(*) from mfin.journal_entry_line)::text <> current_setting('rtest.journals') then
    raise exception 'RECON TEST FAILED: journal rows changed during the test.';
  end if;
  if not current_setting('rtest.opening')::boolean then
    raise exception 'RECON TEST STOPPED BEFORE SUBMIT (rolled back, nothing saved): the target has no opening-balance journal, so gates RCN-010 and RCN-005 block submit as designed. Apply the target''s opening fixture and run again. REPORT: %',
      jsonb_pretty(current_setting('rtest.report')::jsonb);
  end if;
  if coalesce(current_setting('rtest.approved', true), '') <> 'true' then
    raise exception 'RECON TEST STOPPED BEFORE APPROVAL (rolled back, nothing saved): everything up to submit passed and the preparer''s own approval was refused with RCN-008, but no second org-% user can approve. Assign a role with APPROVE (e.g. CONTROLLER) on Bank Reconciliation to another user. Approver candidates evaluated:% REPORT: %',
      current_setting('rtest.org'), current_setting('rtest.approver_why'), jsonb_pretty(current_setting('rtest.report')::jsonb);
  end if;

  select array_agg(l.status order by l.line_number) into v_status from mfin.bank_statement_line l where l.id = any (v_lines::uuid[]);
  if v_status[1] <> 'MATCHED' or v_status[2] <> 'MATCHED' or v_status[3] = 'MATCHED' or v_status[4] = 'MATCHED' then
    raise exception 'RECON TEST FAILED: expected lines 1-2 MATCHED and 3-4 not; found %.', v_status;
  end if;
  select string_agg(format('line %s: %s', l.line_number, l.problem), '; ') into v_docs
  from (select bsl.line_number,
               case when bsl.line_number <= 2 and (num_nonnulls(bsl.matched_payment_id, bsl.matched_receipt_id, bsl.matched_journal_entry_id) <> 1
                                                   or bsl.matched_journal_entry_id is distinct from (select v.journal_entry_id from mfin.v_bank_gl_line v
                                                        join mfin.bank_reconciliation_match m on m.gl_line_id = v.journal_entry_line_id
                                                        where m.statement_line_id = bsl.id and m.status = 'CONFIRMED' limit 1))
                      then 'should name exactly its fixture journal'
                    when bsl.line_number > 2 and num_nonnulls(bsl.matched_payment_id, bsl.matched_receipt_id, bsl.matched_journal_entry_id) <> 0
                      then 'should name no document' end as problem
        from mfin.bank_statement_line bsl where bsl.id = any (v_lines::uuid[])) l
  where l.problem is not null;
  if v_docs is not null then raise exception 'RECON TEST FAILED: matched_* columns wrong: %.', v_docs; end if;
  select status into v_stmt_status from mfin.bank_statement where id = current_setting('rtest.statement')::uuid;
  if v_stmt_status <> 'RECONCILED' then
    raise exception 'RECON TEST FAILED: expected the statement RECONCILED (every line matched or documented), found %.', v_stmt_status;
  end if;
  begin
    update mfin.bank_statement set status = status where id = current_setting('rtest.statement')::uuid;
    raise exception 'RECON TEST FAILED: the approved statement could still be updated.';
  exception when others then
    if sqlerrm like 'RECON TEST FAILED%' then raise; end if;
    v_lock := sqlerrm;
  end;

  raise exception 'RECON TEST PASSED (rolled back, nothing saved). REPORT: %', jsonb_pretty(current_setting('rtest.report')::jsonb || jsonb_build_object(
    'lineStatusAfterApproval', v_status, 'statementStatusAfterApproval', v_stmt_status, 'statementUpdateAfterApproval', v_lock));
end $$;

rollback;
