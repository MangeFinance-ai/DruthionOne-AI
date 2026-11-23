-- supabase/ats-adoption/payroll_c1_revoke_anon_execute_REVIEW.sql
--
-- REVIEW FILE, NOT A MIGRATION. It writes no ledger row. The owner reads it, decides, and runs it in the SQL Editor.
-- Source: C1 audit (docs/program/AUDIT-REPORT.md, section 0, urgent finding 2), live state read on 10 Nov 2026.
-- Owner decision of 10 Nov 2026: fix the audit's urgent findings.
--
-- WHAT IT CHANGES (grants only; no function body, table or row changes)
--   Six SECURITY DEFINER functions can be executed by anon (a caller who is not signed in) and by PUBLIC.
--   Database rule 5: EXECUTE to authenticated only, revoked from PUBLIC and anon.
--
--   Section A (five functions the app calls while signed in): revoke from PUBLIC and anon, grant to authenticated.
--     Signed-in users keep exactly the access they have today; signed-out callers lose it.
--       mfin.fn_mfin_bank_account_reveal(uuid)                       src/features/mfin/services/bank-account.service.ts
--       mfin.fn_mfin_bank_account_save(jsonb, uuid)                  same
--       mfin.fn_mfin_bank_account_set_status(uuid, text, text)       same
--       mfin.fn_mfin_import_bank_accounts(text, jsonb, boolean)      same
--       wfo.fn_my_leave_dashboard()                                  src/features/wfo/services/wfo-leave.service.ts
--
--   Section B (one function nothing in the repository defines or calls): revoke from PUBLIC, anon AND authenticated.
--       wfo.fn_decide_timesheet(uuid, text, text)
--     It exists only on live (no file in supabase/ creates it; the app decides timesheets through wfo.fn_review_timesheet).
--     Its body contains none of the three platform rechecks (organization, forced password change, interface privilege).
--     Until someone reviews its body, nobody should be able to call it. To keep it callable by signed-in users instead,
--     swap Section B's line for the commented alternative under it; Section A applies either way.
--
-- NOT CHANGED HERE (reported, left for the owner):
--   - Trigger functions that PUBLIC can execute (mfin.fn_mfin_guard_journal_entry_immutable, ..._line_immutable,
--     ..._posting_batch_review_immutable, wfo.check_payslip_lock). A trigger function cannot be called directly, so this is
--     cosmetic; C9 replaces check_payslip_lock anyway.
--   - admin.fn_session_must_change_password(): anon EXECUTE kept on purpose (the sign-in flow may call it before a session).
--   - anon SELECT on admin.organization, admin.organization_location, admin.user_organization (RLS decides rows; C2 checks).
--
-- SAFETY
--   One transaction. The preflight refuses (PAYROLL_C1_GRANTS_DRIFT) if any function is missing or its body changed since
--   the audit (md5 of prosrc), so a grant is never applied to a function nobody has looked at. The postcheck refuses if the
--   result is not exactly as described. A refusal changes nothing.
--   Rollback: supabase/ats-adoption/rollbacks/payroll_c1_revoke_anon_execute_REVIEW_rollback.sql
--   Verify:   supabase/ats-adoption/payroll_c1_revoke_anon_execute_VERIFY.sql (read-only)

begin;

-- Preflight: every function exists with the audited body.
do $pre$
declare
  r record;
  v_md5 text;
begin
  for r in
    select * from (values
      ('mfin.fn_mfin_bank_account_reveal(uuid)',                  'aa2ab9ea216358abaf8952746a25ec4f'),
      ('mfin.fn_mfin_bank_account_save(jsonb, uuid)',             '9c1e3ee4ee4cd3965ac90d4fd92fc147'),
      ('mfin.fn_mfin_bank_account_set_status(uuid, text, text)',  '6f681916c3e83f2aba36021e4d4ccbb3'),
      ('mfin.fn_mfin_import_bank_accounts(text, jsonb, boolean)', '4de16b2b4c6a6b4a9e6a04a75a73e3df'),
      ('wfo.fn_my_leave_dashboard()',                             '8d773657f6cae2764094b888135fbc18'),
      ('wfo.fn_decide_timesheet(uuid, text, text)',               '1a889b3d18abdd8055211a98a184ad54')
    ) as t(fn, expected_md5)
  loop
    if to_regprocedure(r.fn) is null then
      raise exception 'PAYROLL_C1_GRANTS_DRIFT: % does not exist. Nothing was changed.', r.fn;
    end if;
    select md5(p.prosrc) into v_md5 from pg_proc p where p.oid = to_regprocedure(r.fn);
    if v_md5 <> r.expected_md5 then
      raise exception 'PAYROLL_C1_GRANTS_DRIFT: % changed since the 10 Nov 2026 audit (md5 %, expected %). Re-read it before changing its grants. Nothing was changed.',
        r.fn, v_md5, r.expected_md5;
    end if;
  end loop;
end
$pre$;

-- Section A: signed-in users keep access; PUBLIC and anon lose it.
revoke all on function mfin.fn_mfin_bank_account_reveal(uuid)                  from public, anon;
revoke all on function mfin.fn_mfin_bank_account_save(jsonb, uuid)             from public, anon;
revoke all on function mfin.fn_mfin_bank_account_set_status(uuid, text, text)  from public, anon;
revoke all on function mfin.fn_mfin_import_bank_accounts(text, jsonb, boolean) from public, anon;
revoke all on function wfo.fn_my_leave_dashboard()                             from public, anon;
grant execute on function mfin.fn_mfin_bank_account_reveal(uuid)                  to authenticated;
grant execute on function mfin.fn_mfin_bank_account_save(jsonb, uuid)             to authenticated;
grant execute on function mfin.fn_mfin_bank_account_set_status(uuid, text, text)  to authenticated;
grant execute on function mfin.fn_mfin_import_bank_accounts(text, jsonb, boolean) to authenticated;
grant execute on function wfo.fn_my_leave_dashboard()                             to authenticated;

-- Section B: an unreviewed function nothing in the repository calls. Nobody may execute it until its body is reviewed.
--   To keep it callable by signed-in users instead, replace the next line with the two commented lines under it.
revoke all on function wfo.fn_decide_timesheet(uuid, text, text) from public, anon, authenticated;
-- revoke all on function wfo.fn_decide_timesheet(uuid, text, text) from public, anon;
-- grant execute on function wfo.fn_decide_timesheet(uuid, text, text) to authenticated;

-- Postcheck: exactly the intended result.
do $post$
declare
  r record;
  v_section_b boolean := not has_function_privilege('authenticated', 'wfo.fn_decide_timesheet(uuid, text, text)', 'EXECUTE');
begin
  for r in
    select fn from (values
      ('mfin.fn_mfin_bank_account_reveal(uuid)'),
      ('mfin.fn_mfin_bank_account_save(jsonb, uuid)'),
      ('mfin.fn_mfin_bank_account_set_status(uuid, text, text)'),
      ('mfin.fn_mfin_import_bank_accounts(text, jsonb, boolean)'),
      ('wfo.fn_my_leave_dashboard()'),
      ('wfo.fn_decide_timesheet(uuid, text, text)')
    ) as t(fn)
  loop
    if has_function_privilege('anon', r.fn, 'EXECUTE') then
      raise exception 'PAYROLL_C1_GRANTS_POSTCHECK: anon can still execute %. Rolling back.', r.fn;
    end if;
    if exists (select 1 from pg_proc p, aclexplode(p.proacl) e
               where p.oid = to_regprocedure(r.fn) and e.grantee = 0 and e.privilege_type = 'EXECUTE')
       or (select p.proacl is null from pg_proc p where p.oid = to_regprocedure(r.fn)) then
      raise exception 'PAYROLL_C1_GRANTS_POSTCHECK: PUBLIC can still execute %. Rolling back.', r.fn;
    end if;
    if r.fn <> 'wfo.fn_decide_timesheet(uuid, text, text)' and not has_function_privilege('authenticated', r.fn, 'EXECUTE') then
      raise exception 'PAYROLL_C1_GRANTS_POSTCHECK: signed-in users lost EXECUTE on %. Rolling back.', r.fn;
    end if;
  end loop;
  raise notice 'PAYROLL_C1_GRANTS: done. fn_decide_timesheet closed to signed-in users too: %.', v_section_b;
end
$post$;

notify pgrst, 'reload schema';

commit;
