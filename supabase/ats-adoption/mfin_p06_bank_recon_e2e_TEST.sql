-- P06 — Bank reconciliation end-to-end and role validation (MFIN-004, MFIN-005). ROLLED-BACK TEST.
-- Paste the whole file into the Supabase SQL Editor and run it once. NOTHING IS SAVED.
--
-- ============================================================================
-- WHAT YOU WILL SEE, AND WHY IT IS AN "ERROR"
-- ============================================================================
-- The SQL Editor shows only the last statement's result and the last statement must be ROLLBACK, so the
-- result arrives as an exception (which also guarantees the rollback):
--   ERROR: PASSED: P06 bank reconciliation end-to-end (rolled back, nothing saved). REPORT: {...}
--   ERROR: FAILED: <check n — what was expected, and what was found>
-- A PASSED report lists any check it could NOT run under "notRun", with the reason (for example: no
-- AUDITOR-only user exists in org 221). Not run is not passed — read that list.
--
-- ============================================================================
-- WHAT IT BUILDS (fresh rows, gen_random_uuid(); all rolled back)
-- ============================================================================
-- In org 221 Zappos (Test), next to C8z's fixture and WITHOUT touching it or the one saved DRAFT
-- reconciliation already there:
--   - a fresh GL bank account: a copy of C8z's account 1010 row (reconciliation_required, not control)
--     with a new id and a new account_code, so no existing posting reaches this test's pools;
--   - a fresh company bank account on it: a copy of C8z's bank account row, new id / code / fingerprint;
--   - two journals as postgres through the live mfin.fn_mfin_write_journal (as C8z did), 1010-copy vs 3900:
--       J-A  +25,000.00 on day D+1      (bank line 1, same date        -> rule R2, HIGH, auto-CONFIRMED)
--       J-B  -12,000.00 on day D+6      (bank line 2 is dated D+5      -> rule R3, MEDIUM, SUGGESTED only)
--   - a statement of 4 lines, opening 0.00, closing 15,500.00, imported BY RILEY through the live
--     mfin.fn_mfin_import_bank_statement (dry run, then real, then the same file again):
--       1  D+1   +25,000.00     2  D+5  -12,000.00     3  D+8  -500.00 (bank charge)     4  D+12  +3,000.00
--   D = the start of an OPEN accounting period of the Zappos legal entity + 3 days.
--
-- ============================================================================
-- THE USERS (real accounts; each is checked with the same oracle the functions use)
-- ============================================================================
--   preparer  riley.testadmin@amazon.com   READ + CREATE + UPDATE on MFIN_ACC_BANK_RECON (MFIN_ADMIN)
--   approver  priya.sharma@amazon.com      READ + APPROVE on MFIN_ACC_BANK_RECON (CONTROLLER)
--   auditor   the first org-221 user whose ONLY role on MFIN_ACC_BANK_RECON is AUDITOR (if any)
--   no role   the first auth user whose active organization is 221, who holds NO active role in 221 and is NOT a
--             platform administrator; if there is none, a random uuid (an unknown session) is used and the
--             report says so
--   ⚠️ P06b: platform administrators (admin.fn_user_holds_admin_role) are excluded from the auditor, no-role and
--     outsider picks — they hold every privilege in every provisioned organization without a user_role row.
--     The report lists them, with READ / APPROVE on Bank Reconciliation in org 221, under "platformAdmin"
--     (informational only; it never fails the test).
--   outsider  the first user, active in ANOTHER organization, who holds READ on MFIN_ACC_BANK_RECON there
-- Both Riley and Priya must have org 221 as their ACTIVE organization (admin.user_context) and no
-- password change pending; otherwise the test stops in STEP 1 and says which rule failed.
-- It never edits a user, a role assignment or a grant.
--
-- ============================================================================
-- THE TEN CHECKS
-- ============================================================================
--   1  The same statement imported twice is refused, or creates no line: still 1 statement, 4 lines.
--   2  auto_match: line 1 CONFIRMED (HIGH), line 2 SUGGESTED (MEDIUM). The suggestion is not a match:
--      line 2 stays UNMATCHED, stays in the summary's unmatched bank items, and RCN-006 counts it,
--      until fn_mfin_bank_recon_confirm_suggestion confirms it.
--   3  A confirmed statement line cannot be matched again, and a confirmed GL line cannot be matched
--      again (RCN-009); the two partial unique indexes behind it exist.
--   4  Reconciling creates no receipt, payment, journal or journal line (counts before / after).
--   5  Submit is refused while lines are unexplained (RCN-006), and while the difference is not 0.00
--      (a journal dated before the period on the bank GL account, inside a savepoint that is undone).
--   6  The preparer cannot approve their own reconciliation (RCN-008).
--   7  The CONTROLLER approves. An AUDITOR-only user can read but cannot start, match or approve; a user
--      with no MFIN role can do none of it.
--   8  After APPROVED: a statement line cannot be updated or deleted, a match cannot be undone (unmatch
--      refused, a direct UPDATE of the match refused).
--   9  A user of another organization gets exactly the "does not exist in this organization" message
--      that a random reconciliation id gets — for read and for approve.
--  10  On the approved certificate: adjusted bank balance (statement closing + outstanding GL) equals
--      adjusted book balance (GL balance + unmatched bank lines), and the difference is 0.00.
--
-- ============================================================================
-- FUNCTION BODIES (P06 rule: call, never redefine)
-- ============================================================================
--   In the repository: fn_mfin_bank_recon_start / summary (C11, C11b, C12), auto_match, match, unmatch,
--   confirm_suggestion, set_exception (C12, C12b), submit, reject, certificate (C12), approve (C12b),
--   matches (B1), report (C13).
--   NOT in the repository: mfin.fn_mfin_import_bank_statement. It is only CALLED, with the parameters
--   src/features/mfin/services/bank-statement-import.service.ts sends (p_file_name, p_bank_account_code,
--   p_rows, p_dry_run, p_opening_balance, p_closing_balance), and the test asserts outcomes only.

begin;

-- ▼ HOW THE STATEMENT IS CREATED. Production: 'FUNCTION' (the live import). 'DIRECT' exists only for the
--   PGlite harness, which has no import body; it inserts the same rows as postgres and does NOT run check 1. ▼
select set_config('p06.statement_source', 'FUNCTION', true);

-- ============================================================================
-- STEP 0 — transaction-local helper: why can't <user> do <privileges> in <org>? (null = they can)
-- ============================================================================
create or replace function pg_temp.p06_reason(p_uid uuid, p_org bigint, p_privs text[])
returns text
language plpgsql
as $$
declare v_missing text[]; v_priv text;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', p_uid::text, true);
  if admin.fn_session_must_change_password() is true then
    return 'password change pending (a flagged session holds no privilege at all)';
  end if;
  if admin.fn_caller_organization_id() is distinct from p_org then
    return format('active organization is %s, not %s; switch it in the app', coalesce(admin.fn_caller_organization_id()::text, 'none'), p_org);
  end if;
  foreach v_priv in array p_privs loop
    if not admin.fn_has_interface_privilege_in_org(p_org, array['MFIN_ACC_BANK_RECON'], v_priv) then
      v_missing := v_missing || v_priv;
    end if;
  end loop;
  if v_missing is not null then
    return format('lacks %s on MFIN_ACC_BANK_RECON in org %s%s', array_to_string(v_missing, ', '), p_org,
                  case when 'APPROVE' = any (v_missing) then ' (FULL_ACCESS never includes APPROVE; CONTROLLER holds it)' else '' end);
  end if;
  return null;
end $$;

-- ============================================================================
-- STEP 1 — as postgres: preconditions, users, fresh accounts, the two journals, counts.
-- ============================================================================
do $$
declare
  v_org bigint := 221;
  v_fixture_ba uuid := '22100000-c8c8-4c8c-8c8c-000000000001';
  v_ba_old mfin.bank_account; v_gl_old uuid; v_chart uuid; v_entity uuid; v_book uuid; v_book_ccy text; v_3900 uuid;
  v_riley uuid; v_priya uuid; v_auditor uuid; v_norole uuid; v_norole_kind text; v_outsider uuid; v_outsider_org bigint;
  v_why text; v_period record; v_d date; v_platform jsonb := '[]'::jsonb;
  v_gl uuid := gen_random_uuid(); v_ba uuid := gen_random_uuid(); v_tag text := upper(substr(md5(random()::text), 1, 6));
  v_ja uuid; v_jb uuid; v_ja_line uuid; v_jb_line uuid; c record;
  v_missing text;
begin
  -- Code that must be live.
  select string_agg(f, ', ') into v_missing from unnest(array[
    'mfin.fn_mfin_bank_recon_start(uuid,uuid,date,text)', 'mfin.fn_mfin_bank_recon_auto_match(uuid)',
    'mfin.fn_mfin_bank_recon_summary(uuid)', 'mfin.fn_mfin_bank_recon_match(uuid,uuid,uuid,uuid)',
    'mfin.fn_mfin_bank_recon_unmatch(uuid,uuid)', 'mfin.fn_mfin_bank_recon_confirm_suggestion(uuid,uuid)',
    'mfin.fn_mfin_bank_recon_set_exception(uuid,uuid,text,text,uuid)', 'mfin.fn_mfin_bank_recon_submit(uuid,integer)',
    'mfin.fn_mfin_bank_recon_approve(uuid,integer)', 'mfin.fn_mfin_bank_recon_certificate(uuid)',
    'mfin.fn_mfin_bank_recon_mark_statement(uuid,uuid)',
    'mfin.fn_mfin_write_journal(bigint,uuid,date,text,text,text,text,jsonb,uuid,boolean)',
    'mfin.fn_mfin_next_journal_number(bigint,text,date)']) f
  where to_regprocedure(f) is null;
  if v_missing is not null then raise exception 'FAILED: precondition — not live: %.', v_missing; end if;
  if current_setting('p06.statement_source') = 'FUNCTION' and not exists (
       select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'mfin' and p.proname = 'fn_mfin_import_bank_statement' and 'p_rows' = any (p.proargnames)) then
    raise exception 'FAILED: precondition — mfin.fn_mfin_import_bank_statement(p_file_name, p_bank_account_code, p_rows, p_dry_run, p_opening_balance, p_closing_balance) is not live.';
  end if;
  select string_agg(i, ', ') into v_missing from unnest(array['uq_mfin_recon_match_statement_line_confirmed', 'uq_mfin_recon_match_gl_line_confirmed']) i
  where not exists (select 1 from pg_indexes x where x.schemaname = 'mfin' and x.indexname = i and x.indexdef ilike 'CREATE UNIQUE INDEX%');
  if v_missing is not null then raise exception 'FAILED: check 3 — the one-confirmed-match unique index(es) are missing: %.', v_missing; end if;

  -- The Zappos fixture this test copies (C8z) and the book it reconciles against.
  select * into v_ba_old from mfin.bank_account where id = v_fixture_ba and organization_id = v_org;
  if v_ba_old.id is null then raise exception 'FAILED: precondition — C8z''s bank account 22100000-…0001 is not in org 221.'; end if;
  v_gl_old := v_ba_old.gl_account_id; v_entity := v_ba_old.legal_entity_id;
  select chart_of_accounts_id into v_chart from mfin.account where id = v_gl_old;
  select a.id into v_3900 from mfin.account a where a.chart_of_accounts_id = v_chart and btrim(a.account_code) = '3900';
  if v_3900 is null then raise exception 'FAILED: precondition — no account 3900 in the Zappos chart (C8z-02 creates it).'; end if;
  select ab.id, ab.functional_currency_code into v_book, v_book_ccy from mfin.accounting_book ab
  where ab.organization_id = v_org and ab.legal_entity_id = v_entity and ab.book_type = 'PRIMARY' and ab.status = 'ACTIVE';
  if v_book_ccy is distinct from v_ba_old.currency_code then
    raise exception 'FAILED: precondition — bank account in % but book in % (RCN-011).', v_ba_old.currency_code, v_book_ccy;
  end if;
  select ap.start_date, ap.end_date into v_period from mfin.accounting_period ap
  join mfin.fiscal_year fy on fy.id = ap.fiscal_year_id join mfin.fiscal_calendar fc on fc.id = fy.fiscal_calendar_id
  where fc.legal_entity_id = v_entity and ap.status_code = 'OPEN' and ap.end_date - ap.start_date >= 20
  order by ap.start_date limit 1;
  if v_period.start_date is null then raise exception 'FAILED: precondition — the Zappos legal entity has no OPEN accounting period of 3+ weeks.'; end if;
  v_d := v_period.start_date + 3;

  -- Users.
  select id into v_riley from auth.users where lower(email) = 'riley.testadmin@amazon.com';
  select id into v_priya from auth.users where lower(email) = 'priya.sharma@amazon.com';
  if v_riley is null or v_priya is null then raise exception 'FAILED: precondition — auth user riley.testadmin@ / priya.sharma@amazon.com not found.'; end if;
  v_why := pg_temp.p06_reason(v_riley, v_org, array['READ', 'CREATE', 'UPDATE']);
  if v_why is not null then raise exception 'FAILED: precondition — Riley cannot prepare: %.', v_why; end if;
  v_why := pg_temp.p06_reason(v_priya, v_org, array['READ', 'APPROVE']);
  if v_why is not null then raise exception 'FAILED: precondition — Priya cannot approve: %.', v_why; end if;

  for c in
    select ur.auth_user_id uid from admin.user_role ur
    join admin.application_interface ai on ai.interface_id = ur.interface_id and ai.interface_code = 'MFIN_ACC_BANK_RECON'
    join admin.role r on r.role_id = ur.role_id
    where ur.organization_id = v_org and ur.status = true and ur.auth_user_id not in (v_riley, v_priya)
      -- P06b: a platform administrator holds every privilege without any user_role row, so is never "auditor-only".
      and not admin.fn_user_holds_admin_role(ur.auth_user_id)
    group by ur.auth_user_id having bool_and(r.role_code::text = 'AUDITOR') order by 1
  loop
    if pg_temp.p06_reason(c.uid, v_org, array['READ']) is null then v_auditor := c.uid; exit; end if;
  end loop;
  select uc.auth_user_id into v_norole from admin.user_context uc join auth.users u on u.id = uc.auth_user_id
  where uc.active_organization_id = v_org
    and not exists (select 1 from admin.user_role ur where ur.auth_user_id = uc.auth_user_id and ur.organization_id = v_org and ur.status = true)
    -- P06b (live finding): admin@druthion.com was picked here. admin.fn_effective_interface_privileges grants a
    -- platform administrator CREATE/READ/UPDATE/DELETE/APPROVE on every interface of every provisioned
    -- organization with no user_role row, so "no role" must also mean "not a platform administrator".
    and not admin.fn_user_holds_admin_role(uc.auth_user_id)
  order by 1 limit 1;
  v_norole_kind := case when v_norole is null then 'random uuid (no org-221 member without a role exists)' else 'real org-221 member with no role' end;
  v_norole := coalesce(v_norole, gen_random_uuid());
  for c in
    select distinct ur.auth_user_id uid, ur.organization_id org from admin.user_role ur
    join admin.application_interface ai on ai.interface_id = ur.interface_id and ai.interface_code = 'MFIN_ACC_BANK_RECON'
    join admin.user_context uc on uc.auth_user_id = ur.auth_user_id and uc.active_organization_id = ur.organization_id
    where ur.organization_id <> v_org and ur.status = true
      and not admin.fn_user_holds_admin_role(ur.auth_user_id)   -- P06b: a platform administrator is in every org
    order by 1, 2
  loop
    if pg_temp.p06_reason(c.uid, c.org, array['READ']) is null then v_outsider := c.uid; v_outsider_org := c.org; exit; end if;
  end loop;
  -- P06b — INFORMATIONAL, NEVER FAILS: what every platform administrator can do on Bank Reconciliation in
  -- org 221. They hold it through admin.fn_effective_interface_privileges, with no user_role row — including
  -- APPROVE, which no MFIN role combines with preparing. Whether that is intended is an open decision.
  for c in select u.id uid, u.email from auth.users u where admin.fn_user_holds_admin_role(u.id) order by u.email, u.id loop
    perform set_config('request.jwt.claims', json_build_object('sub', c.uid, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
    perform set_config('request.jwt.claim.sub', c.uid::text, true);
    v_platform := v_platform || jsonb_build_object('authUserId', c.uid, 'email', c.email,
      'read', admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_ACC_BANK_RECON'], 'READ'),
      'approve', admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_ACC_BANK_RECON'], 'APPROVE'));
  end loop;

  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.jwt.claim.sub', '', true);

  -- Fresh GL bank account and company bank account: copies of C8z's, every unique column renewed.
  insert into mfin.account
  select (jsonb_populate_record(null::mfin.account, to_jsonb(a) || jsonb_build_object(
            'id', v_gl, 'account_code', 'P06-' || v_tag, 'account_name', 'P06 TEST bank GL ' || v_tag,
            'created_at', now(), 'updated_at', now()))).*
  from mfin.account a where a.id = v_gl_old;
  insert into mfin.bank_account
  select (jsonb_populate_record(null::mfin.bank_account, to_jsonb(b) || jsonb_build_object(
            'id', v_ba, 'account_code', 'P06-BANK-' || v_tag, 'gl_account_id', v_gl, 'is_default', false,
            'number_fingerprint', 'P06-TEST-' || v_tag || '-' || md5(random()::text),
            'account_holder_name', 'P06 TEST (rolled back)'))).*
  from mfin.bank_account b where b.id = v_fixture_ba;

  -- The GL side, through the live writer (as C8z did).
  v_ja := mfin.fn_mfin_write_journal(v_org, v_book, v_d + 1, mfin.fn_mfin_next_journal_number(v_org, 'TST', v_d + 1), 'GL', 'TEST_FIXTURE',
    'P06 TEST journal A (rolled back)', jsonb_build_array(
      jsonb_build_object('a', v_gl, 'd', 'P06 inflow', 'dr', 25000.00, 'cr', 0, 'c', null, 'v', null, 'p', null),
      jsonb_build_object('a', v_3900, 'd', 'P06 inflow', 'dr', 0, 'cr', 25000.00, 'c', null, 'v', null, 'p', null)), v_riley, false);
  v_jb := mfin.fn_mfin_write_journal(v_org, v_book, v_d + 6, mfin.fn_mfin_next_journal_number(v_org, 'TST', v_d + 6), 'GL', 'TEST_FIXTURE',
    'P06 TEST journal B (rolled back)', jsonb_build_array(
      jsonb_build_object('a', v_3900, 'd', 'P06 outflow', 'dr', 12000.00, 'cr', 0, 'c', null, 'v', null, 'p', null),
      jsonb_build_object('a', v_gl, 'd', 'P06 outflow', 'dr', 0, 'cr', 12000.00, 'c', null, 'v', null, 'p', null)), v_riley, false);
  select id into v_ja_line from mfin.journal_entry_line where journal_entry_id = v_ja and account_id = v_gl;
  select id into v_jb_line from mfin.journal_entry_line where journal_entry_id = v_jb and account_id = v_gl;
  if v_ja_line is null or v_jb_line is null then raise exception 'FAILED: precondition — the two P06 journals did not post to the fresh bank GL account.'; end if;

  if current_setting('p06.statement_source') = 'DIRECT' then
    -- HARNESS ONLY: the same statement C8z's way (the harness has no import body).
    perform set_config('p06.statement', gen_random_uuid()::text, true);
    insert into mfin.bank_statement (id, organization_id, legal_entity_id, bank_account_id, period_from, period_to, opening_balance,
                                     closing_balance, source_file_name, line_count, status, imported_by, imported_at, created_by, updated_by)
    values (current_setting('p06.statement')::uuid, v_org, v_entity, v_ba, v_d + 1, v_d + 12, 0, 15500.00, 'P06 TEST (direct)', 4, 'IMPORTED',
            v_riley, now(), v_riley, v_riley);
    insert into mfin.bank_statement_line (id, organization_id, statement_id, bank_account_id, line_number, posting_date, description, reference,
                                          amount, direction, running_balance, status, created_by, updated_by, duplicate_hash)
    select gen_random_uuid(), v_org, current_setting('p06.statement')::uuid, v_ba, n, d, ds, rf, amt, case when amt > 0 then 'IN' else 'OUT' end, bal,
           'UNMATCHED', v_riley, v_riley, md5(v_ba::text || '|' || d::text || '|' || round(amt, 2)::text || '|' || lower(rf) || '|' || lower(ds) || '|1')
    from (values (1, v_d + 1, 'P06 deposit', 'P06DEP1', 25000.00, 25000.00), (2, v_d + 5, 'P06 transfer out', 'P06OUT2', -12000.00, 13000.00),
                 (3, v_d + 8, 'P06 bank charge', 'P06CHG3', -500.00, 12500.00), (4, v_d + 12, 'P06 unidentified deposit', 'P06UNK4', 3000.00, 15500.00)) x(n, d, ds, rf, amt, bal);
  end if;

  perform set_config('p06.org', v_org::text, true);
  perform set_config('p06.ba', v_ba::text, true);
  perform set_config('p06.ba_code', 'P06-BANK-' || v_tag, true);
  perform set_config('p06.gl', v_gl::text, true);
  perform set_config('p06.book', v_book::text, true);
  perform set_config('p06.equity', v_3900::text, true);
  perform set_config('p06.d', v_d::text, true);
  perform set_config('p06.ja_line', v_ja_line::text, true);
  perform set_config('p06.jb_line', v_jb_line::text, true);
  perform set_config('p06.riley', v_riley::text, true);
  perform set_config('p06.priya', v_priya::text, true);
  perform set_config('p06.auditor', coalesce(v_auditor::text, ''), true);
  perform set_config('p06.norole', v_norole::text, true);
  perform set_config('p06.norole_kind', v_norole_kind, true);
  perform set_config('p06.outsider', coalesce(v_outsider::text, ''), true);
  perform set_config('p06.outsider_org', coalesce(v_outsider_org::text, ''), true);
  -- Check 4's baseline: taken AFTER this test's own two journals.
  perform set_config('p06.counts', jsonb_build_object(
    'receipt', (select count(*) from mfin.receipt), 'payment', (select count(*) from mfin.payment),
    'journal_entry', (select count(*) from mfin.journal_entry), 'journal_entry_line', (select count(*) from mfin.journal_entry_line))::text, true);
  perform set_config('p06.report', jsonb_build_object(
    'users', jsonb_build_object('preparer', v_riley, 'approver', v_priya, 'auditor', v_auditor, 'noRole', v_norole, 'noRoleKind', v_norole_kind,
                                'outsider', v_outsider, 'outsiderOrg', v_outsider_org),
    'fixture', jsonb_build_object('bankAccount', v_ba, 'glAccount', v_gl, 'periodDayD', v_d, 'statementSource', current_setting('p06.statement_source')),
    'notRun', '[]'::jsonb,
    'platformAdmin', jsonb_build_object(
      'note', 'INFORMATIONAL, not a check: platform administrators hold these on MFIN_ACC_BANK_RECON in org 221 without any role assignment (admin.fn_effective_interface_privileges). Open decision — not a pass or a fail.',
      'users', v_platform))::text, true);
end $$;

-- From here on, every call runs under the API role, as the user whose claims are set.
-- ⚠️ ROLE DISCIPLINE: every reconciliation / import FUNCTION runs as the user (role authenticated, their
--    claims); every direct TABLE read runs as postgres in its own step. A direct read as authenticated would
--    test the statement screens' RLS grants instead of the reconciliation, and fail for a reason that is
--    not this test's subject.
create or replace function pg_temp.p06_as(p_uid text) returns void language sql as $f$
  select set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated', 'aud', 'authenticated')::text, true),
         set_config('request.jwt.claim.sub', p_uid, true);
$f$;

-- ============================================================================
-- STEP 2a — Riley: CHECK 1, the import (dry run, real, the same file again).
-- ============================================================================
select pg_temp.p06_as(current_setting('p06.riley'));
set local role authenticated;
do $$
declare
  v_rows jsonb; v_file text := 'P06-TEST-' || current_setting('p06.ba_code') || '.csv'; d date := current_setting('p06.d')::date;
  v_dry jsonb; v_real jsonb; v_again jsonb; v_again_msg text;
begin
  if auth.uid()::text is distinct from current_setting('p06.riley') or current_user <> 'authenticated' then
    raise exception 'FAILED: not running as Riley under role authenticated.';
  end if;
  if current_setting('p06.statement_source') <> 'FUNCTION' then return; end if;
  v_rows := jsonb_build_array(
    jsonb_build_object('date', d + 1, 'description', 'P06 deposit', 'reference', 'P06DEP1', 'moneyIn', 25000.00, 'balance', 25000.00),
    jsonb_build_object('date', d + 5, 'description', 'P06 transfer out', 'reference', 'P06OUT2', 'moneyOut', 12000.00, 'balance', 13000.00),
    jsonb_build_object('date', d + 8, 'description', 'P06 bank charge', 'reference', 'P06CHG3', 'moneyOut', 500.00, 'balance', 12500.00),
    jsonb_build_object('date', d + 12, 'description', 'P06 unidentified deposit', 'reference', 'P06UNK4', 'moneyIn', 3000.00, 'balance', 15500.00));
  begin
    v_dry := mfin.fn_mfin_import_bank_statement(p_file_name => v_file, p_bank_account_code => current_setting('p06.ba_code'),
               p_rows => v_rows, p_dry_run => true, p_opening_balance => 0, p_closing_balance => 15500.00);
    v_real := mfin.fn_mfin_import_bank_statement(p_file_name => v_file, p_bank_account_code => current_setting('p06.ba_code'),
                p_rows => v_rows, p_dry_run => false, p_opening_balance => 0, p_closing_balance => 15500.00);
  exception when others then
    raise exception 'FAILED: check 1 — Riley''s import was refused: % %', sqlstate, sqlerrm;
  end;
  begin
    v_again := mfin.fn_mfin_import_bank_statement(p_file_name => v_file, p_bank_account_code => current_setting('p06.ba_code'),
                 p_rows => v_rows, p_dry_run => false, p_opening_balance => 0, p_closing_balance => 15500.00);
  exception when others then v_again_msg := sqlstate || ' ' || sqlerrm;
  end;
  perform set_config('p06.statement', coalesce(nullif(v_real->>'statementId', ''), ''), true);
  perform set_config('p06.import', jsonb_build_object('dryRun', v_dry - 'rows', 'imported', v_real - 'rows',
    'secondImport', coalesce(to_jsonb(v_again_msg), v_again - 'rows'))::text, true);
end $$;

-- ============================================================================
-- STEP 2b — postgres: CHECK 1 verified on the tables; the statement's lines.
-- ============================================================================
reset role;
do $$
declare v_ba uuid := current_setting('p06.ba')::uuid; v_n int; v_s int; v_l uuid[]; v_to date; v_rep jsonb := current_setting('p06.report')::jsonb;
begin
  if current_setting('p06.statement_source') = 'FUNCTION' then
    if current_setting('p06.statement') = '' then
      raise exception 'FAILED: check 1 — the import returned no statementId: %.', current_setting('p06.import');
    end if;
    select count(*) into v_n from mfin.bank_statement_line where bank_account_id = v_ba;
    select count(*) into v_s from mfin.bank_statement where bank_account_id = v_ba;
    if v_n <> 4 or v_s <> 1 then
      raise exception 'FAILED: check 1 — after a dry run, an import and the same file again the account has % statements / % lines (expected 1 / 4). Calls: %',
        v_s, v_n, current_setting('p06.import');
    end if;
    if (select count(distinct duplicate_hash) from mfin.bank_statement_line where bank_account_id = v_ba) <> 4 then
      raise exception 'FAILED: check 1 — duplicate_hash is not unique across the 4 lines.';
    end if;
    v_rep := v_rep || jsonb_build_object('check1', current_setting('p06.import')::jsonb || jsonb_build_object('statementsOnAccount', v_s, 'linesOnAccount', v_n));
  else
    v_rep := jsonb_set(v_rep, '{notRun}', (v_rep->'notRun') || to_jsonb('check 1: statement_source=DIRECT (harness without the import body)'::text));
  end if;
  select array_agg(l.id order by l.line_number), max(bs.period_to) into v_l, v_to
  from mfin.bank_statement_line l join mfin.bank_statement bs on bs.id = l.statement_id
  where l.statement_id = current_setting('p06.statement')::uuid;
  if coalesce(array_length(v_l, 1), 0) <> 4 then raise exception 'FAILED: the statement has % lines, not 4.', coalesce(array_length(v_l, 1), 0); end if;
  perform set_config('p06.lines', array_to_string(v_l, ','), true);
  perform set_config('p06.period_to', v_to::text, true);
  perform set_config('p06.report', v_rep::text, true);
end $$;

-- ============================================================================
-- STEP 2c — Riley: start, auto-match (CHECK 2, the function's answer).
-- ============================================================================
select pg_temp.p06_as(current_setting('p06.riley'));
set local role authenticated;
do $$
declare v_l text[] := string_to_array(current_setting('p06.lines'), ','); v_start jsonb; v_id uuid; v_am jsonb; v_m1 jsonb; v_m2 jsonb; v_sum jsonb;
begin
  v_start := mfin.fn_mfin_bank_recon_start(current_setting('p06.ba')::uuid, current_setting('p06.statement')::uuid, current_setting('p06.period_to')::date);
  v_id := (v_start->>'reconciliationId')::uuid;
  if v_start->>'status' <> 'DRAFT' or v_start->>'autoConfirmLevel' <> 'HIGH_ONLY' then raise exception 'FAILED: start returned %.', v_start; end if;
  v_am := mfin.fn_mfin_bank_recon_auto_match(v_id);
  select m into v_m1 from jsonb_array_elements(v_am->'matches') m where m->>'statementLineId' = v_l[1];
  select m into v_m2 from jsonb_array_elements(v_am->'matches') m where m->>'statementLineId' = v_l[2];
  if v_m1->>'status' is distinct from 'CONFIRMED' or v_m1->>'confidence' is distinct from 'HIGH' then
    raise exception 'FAILED: check 2 — line 1 expected CONFIRMED / HIGH, got % (all: %).', v_m1, v_am->'matches';
  end if;
  if v_m2->>'status' is distinct from 'SUGGESTED' or v_m2->>'confidence' is distinct from 'MEDIUM' then
    raise exception 'FAILED: check 2 — line 2 expected SUGGESTED / MEDIUM, got % (all: %).', v_m2, v_am->'matches';
  end if;
  v_sum := mfin.fn_mfin_bank_recon_summary(v_id);
  if not exists (select 1 from jsonb_array_elements(v_sum->'unmatchedBank'->'items') i where i->>'statementLineId' = v_l[2])
     or not exists (select 1 from jsonb_array_elements(v_sum->'gates') g where g->>'code' = 'RCN-006') then
    raise exception 'FAILED: check 2 — the suggested line is not still unmatched, or RCN-006 does not count it: %.', v_sum;
  end if;
  perform set_config('p06.recon', v_id::text, true);
  perform set_config('p06.match1', v_m1->>'matchId', true);
  perform set_config('p06.match2', v_m2->>'matchId', true);
  perform set_config('p06.check2', jsonb_build_object('line1', v_m1 - 'statementLineId', 'line2Before', v_m2 - 'statementLineId',
    'line2StillUnmatchedInSummary', true)::text, true);
end $$;

-- ============================================================================
-- STEP 2d — postgres: CHECK 2 on the table — a SUGGESTED match leaves the bank line UNMATCHED.
-- ============================================================================
reset role;
do $$
begin
  if (select status from mfin.bank_statement_line where id = split_part(current_setting('p06.lines'), ',', 2)::uuid) <> 'UNMATCHED' then
    raise exception 'FAILED: check 2 — a SUGGESTED match changed the bank line''s status.';
  end if;
  if (select status from mfin.bank_reconciliation_match where id = current_setting('p06.match2')::uuid) <> 'SUGGESTED' then
    raise exception 'FAILED: check 2 — the suggestion was stored as something other than SUGGESTED.';
  end if;
end $$;

-- ============================================================================
-- STEP 2e — Riley: confirm the suggestion; CHECK 3; CHECK 5a; exceptions.
-- ============================================================================
select pg_temp.p06_as(current_setting('p06.riley'));
set local role authenticated;
do $$
declare
  v_id uuid := current_setting('p06.recon')::uuid; v_l uuid[] := string_to_array(current_setting('p06.lines'), ',')::uuid[];
  v_conf jsonb; v_sum jsonb; v_refuse_line text; v_refuse_gl text; v_refuse_submit text;
begin
  v_conf := mfin.fn_mfin_bank_recon_confirm_suggestion(v_id, current_setting('p06.match2')::uuid);
  if v_conf->>'status' <> 'CONFIRMED' then raise exception 'FAILED: check 2 — confirm returned %.', v_conf; end if;

  -- CHECK 3 — a confirmed bank line, and a confirmed GL line, cannot be matched again.
  begin
    perform mfin.fn_mfin_bank_recon_match(v_id, v_l[1], current_setting('p06.jb_line')::uuid);
    raise exception 'FAILED: check 3 — a confirmed statement line was matched a second time.';
  exception when others then
    if sqlerrm like 'FAILED%' then raise; end if;
    if sqlerrm not like 'RCN-009%' then raise exception 'FAILED: check 3 — second match of a bank line refused for the wrong reason: %', sqlerrm; end if;
    v_refuse_line := sqlerrm;
  end;
  begin
    perform mfin.fn_mfin_bank_recon_match(v_id, v_l[3], current_setting('p06.ja_line')::uuid);
    raise exception 'FAILED: check 3 — a confirmed GL line was matched a second time.';
  exception when others then
    if sqlerrm like 'FAILED%' then raise; end if;
    if sqlerrm not like 'RCN-009%' then raise exception 'FAILED: check 3 — second match of a GL line refused for the wrong reason: %', sqlerrm; end if;
    v_refuse_gl := sqlerrm;
  end;

  -- CHECK 5a — submit refused while lines 3 and 4 are unexplained.
  begin
    perform mfin.fn_mfin_bank_recon_submit(v_id);
    raise exception 'FAILED: check 5 — submit accepted with unexplained lines.';
  exception when others then
    if sqlerrm like 'FAILED%' then raise; end if;
    if sqlerrm not like '%RCN-006%' then raise exception 'FAILED: check 5 — submit with unexplained lines refused for the wrong reason: %', sqlerrm; end if;
    v_refuse_submit := sqlerrm;
  end;
  perform mfin.fn_mfin_bank_recon_set_exception(v_id, v_l[3], 'BANK_CHARGE', 'P06 TEST: bank charge (rolled back)');
  perform mfin.fn_mfin_bank_recon_set_exception(v_id, v_l[4], 'UNIDENTIFIED', 'P06 TEST: unidentified deposit under investigation (rolled back)');
  v_sum := mfin.fn_mfin_bank_recon_summary(v_id);
  if not (v_sum->>'submittable')::boolean or (v_sum->>'difference')::numeric <> 0 then
    raise exception 'FAILED: after both exceptions expected submittable with difference 0.00: %.', v_sum;
  end if;
  perform set_config('p06.report', (current_setting('p06.report')::jsonb || jsonb_build_object(
    'check2', current_setting('p06.check2')::jsonb || jsonb_build_object('line2Confirmed', v_conf),
    'check3', jsonb_build_object('bankLineTwice', v_refuse_line, 'glLineTwice', v_refuse_gl),
    'check5', jsonb_build_object('unexplainedLines', v_refuse_submit)))::text, true);
end $$;

-- ============================================================================
-- STEP 3 — CHECK 5b: a difference blocks submit (savepoint, undone). Needs postgres to post a journal.
-- ============================================================================
reset role;
do $$
declare v_sum jsonb; v_msg text; v_diff numeric; v_gate text;
begin
  begin
    perform mfin.fn_mfin_write_journal(current_setting('p06.org')::bigint, current_setting('p06.book')::uuid,
      (select period_from - 1 from mfin.bank_statement where id = current_setting('p06.statement')::uuid),
      mfin.fn_mfin_next_journal_number(current_setting('p06.org')::bigint, 'TST', current_setting('p06.d')::date),
      'GL', 'TEST_FIXTURE', 'P06 TEST: pre-period posting that breaks the baseline (undone)', jsonb_build_array(
        jsonb_build_object('a', current_setting('p06.gl')::uuid, 'd', 'P06', 'dr', 777.00, 'cr', 0, 'c', null, 'v', null, 'p', null),
        jsonb_build_object('a', current_setting('p06.equity')::uuid, 'd', 'P06', 'dr', 0, 'cr', 777.00, 'c', null, 'v', null, 'p', null)),
      current_setting('p06.riley')::uuid, false);
    perform set_config('request.jwt.claims', json_build_object('sub', current_setting('p06.riley'), 'role', 'authenticated', 'aud', 'authenticated')::text, true);
    v_sum := mfin.fn_mfin_bank_recon_summary(current_setting('p06.recon')::uuid);
    v_diff := (v_sum->>'difference')::numeric;
    select string_agg(g->>'code', ',' order by g->>'code') into v_gate from jsonb_array_elements(v_sum->'gates') g;
    begin
      perform mfin.fn_mfin_bank_recon_submit(current_setting('p06.recon')::uuid);
      v_msg := 'ACCEPTED';
    exception when others then v_msg := sqlerrm;
    end;
    raise exception 'P06_UNDO';
  exception when others then
    if sqlerrm <> 'P06_UNDO' then raise exception 'FAILED: check 5 — the difference scenario errored: %', sqlerrm; end if;
  end;
  if v_msg = 'ACCEPTED' then raise exception 'FAILED: check 5 — submit accepted with difference % and gates %.', v_diff, v_gate; end if;
  if v_gate is null or (v_gate not like '%RCN-005%' and v_gate not like '%RCN-010%') then
    raise exception 'FAILED: check 5 — a pre-period posting raised no RCN-005/RCN-010 gate (difference %, gates %).', v_diff, v_gate;
  end if;
  if (mfin.fn_mfin_bank_recon_summary(current_setting('p06.recon')::uuid)->>'difference')::numeric <> 0 then
    raise exception 'FAILED: check 5 — the savepoint did not undo the pre-period posting.';
  end if;
  perform set_config('p06.report', jsonb_set(current_setting('p06.report')::jsonb, '{check5,differenceNotZero}',
    jsonb_build_object('difference', v_diff, 'gates', v_gate, 'submit', v_msg)) ::text, true);
end $$;

select pg_temp.p06_as(current_setting('p06.riley'));
set local role authenticated;

-- ============================================================================
-- STEP 4 — Riley submits; CHECK 6 (own approval refused). CHECK 7 (auditor, no role). CHECK 9 (outsider).
-- ============================================================================
do $$
declare
  v_id uuid := current_setting('p06.recon')::uuid; v_sub jsonb; v_own text; v_r jsonb := '{}'::jsonb; v_msg text; v_rand text; v_out text;
  v_rep jsonb;
  -- Calls one action as the user whose claims are set; returns null if it ran, else sqlstate + message.
begin
  v_sub := mfin.fn_mfin_bank_recon_submit(v_id);
  if v_sub->>'status' <> 'SUBMITTED' then raise exception 'FAILED: submit returned %.', v_sub; end if;
  perform set_config('p06.version', v_sub->>'version', true);

  -- CHECK 6.
  begin
    perform mfin.fn_mfin_bank_recon_approve(v_id, (v_sub->>'version')::int);
    raise exception 'FAILED: check 6 — the preparer approved their own reconciliation.';
  exception when others then
    if sqlerrm like 'FAILED%' then raise; end if;
    if sqlerrm not like 'RCN-008%' then raise exception 'FAILED: check 6 — own approval refused for the wrong reason: %', sqlerrm; end if;
    v_own := sqlerrm;
  end;
  v_rep := current_setting('p06.report')::jsonb || jsonb_build_object('check6', v_own);

  -- CHECK 7 — the AUDITOR-only user: reads, but cannot start, match or approve.
  if current_setting('p06.auditor') <> '' then
    perform set_config('request.jwt.claims', json_build_object('sub', current_setting('p06.auditor'), 'role', 'authenticated', 'aud', 'authenticated')::text, true);
    perform set_config('request.jwt.claim.sub', current_setting('p06.auditor'), true);
    begin perform mfin.fn_mfin_bank_recon_summary(v_id); v_r := v_r || jsonb_build_object('read', 'allowed');
    exception when others then raise exception 'FAILED: check 7 — the AUDITOR cannot even read the reconciliation: %', sqlerrm; end;
    begin perform mfin.fn_mfin_bank_recon_start(current_setting('p06.ba')::uuid, current_setting('p06.statement')::uuid, current_date);
      raise exception 'FAILED: check 7 — the AUDITOR started a reconciliation.';
    exception when others then if sqlerrm like 'FAILED%' then raise; end if; v_r := v_r || jsonb_build_object('start', sqlstate || ' ' || sqlerrm); end;
    begin perform mfin.fn_mfin_bank_recon_match(v_id, split_part(current_setting('p06.lines'), ',', 3)::uuid, current_setting('p06.ja_line')::uuid);
      raise exception 'FAILED: check 7 — the AUDITOR matched.';
    exception when others then if sqlerrm like 'FAILED%' then raise; end if; v_r := v_r || jsonb_build_object('match', sqlstate || ' ' || sqlerrm); end;
    begin perform mfin.fn_mfin_bank_recon_approve(v_id, current_setting('p06.version')::int);
      raise exception 'FAILED: check 7 — the AUDITOR approved.';
    exception when others then if sqlerrm like 'FAILED%' then raise; end if;
      if sqlerrm not like '%permission to approve%' then raise exception 'FAILED: check 7 — AUDITOR approval refused for the wrong reason: %', sqlerrm; end if;
      v_r := v_r || jsonb_build_object('approve', sqlstate || ' ' || sqlerrm); end;
    if (v_r->>'start') not like '42501%' or (v_r->>'match') not like '42501%' then
      raise exception 'FAILED: check 7 — AUDITOR start/match were refused, but not for lack of privilege (42501): %.', v_r;
    end if;
    v_rep := v_rep || jsonb_build_object('check7Auditor', v_r);
  else
    v_rep := jsonb_set(v_rep, '{notRun}', (v_rep->'notRun') || to_jsonb('check 7 (auditor): no org-221 user holds only AUDITOR on Bank Reconciliation'::text));
  end if;

  -- CHECK 7 — a user with no MFIN role: nothing at all.
  v_r := '{}'::jsonb;
  perform set_config('request.jwt.claims', json_build_object('sub', current_setting('p06.norole'), 'role', 'authenticated', 'aud', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', current_setting('p06.norole'), true);
  begin perform mfin.fn_mfin_bank_recon_summary(v_id); raise exception 'FAILED: check 7 — a user with no MFIN role read the reconciliation.';
  exception when others then if sqlerrm like 'FAILED%' then raise; end if; v_r := v_r || jsonb_build_object('read', sqlstate || ' ' || sqlerrm); end;
  begin perform mfin.fn_mfin_bank_recon_start(current_setting('p06.ba')::uuid, current_setting('p06.statement')::uuid, current_date);
    raise exception 'FAILED: check 7 — a user with no MFIN role started a reconciliation.';
  exception when others then if sqlerrm like 'FAILED%' then raise; end if; v_r := v_r || jsonb_build_object('start', sqlstate || ' ' || sqlerrm); end;
  begin perform mfin.fn_mfin_bank_recon_match(v_id, split_part(current_setting('p06.lines'), ',', 3)::uuid, current_setting('p06.ja_line')::uuid);
    raise exception 'FAILED: check 7 — a user with no MFIN role matched.';
  exception when others then if sqlerrm like 'FAILED%' then raise; end if; v_r := v_r || jsonb_build_object('match', sqlstate || ' ' || sqlerrm); end;
  begin perform mfin.fn_mfin_bank_recon_approve(v_id, current_setting('p06.version')::int);
    raise exception 'FAILED: check 7 — a user with no MFIN role approved.';
  exception when others then if sqlerrm like 'FAILED%' then raise; end if; v_r := v_r || jsonb_build_object('approve', sqlstate || ' ' || sqlerrm); end;
  if exists (select 1 from jsonb_each_text(v_r) e where e.value not like '42501%' and e.value not like '28000%') then
    raise exception 'FAILED: check 7 — a no-role refusal was not a privilege refusal (42501/28000): %.', v_r;
  end if;
  v_rep := v_rep || jsonb_build_object('check7NoRole', v_r || jsonb_build_object('user', current_setting('p06.norole_kind')));

  -- CHECK 9 — another organization's user: the same "not found" as a random id, for read and approve.
  if current_setting('p06.outsider') <> '' then
    perform set_config('request.jwt.claims', json_build_object('sub', current_setting('p06.outsider'), 'role', 'authenticated', 'aud', 'authenticated')::text, true);
    perform set_config('request.jwt.claim.sub', current_setting('p06.outsider'), true);
    begin perform mfin.fn_mfin_bank_recon_summary(gen_random_uuid()); exception when others then v_rand := sqlerrm; end;
    begin perform mfin.fn_mfin_bank_recon_summary(v_id); v_out := 'READ ALLOWED';
    exception when others then v_out := sqlerrm; end;
    if v_out is distinct from v_rand then
      raise exception 'FAILED: check 9 — another org''s user reading this reconciliation got "%", a random id gets "%".', v_out, v_rand;
    end if;
    begin perform mfin.fn_mfin_bank_recon_approve(v_id, current_setting('p06.version')::int); v_msg := 'APPROVE ALLOWED';
    exception when others then v_msg := sqlerrm; end;
    if v_msg is distinct from v_rand then
      raise exception 'FAILED: check 9 — another org''s user approving got "%", a random id gets "%".', v_msg, v_rand;
    end if;
    v_rep := v_rep || jsonb_build_object('check9', jsonb_build_object('outsiderOrg', current_setting('p06.outsider_org'), 'message', v_out));
  else
    v_rep := jsonb_set(v_rep, '{notRun}', (v_rep->'notRun') || to_jsonb('check 9: no user active in another organization holds READ on Bank Reconciliation there'::text));
  end if;
  perform set_config('p06.report', v_rep::text, true);
end $$;

-- ============================================================================
-- STEP 5 — Priya approves (CHECK 7); certificate (CHECK 10).
-- ============================================================================
select pg_temp.p06_as(current_setting('p06.priya'));
do $$
declare v_id uuid := current_setting('p06.recon')::uuid; v_ap jsonb; v_cert jsonb; s jsonb; v_bank numeric; v_book numeric;
begin
  v_ap := mfin.fn_mfin_bank_recon_approve(v_id, current_setting('p06.version')::int);
  if v_ap->>'status' <> 'APPROVED' then raise exception 'FAILED: check 7 — the CONTROLLER''s approval returned %.', v_ap; end if;
  v_cert := mfin.fn_mfin_bank_recon_certificate(v_id);
  if not (v_cert->>'verified')::boolean then raise exception 'FAILED: check 10 — the certificate does not verify: %.', v_cert - 'snapshot'; end if;
  -- The frozen figures: snapshot.totals (C12b, schema mfin.bank_reconciliation.snapshot.v1).
  s := v_cert->'snapshot'->'totals';
  v_bank := (s->>'statementClosing')::numeric + (s->>'outstandingGl')::numeric;
  v_book := (s->>'glBalance')::numeric + (s->>'unmatchedBank')::numeric;
  if v_bank is null or v_book is null then
    raise exception 'FAILED: check 10 — the approved snapshot''s totals lack statementClosing / outstandingGl / glBalance / unmatchedBank: %.', v_cert->'snapshot'->'totals';
  end if;
  if v_bank <> v_book or (s->>'difference')::numeric <> 0 then
    raise exception 'FAILED: check 10 — adjusted bank % <> adjusted book % (difference %).', v_bank, v_book, s->>'difference';
  end if;
  perform set_config('p06.report', (current_setting('p06.report')::jsonb || jsonb_build_object(
    'check7Approve', jsonb_build_object('status', v_ap->>'status', 'snapshotSha256', v_ap->>'snapshotSha256'),
    'check10', jsonb_build_object('adjustedBank', v_bank, 'adjustedBook', v_book, 'difference', s->>'difference', 'certificateVerified', true)))::text, true);
end $$;

-- ============================================================================
-- STEP 6 — CHECK 8 (locked after approval), CHECK 4 (no new documents); report; roll back.
-- ============================================================================
select pg_temp.p06_as(current_setting('p06.riley'));
do $$
declare v_msg text;
begin
  begin perform mfin.fn_mfin_bank_recon_unmatch(current_setting('p06.recon')::uuid, current_setting('p06.match1')::uuid);
    raise exception 'FAILED: check 8 — a match of an APPROVED reconciliation was undone.';
  exception when others then if sqlerrm like 'FAILED%' then raise; end if; v_msg := sqlerrm; end;
  perform set_config('p06.unmatch_after', v_msg, true);
end $$;

reset role;
do $$
declare
  v_l1 uuid := split_part(current_setting('p06.lines'), ',', 1)::uuid; v_upd text; v_del text; v_mupd text;
  v_before jsonb := current_setting('p06.counts')::jsonb; v_after jsonb;
begin
  begin update mfin.bank_statement_line set description = description || ' (edited)' where id = v_l1;
    raise exception 'FAILED: check 8 — a line of an approved reconciliation was edited.';
  exception when others then if sqlerrm like 'FAILED%' then raise; end if; v_upd := sqlerrm; end;
  begin delete from mfin.bank_statement_line where id = v_l1;
    raise exception 'FAILED: check 8 — a line of an approved reconciliation was deleted.';
  exception when others then if sqlerrm like 'FAILED%' then raise; end if; v_del := sqlerrm; end;
  begin update mfin.bank_reconciliation_match set status = 'REJECTED' where id = current_setting('p06.match1')::uuid;
    raise exception 'FAILED: check 8 — a confirmed match of an approved reconciliation was changed directly.';
  exception when others then if sqlerrm like 'FAILED%' then raise; end if; v_mupd := sqlerrm; end;

  v_after := jsonb_build_object('receipt', (select count(*) from mfin.receipt), 'payment', (select count(*) from mfin.payment),
    'journal_entry', (select count(*) from mfin.journal_entry), 'journal_entry_line', (select count(*) from mfin.journal_entry_line));
  if v_after <> v_before then
    raise exception 'FAILED: check 4 — reconciling changed document counts: before %, after %.', v_before, v_after;
  end if;

  raise exception 'PASSED: P06 bank reconciliation end-to-end (rolled back, nothing saved). REPORT: %', jsonb_pretty(
    current_setting('p06.report')::jsonb || jsonb_build_object(
      'check4', jsonb_build_object('before', v_before, 'after', v_after),
      'check8', jsonb_build_object('unmatch', current_setting('p06.unmatch_after'), 'lineUpdate', v_upd, 'lineDelete', v_del, 'matchUpdate', v_mupd),
      'statementStatus', (select status from mfin.bank_statement where id = current_setting('p06.statement')::uuid),
      'reconciliationStatus', (select status from mfin.bank_reconciliation where id = current_setting('p06.recon')::uuid)));
end $$;

rollback;
