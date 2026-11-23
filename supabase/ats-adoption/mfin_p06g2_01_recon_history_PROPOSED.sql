-- Druthion One / MFin — P06 G2: read-only reconciliation history/timeline.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_p06g2_01_recon_history_PROPOSED_rollback.sql
-- Local test: supabase/ats-adoption/tests/p06g2_recon_history_pglite.mjs
--
-- ⚠️ FINGERPRINT (what the rollback pins and refuses to drop if it no longer matches):
--    fn_mfin_bank_recon_history(uuid) body md5 = 4471b6061fbe80b9f7f8baca17e00404,
--    SECURITY DEFINER, STABLE, search_path = 'mfin, admin, pg_temp', EXECUTE granted to
--    authenticated only. Recomputed directly against this file via PGlite; if this file is
--    edited, recompute and update both this line and the rollback's pinned value together.
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. It adds ONE new
--    function. It creates no table, alters no table, changes no grant on any existing
--    object, and writes no accounting data. Discovery report:
--    docs/mfin-playbook/reports/MFIN_P06_recon_2026-10-27.md (gap G2) and the P06 G2
--    discovery/proposal conversation it followed.
--
-- ✅ APPLIED to production 2026-10-30 by the owner. Verified read-only:
--    docs/mfin-playbook/reports/evidence/2026-10-30/p0_deployment_verification_2026-10-30.md.
--    Not yet recorded as a migration (supabase/ats-adoption/migration-record/README.md).
--
-- ============================================================================
-- WHAT IT ADDS
-- ============================================================================
--   fn_mfin_bank_recon_history(p_reconciliation_id uuid) returns jsonb   READ
--     Every mfin.bank_reconciliation_event row for one reconciliation, in deterministic
--     chronological order (at asc, id asc as a stable tie-break for same-timestamp events),
--     as a jsonb array of {eventId, action, actor, at, payload}. Empty array, never null,
--     when the reconciliation has no events yet (fresh DRAFT before STARTED's own event
--     exists only transiently inside fn_mfin_bank_recon_start's own transaction — in
--     practice there is always at least STARTED, but the function makes no such
--     assumption and returns '[]'::jsonb for zero rows exactly like
--     fn_mfin_bank_recon_matches already does for "no matches").
--
-- ============================================================================
-- WHY THIS SHAPE
-- ============================================================================
-- Modeled directly on the confirmed-live mfin.fn_mfin_bank_recon_certificate (C12,
-- mfin_c12_01_recon_workflow_PROPOSED.sql): same auth chain
-- (mfin.fn_mfin_read_org('MFIN_ACC_BANK_RECON') + admin.fn_session_must_change_password()),
-- same "does this reconciliation exist AND belong to the caller's active organization"
-- check, same SECURITY DEFINER / search_path / STABLE / grant shape. No new privilege is
-- introduced: MFIN_ACC_BANK_RECON READ is the same privilege the summary and matches reads
-- already require, and it is the same privilege mfin.bank_reconciliation_event's own RLS
-- policy (mfin_bank_reconciliation_event_select, P7A) already gates SELECT on — so this
-- function's own authorization check and the table's RLS agree, and a caller who could
-- read the row directly (if it were exposed through PostgREST, which it is not) gains no
-- new access through this function that RLS would not already allow.
--
-- Returns jsonb, not SETOF, to stay in the same style as fn_mfin_bank_recon_certificate and
-- fn_mfin_bank_recon_summary (both return a single jsonb value already parsed into a typed
-- contract on the frontend) rather than introducing a second RPC calling convention for one
-- read.
--
-- The 12 action values currently written (STARTED, AUTO_MATCHED, MATCH_CONFIRMED,
-- SUGGESTION_CONFIRMED, MATCH_REJECTED, EXCEPTION_SET, EXCEPTION_CLEARED, PRESTART_ADDED,
-- PRESTART_VOIDED, SUBMITTED, APPROVED, REJECTED) are NOT enumerated or validated here: the
-- function returns `action` and `payload` exactly as stored, unmodified, so a 13th action
-- value added by a future migration is returned as-is and the frontend's own label mapping
-- decides how to render it (falls back to the raw code), rather than this function silently
-- dropping or erroring on a row it does not recognise. The CHECK constraint
-- chk_mfin_recon_event_action (P7A) is the only constraint on `action` today (non-empty,
-- not an enum), so "forward compatible with an unknown action" is also the only correct
-- behaviour structurally available.
--
-- payload is returned verbatim, with no key removed and none added. This is deliberate, not
-- an oversight: narrowing would require this function to enumerate every key of every
-- action type and keep that list in sync with four other PROPOSED files it does not own,
-- which is a bigger surface for a future field to be silently dropped than for one to leak.
--
-- The redaction claim was verified from the INSERT statements themselves (every
-- `insert into mfin.bank_reconciliation_event` in mfin_c11_01_matching_engine_PROPOSED.sql,
-- mfin_c11b_01_baseline_and_fixes_PROPOSED.sql, mfin_c12_01_recon_workflow_PROPOSED.sql and
-- mfin_c12b_01_approval_line_marking_PROPOSED.sql — the four confirmed-live writers), not
-- assumed from the table comment alone. Every payload key across all 12 action types is one
-- of: an internal id (matchId/statementLineId/glLineId/prestartItemId/journalEntryId/
-- statementId/priorReconciliationId), a count/amount/version/confidence/hash, an enum
-- (disposition/ruleCode/method/autoConfirmLevel), a boolean, or a date. None is sourced from
-- mfin.bank_statement_line.description or any bank-file-derived free text — confirmed by
-- reading each insert's own jsonb_build_object call, not inferred.
--
-- TWO fields are an exception worth naming rather than silently passing through: `note`
-- (EXCEPTION_SET, EXCEPTION_CLEARED) and the rejection note (REJECTED) are PREPARER-TYPED
-- free text, not bank-file data — the P7A redaction contract is about what the SYSTEM
-- extracts from the statement, not what a human later types into an explanation box. A
-- careless preparer could still paste a raw bank description into that box themselves.
-- This is NOT a new exposure this function introduces: the identical `exceptionNote` value
-- is already returned today by the confirmed-live matches read and the approval
-- certificate (`fn_mfin_bank_recon_certificate`'s own snapshot), both already consumed by
-- this screen. Narrowing it out of history alone, while it stays visible on the same
-- screen through those two existing reads, would be inconsistent without closing anything.
-- Flagged here as a pre-existing, unchanged surface — not invented, not newly widened, and
-- not fixed by this proposal.
--
-- actor is returned as the raw auth.uid() uuid stored on the row. Per the approved decision,
-- the FRONTEND — not this function — maps it to "You" / "Another user" by comparing it to
-- the caller's own identity.auth_user_id. This function does not resolve, join, or expose
-- any name for that uuid (no wfo.wfo_employee join, no admin.app_user join): adding one would
-- be new ground this proposal was explicitly told not to open.
--
-- Schema: mfin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare
  v_missing text;
begin
  -- The event table and every column this function reads must exist with the expected
  -- shape (P7A). A production body that does not match stops this file before it writes
  -- anything, per this repository's own convention of never assuming a production-only
  -- object matches the repository's copy.
  select string_agg(w.col || ' (' || coalesce(c.data_type, 'missing') || ')', ', ') into v_missing
  from (values ('id', 'uuid'), ('organization_id', 'bigint'), ('reconciliation_id', 'uuid'),
               ('action', 'text'), ('actor', 'uuid'), ('at', 'timestamp with time zone'),
               ('payload', 'jsonb')) as w(col, want)
  left join information_schema.columns c
    on c.table_schema = 'mfin' and c.table_name = 'bank_reconciliation_event' and c.column_name = w.col
  where c.data_type is distinct from w.want;
  if v_missing is not null then
    raise exception 'P06G2 preflight (schema drift): mfin.bank_reconciliation_event column(s) not as expected: %. Nothing was changed.', v_missing;
  end if;

  if to_regclass('mfin.bank_reconciliation_event') is null then
    raise exception 'P06G2 preflight: mfin.bank_reconciliation_event does not exist. Nothing was changed.';
  end if;
  if to_regclass('mfin.bank_reconciliation') is null then
    raise exception 'P06G2 preflight: mfin.bank_reconciliation does not exist. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'bank_reconciliation' and column_name = 'organization_id') then
    raise exception 'P06G2 preflight (schema drift): mfin.bank_reconciliation.organization_id not found. Nothing was changed.';
  end if;

  -- Row Level Security must already be enabled on the event table (P7A) — this function's
  -- own org check is a second, independent gate, not a replacement for RLS.
  if not (select relrowsecurity from pg_class where oid = 'mfin.bank_reconciliation_event'::regclass) then
    raise exception 'P06G2 preflight: Row Level Security is not enabled on mfin.bank_reconciliation_event. Nothing was changed.';
  end if;

  -- Helpers this function calls must already exist (fn_mfin_read_org is the exact helper
  -- fn_mfin_bank_recon_certificate already uses for the same privilege).
  if to_regprocedure('mfin.fn_mfin_read_org(text)') is null then
    raise exception 'P06G2 preflight: mfin.fn_mfin_read_org(text) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_session_must_change_password()') is null then
    raise exception 'P06G2 preflight: admin.fn_session_must_change_password() does not exist. Nothing was changed.';
  end if;

  if to_regprocedure('mfin.fn_mfin_bank_recon_history(uuid)') is not null then
    raise exception 'P06G2 preflight: mfin.fn_mfin_bank_recon_history(uuid) already exists. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — The function.
-- ============================================================================
create or replace function mfin.fn_mfin_bank_recon_history(p_reconciliation_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_recon_org bigint;
begin
  -- Authenticated, active app user, active organization, READ on MFIN_ACC_BANK_RECON —
  -- identical gate to fn_mfin_bank_recon_certificate and the rest of this screen.
  v_org := mfin.fn_mfin_read_org('MFIN_ACC_BANK_RECON');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;

  select organization_id into v_recon_org from mfin.bank_reconciliation where id = p_reconciliation_id;
  if v_recon_org is null or v_recon_org <> v_org then
    raise exception 'That reconciliation does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;

  return coalesce((
    select jsonb_agg(
      jsonb_build_object(
        'eventId', e.id,
        'action',  e.action,
        'actor',   e.actor,
        'at',      e.at,
        'payload', e.payload
      )
      order by e.at asc, e.id asc
    )
    from mfin.bank_reconciliation_event e
    where e.reconciliation_id = p_reconciliation_id
  ), '[]'::jsonb);
end;
$function$;

comment on function mfin.fn_mfin_bank_recon_history(uuid) is
  'P06 G2 — read-only chronological history of one bank reconciliation (STARTED/AUTO_MATCHED/MATCH_CONFIRMED/SUGGESTION_CONFIRMED/MATCH_REJECTED/EXCEPTION_SET/EXCEPTION_CLEARED/PRESTART_ADDED/PRESTART_VOIDED/SUBMITTED/APPROVED/REJECTED, and forward-compatible with any future action). Same privilege as the rest of the screen (MFIN_ACC_BANK_RECON READ). actor is a raw auth.uid(); the frontend maps it to "You"/"Another user" and this function performs no name resolution.';

revoke all on function mfin.fn_mfin_bank_recon_history(uuid) from public, anon;
grant execute on function mfin.fn_mfin_bank_recon_history(uuid) to authenticated;

-- ============================================================================
-- PART 3 — Postcheck.
-- ============================================================================
do $$
declare
  v_search_path text;
  v_is_security_definer boolean;
  v_has_execute boolean;
  v_public_or_anon_has_execute boolean;
begin
  if to_regprocedure('mfin.fn_mfin_bank_recon_history(uuid)') is null then
    raise exception 'P06G2 postcheck FAILED: mfin.fn_mfin_bank_recon_history(uuid) was not created.';
  end if;

  select p.prosecdef, (select setting from unnest(p.proconfig) as setting where setting like 'search_path=%')
    into v_is_security_definer, v_search_path
  from pg_proc p where p.oid = to_regprocedure('mfin.fn_mfin_bank_recon_history(uuid)');

  if v_is_security_definer is distinct from true then
    raise exception 'P06G2 postcheck FAILED: fn_mfin_bank_recon_history is not SECURITY DEFINER.';
  end if;
  if v_search_path is distinct from 'search_path=mfin, admin, pg_temp' then
    raise exception 'P06G2 postcheck FAILED: fn_mfin_bank_recon_history search_path is %, not the fixed mfin, admin, pg_temp.', coalesce(v_search_path, 'unset');
  end if;

  select has_function_privilege('authenticated', 'mfin.fn_mfin_bank_recon_history(uuid)', 'execute') into v_has_execute;
  if not v_has_execute then
    raise exception 'P06G2 postcheck FAILED: authenticated does not have EXECUTE on fn_mfin_bank_recon_history.';
  end if;

  select has_function_privilege('public', 'mfin.fn_mfin_bank_recon_history(uuid)', 'execute')
      or has_function_privilege('anon', 'mfin.fn_mfin_bank_recon_history(uuid)', 'execute')
    into v_public_or_anon_has_execute;
  if v_public_or_anon_has_execute then
    raise exception 'P06G2 postcheck FAILED: public or anon still has EXECUTE on fn_mfin_bank_recon_history.';
  end if;

  -- Nothing else was touched: no other function body changed, no table created/altered,
  -- no grant on any other object changed.
  if (select count(*) from information_schema.routines where routine_schema = 'mfin' and routine_name = 'fn_mfin_bank_recon_history') <> 1 then
    raise exception 'P06G2 postcheck FAILED: unexpected number of fn_mfin_bank_recon_history overloads.';
  end if;

  raise notice 'P06G2 postcheck PASSED: fn_mfin_bank_recon_history(uuid) created, SECURITY DEFINER, search_path fixed, granted to authenticated only.';
end $$;

notify pgrst, 'reload schema';

commit;
