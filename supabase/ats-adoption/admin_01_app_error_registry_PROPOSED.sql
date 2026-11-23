-- Druthion One — platform-wide application error registry (admin schema).
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/admin_01_app_error_registry_PROPOSED_rollback.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- The owner wants ONE error-code registry for the whole platform — ROOT
-- (Administration Hub), MFIN, WFO, DRUTHI — each code linked to its
-- application row, so that:
--   * every raised error carries a stable, greppable code (e.g. MFIN-4002);
--   * logs across the platform can be joined back to one registry that says
--     what the code means, how severe it is, and how to fix it;
--   * user-facing messages can be customized by editing a row, without
--     redeploying any function;
--   * the table itself is NEVER exposed to the frontend. The client only
--     ever sees the code + safe message inside the raised exception.
--
-- RELATIONSHIP TO THE LIVE mfin.business_error / mfin.operation_log
-- (applied by mfin_p2_01, confirmed live 2026-10-23):
--   Those tables stay exactly as they are — applied migrations are immutable
--   and live functions may already reference them. They are MFIN-scoped and
--   their catalogue is readable by authenticated users, which the owner does
--   not want for the platform registry. This file creates the go-forward
--   platform standard in admin; mfin.business_error is DEPRECATED FOR NEW
--   WORK from this point (a later, separately approved file may port its
--   three MFIN-GEN codes and retire fn_mfin_raise call sites).
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. PROPOSED file: the owner
--    reviews it, then applies it by hand in the Supabase SQL Editor.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight — refuses if the new objects already exist, or if
--           admin.application is missing any of ROOT / MFIN / WFO / DRUTHI.
--   PART 2  admin.app_error_code — the registry. PK error_code ('MFIN-4002'),
--           FK application_id → admin.application. Backend-only.
--   PART 3  Prefix guard trigger — error_code must start with the linked
--           application's own application_code + '-', so a WFO code can never
--           be filed under MFIN.
--   PART 4  admin.app_error_log — one insert-only row per cataloged error
--           fired, with correlation id and org scope. Backend-only.
--   PART 5  admin.fn_app_raise(p_error_code, p_context) — looks up the code and
--           raises with the registered SQLSTATE, '[CODE] message' as the
--           message, correlation id in DETAIL, and the bare code in HINT (the
--           frontend parses HINT). Internal helper: NOT granted to
--           authenticated; call it only from other SECURITY DEFINER functions.
--           ⚠️ DOES NOT LOG. See PART 5B for why and what to call instead.
--   PART 5B admin.fn_record_app_error_log(p_correlation_id, p_error_code,
--           p_client_context) — THE actual persistence path. Granted to
--           authenticated; the CLIENT calls this, in a fresh request, after
--           catching the error fn_app_raise (or any hand-rolled raise)
--           produced. See the design note at PART 5 for why this exists.
--   PART 6  RLS — enabled on both tables with NO policy for authenticated:
--           deny-all. Only the owner (SQL editor / service tooling) reads
--           them. This is deliberate: the owner said "I'll not expose this
--           table but I'll add it in the backend."
--   PART 7  Seed rows — the agreed code ranges (1xxx AUTH … 9xxx SYSTEM) for
--           MFIN, plus starter codes for ROOT, WFO and DRUTHI.
--   PART 8  Grants, postcheck (including a negative test of the prefix
--           guard), notify pgrst.
--
-- Error-code format: '<APPLICATION_CODE>-<4 digits>'. Ranges (per app):
--   1000–1999 AUTH/RBAC · 2000–2999 TENANT/ORG · 3000–3999 VALIDATION
--   4000–4999 POSTING/WORKFLOW · 5000–5999 RECON/STATEMENT/IMPORT
--   6000–6999 REPORTS · 7000–7999 DOCUMENTS · 8000–8999 AI AGENTS
--   9000–9999 SYSTEM/UNEXPECTED
--
-- Raise discipline for functions that do NOT use fn_app_raise (hand-rolled
-- raises stay legal): put the code in both the message prefix and the HINT —
--   raise exception '[MFIN-5102] This statement file was already imported.'
--     using errcode = '23505', hint = 'MFIN-5102';
--
-- Log-line convention for application code:
--   [CODE] function_name · org_id · correlation_id · key facts
--
-- Schema: admin. Transactional. One transaction.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
begin
  if exists (select 1 from information_schema.tables where table_schema = 'admin' and table_name = 'app_error_code') then
    raise exception 'admin.app_error_code already exists. Refusing to re-run this proposed file blind — check what is there first.';
  end if;
  if exists (select 1 from information_schema.tables where table_schema = 'admin' and table_name = 'app_error_log') then
    raise exception 'admin.app_error_log already exists. Refusing to re-run this proposed file blind — check what is there first.';
  end if;
  if (select count(*) from admin.application where application_code in ('ROOT','MFIN','WFO','DRUTHI')) < 4 then
    raise exception 'admin.application is missing one of ROOT / MFIN / WFO / DRUTHI. This file seeds codes for all four — check the application table first.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — The registry.
-- ============================================================================
create table admin.app_error_code (
  error_code      text primary key
                  check (error_code ~ '^[A-Z]+-[0-9]{4}$'),
  application_id  bigint not null references admin.application (application_id),
  module          text not null
                  check (module in ('AUTH','TENANT','VALIDATION','POSTING','RECON','IMPORT','REPORT','DOCVAULT','AI','SYSTEM')),
  severity        text not null default 'error'
                  check (severity in ('info','warning','error','critical')),
  sqlstate_code   char(5) not null default 'P0001',
  user_message    text not null,
  internal_detail text,
  remediation     text,
  is_retryable    boolean not null default false,
  status          boolean not null default true,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now()
);

comment on table admin.app_error_code is
  'Platform-wide error registry, one row per stable code (ROOT-/MFIN-/WFO-/DRUTHI-####), linked to admin.application. Backend-only: RLS deny-all for authenticated; the frontend only ever sees the code and user_message inside a raised exception. user_message is safe for users; internal_detail and remediation are for the owner/support only.';

create index idx_admin_app_error_code_app on admin.app_error_code (application_id);

-- ============================================================================
-- PART 3 — Prefix guard: the code must belong to its linked application.
-- ============================================================================
create or replace function admin.fn_admin_guard_app_error_code_prefix()
returns trigger
language plpgsql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare v_app_code text;
begin
  select application_code into v_app_code from admin.application where application_id = new.application_id;
  if v_app_code is null then
    raise exception 'The selected application does not exist.' using errcode = 'foreign_key_violation';
  end if;
  if new.error_code !~ ('^' || v_app_code || '-[0-9]{4}$') then
    raise exception 'Error code % must start with the linked application''s code (%-).', new.error_code, v_app_code
      using errcode = '23514';
  end if;
  return new;
end $function$;

create trigger trg_admin_guard_app_error_code_prefix
  before insert or update of error_code, application_id on admin.app_error_code
  for each row execute function admin.fn_admin_guard_app_error_code_prefix();

-- ============================================================================
-- PART 4 — The platform error log. Insert-only, via fn_app_raise.
-- ============================================================================
create table admin.app_error_log (
  id              uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  correlation_id  uuid not null default gen_random_uuid(),
  error_code      text not null references admin.app_error_code (error_code),
  context         jsonb not null default '{}'::jsonb,
  occurred_at     timestamptz not null default now(),
  actor           uuid,
  constraint uq_admin_app_error_log_correlation_id unique (correlation_id)
);

comment on table admin.app_error_log is
  'One row per time a registered platform error was reported. Insert-only, via admin.fn_record_app_error_log (PART 5B) — NOT via fn_app_raise, which cannot make a row survive its own raise (see PART 5''s design note). Never updated or deleted. organization_id 0 means the error fired before an organization context existed (e.g. sign-in). context.source distinguishes a row logged from the client (context is then necessarily a smaller, client-supplied payload — see PART 5B) from any future server-side logging path. The unique correlation_id makes a retried log call idempotent.';

create index idx_admin_app_error_log_org_time on admin.app_error_log (organization_id, occurred_at desc);
create index idx_admin_app_error_log_code_time on admin.app_error_log (error_code, occurred_at desc);

-- ============================================================================
-- PART 5 — fn_app_raise. Internal: not granted to authenticated.
--
-- Deliberately does NOT recheck fn_caller_organization_id /
-- fn_session_must_change_password / fn_has_interface_privilege_in_org:
-- this helper exposes no tenant data (it only raises a registered message)
-- and it must work for the guard errors themselves — the must-change-password
-- rejection cannot depend on passing the must-change-password check. Same
-- precedent as the live mfin.fn_mfin_raise.
--
-- ⚠️ DESIGN NOTE — why this function does NOT insert into app_error_log, even
--    though an earlier draft of this file did:
--
-- An INSERT followed by RAISE EXCEPTION in the same statement cannot persist
-- the insert. Whatever PostgREST request (or whichever other SECURITY DEFINER
-- function) is the top-level caller runs as one transaction; when the raised
-- exception is never caught before that transaction's end — and it must
-- never be silently caught, since every consumer depends on the error
-- actually propagating — Postgres rolls back EVERYTHING in that transaction,
-- including an insert this function made moments earlier. This is not a bug
-- in the insert's placement; it is true of any insert anywhere before an
-- uncaught raise in the same transaction, and a PL/pgSQL
-- BEGIN/EXCEPTION/RAISE block around the call does not change this either:
-- re-raising still aborts the same outer transaction, undoing whatever the
-- exception handler itself just inserted (verified empirically, not assumed:
-- a savepoint-scoped catch-log-reraise still ends with zero rows once the
-- top-level statement aborts).
--
-- A genuine autonomous transaction (one whose writes survive the caller's
-- abort) needs a separate connection — dblink or postgres_fdw are the usual
-- Postgres mechanisms. Neither is used anywhere else in this project, neither
-- is confirmed enabled in the target Supabase project, and neither loads in
-- the PGlite harness this project's SQL is locally verified against
-- (confirmed by trying: `create extension dblink` and `create extension
-- postgres_fdw` both fail there with "extension ... is not available") — so a
-- fix built on either could never be locally proven here, and would require
-- enabling a new, never-before-used extension in production on faith.
--
-- The chosen fix instead moves persistence out of this function entirely:
-- PART 5B, admin.fn_record_app_error_log, is a second, SEPARATE top-level
-- call, granted directly to authenticated, that the client (or any later
-- server-side caller) invokes AFTER catching the exception this function
-- raises — in its own fresh request, hence its own fresh transaction, which
-- commits normally because nothing in it raises. The trade-off: the rich
-- server-side `context` this function used to attempt to log is not
-- recoverable that way (the client never receives it — only CODE, the
-- message and the correlation id cross the wire), so a client-reported log
-- row necessarily carries a smaller, client-supplied payload instead (see
-- PART 5B's own comment). That is a real loss of diagnostic detail, accepted
-- here as the cost of the row existing at all, rather than pretending the
-- original richer context survives when it cannot.
-- ============================================================================
create or replace function admin.fn_app_raise(p_error_code text, p_context jsonb default '{}'::jsonb)
returns void
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_row admin.app_error_code;
  v_corr uuid := gen_random_uuid();
begin
  select * into v_row from admin.app_error_code where error_code = p_error_code and status = true;
  if v_row.error_code is null then
    -- Fail closed: an unregistered code is itself a defect, but the user
    -- still gets a safe generic failure rather than a raw internal message.
    raise exception '[ROOT-9001] Something went wrong on our side. Nothing was saved.'
      using errcode = 'P0001', detail = 'correlation_id=' || v_corr::text, hint = 'ROOT-9001';
  end if;

  -- p_context is accepted (so an existing or future caller's call site needs
  -- no signature change) but is no longer written anywhere by this function —
  -- see the design note above. It is intentionally unused here.
  raise exception '[%] %', v_row.error_code, v_row.user_message
    using
      errcode = v_row.sqlstate_code,
      detail  = 'correlation_id=' || v_corr::text,
      hint    = v_row.error_code;
end;
$function$;

comment on function admin.fn_app_raise is
  'Raises a registered platform error with the registered SQLSTATE, ''[CODE] user_message'' as the message, a fresh correlation id in DETAIL and the bare code in HINT (the frontend parses HINT). Unknown/inactive codes fail closed to ROOT-9001. Call from inside other SECURITY DEFINER functions, never directly from the client. ⚠️ DOES NOT LOG — an insert here cannot survive its own raise (see the design note above). The caller/client must separately call admin.fn_record_app_error_log(...) after catching this exception, using the same correlation_id, to actually persist a log row.';

-- ============================================================================
-- PART 5B — fn_record_app_error_log. THE actual persistence path. Granted to
-- authenticated: the client calls this directly, in a fresh request, after
-- catching the error fn_app_raise (or a hand-rolled '[CODE] ...' raise)
-- produced, passing back the SAME correlation_id the client parsed from that
-- exception's DETAIL.
--
-- Never raises on a bad call: a logging call's own failure must never mask or
-- interfere with the original error it is trying to record. An unregistered
-- error_code, or any other input the client gets wrong, is a silent no-op.
--
-- Idempotent: `on conflict (correlation_id) do nothing` — a client retry (the
-- network call itself can fail and be retried) logs the same row once, not a
-- duplicate per attempt.
--
-- Data minimization / provenance: p_client_context is client-supplied, so it
-- is never merged directly into a shared shape with server-trusted fields —
-- it is nested under its own 'clientContext' key inside a context object
-- whose 'source' key always reads 'client_reported', so nobody reading
-- app_error_log later can mistake it for the richer, server-only context a
-- future server-side logging path might one day write. Callers must not put
-- secrets or account identifiers in p_client_context; this function does not
-- redact it.
--
-- organization_id and actor are resolved from the CALLER's own session, never
-- taken from the client, matching fn_app_raise's own precedent — only
-- correlation_id and error_code are client-supplied, and error_code is
-- checked against the registry before anything is written.
-- ============================================================================
create or replace function admin.fn_record_app_error_log(
  p_correlation_id uuid,
  p_error_code text,
  p_client_context jsonb default '{}'::jsonb
)
returns void
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
begin
  if p_correlation_id is null or p_error_code is null then
    return;
  end if;
  if not exists (select 1 from admin.app_error_code where error_code = p_error_code and status = true) then
    return;
  end if;

  begin
    v_org := admin.fn_caller_organization_id();
  exception when others then
    v_org := null;
  end;

  insert into admin.app_error_log (organization_id, correlation_id, error_code, context, actor)
  values (
    coalesce(v_org, 0),
    p_correlation_id,
    p_error_code,
    jsonb_build_object('source', 'client_reported', 'clientContext', coalesce(p_client_context, '{}'::jsonb)),
    auth.uid()
  )
  on conflict (correlation_id) do nothing;
end;
$function$;

comment on function admin.fn_record_app_error_log is
  'THE persistence path for admin.app_error_log (fn_app_raise itself cannot log — see its own comment). The client calls this directly after catching a raised error, passing back the same correlation_id it parsed from the exception. Idempotent on correlation_id; never raises (a logging failure must not mask the original error); silently no-ops on an unregistered error_code. organization_id/actor are server-derived; only correlation_id, error_code and client_context are caller-supplied.';

-- ============================================================================
-- PART 6 — RLS: deny-all for the API roles. Backend-only tables.
-- ============================================================================
alter table admin.app_error_code enable row level security;
alter table admin.app_error_log enable row level security;
-- No policies on purpose: with RLS enabled and no permissive policy,
-- authenticated/anon see nothing even if a grant slipped through. The grants
-- below are revoked as well — two independent locks.

-- ============================================================================
-- PART 7 — Seed rows.
-- application_id resolved by code, never hardcoded.
-- ============================================================================
with app as (select application_id, application_code from admin.application)
insert into admin.app_error_code
  (error_code, application_id, module, severity, sqlstate_code, user_message, internal_detail, remediation, is_retryable)
select v.code, app.application_id, v.module, v.sev, v.sqlstate, v.msg, v.internal, v.fix, v.retry
from (values
  -- ---------- ROOT (platform / Administration Hub) ----------
  ('ROOT-1001','ROOT','AUTH','error','28000','Your session has expired or you are not signed in.',
    'JWT missing/expired at a SECURITY DEFINER entry point.','Sign in again.',false),
  ('ROOT-1002','ROOT','AUTH','error','28000','You must change your password before continuing.',
    'admin.fn_session_must_change_password() returned true.','Change the password via the prompt, then retry.',false),
  ('ROOT-1003','ROOT','AUTH','error','42501','You do not have permission to do this in the current organization.',
    'admin.fn_has_interface_privilege_in_org returned false for the required interface/privilege.','Ask an administrator for the privilege, or switch organization.',false),
  ('ROOT-2001','ROOT','TENANT','error','42501','The selected record belongs to a different organization.',
    'Cross-tenant reference rejected by a tenant-FK guard.','Pick a record from the active organization.',false),
  ('ROOT-2002','ROOT','TENANT','error','28000','No active organization is selected for this session.',
    'admin.fn_caller_organization_id() returned null.','Select an organization and retry.',false),
  ('ROOT-9001','ROOT','SYSTEM','critical','P0001','Something went wrong on our side. Nothing was saved.',
    'Catch-all; also raised by fn_app_raise for unregistered codes (see context.unknown_code).','Note the correlation id and investigate admin.app_error_log.',true),
  -- ---------- MFIN ----------
  ('MFIN-1004','MFIN','AUTH','error','42501','The preparer cannot approve their own work.',
    'Maker-checker: submitter = reviewer.','A different authorized reviewer must approve.',false),
  ('MFIN-3001','MFIN','VALIDATION','error','23514','A required field is missing.',
    'NOT NULL / empty-trim check failed.','Fill the highlighted field and retry.',false),
  ('MFIN-3002','MFIN','VALIDATION','error','23514','Debits and credits must balance before saving or posting.',
    'sum(debit) <> sum(credit) on a journal.','Correct the lines so the journal balances to the paise.',false),
  ('MFIN-3003','MFIN','VALIDATION','error','23514','The date falls outside an open accounting period.',
    'Period-control check failed.','Use a date in an open period, or reopen the period first.',false),
  ('MFIN-3004','MFIN','VALIDATION','error','23505','This reference number is already in use.',
    'Unique violation on a document reference.','Use a new reference, or open the existing document.',false),
  ('MFIN-4001','MFIN','POSTING','error','23514','This batch is already posted.',
    'Post attempted on a non-draft batch.','Posted batches are immutable; create a new batch for corrections.',false),
  ('MFIN-4002','MFIN','POSTING','error','23514','Posted journals cannot be changed.',
    'Immutability trigger fired (mfin_p2_04).','Correct with a reversal journal via mfin.fn_mfin_reverse_journal.',false),
  ('MFIN-4003','MFIN','POSTING','error','23514','Every journal date must fall inside the batch''s posting range.',
    'Entry date outside [from, through].','Adjust the range or the entry dates.',false),
  ('MFIN-4004','MFIN','POSTING','warning','23505','This request was already processed.',
    'Idempotency replay (client_request_id already seen).','No action needed — the first submission succeeded.',false),
  ('MFIN-5001','MFIN','RECON','error','23514','This reconciliation is locked for review.',
    'Mutation attempted while status is not Draft.','Wait for the review decision, or have it returned to draft.',false),
  ('MFIN-5002','MFIN','RECON','error','23514','A manual match needs one bank line and one book line with exactly the same signed amount.',
    'Amount mismatch on manual match.','Select lines whose amounts agree to the paise, or document an exception.',false),
  ('MFIN-5003','MFIN','RECON','error','23514','Every unmatched bank line needs a disposition and an explanation before submission.',
    'Submit gate: undocumented exceptions remain.','Explain each remaining bank line, then submit.',false),
  ('MFIN-5101','MFIN','IMPORT','error','22023','The statement file could not be read.',
    'Parse failure: bad date/amount/column layout.','Check the column format settings and re-upload.',true),
  ('MFIN-5102','MFIN','IMPORT','error','23505','This statement file was already imported for this bank account.',
    'Unique (bank_account_id, source_file_sha256) hit.','Use Undo last import first if this was intentional.',false),
  ('MFIN-6001','MFIN','REPORT','error','23514','The report date falls outside the fiscal calendar.',
    'As-of/period validation failed.','Choose a date inside a defined fiscal year.',false),
  ('MFIN-7001','MFIN','DOCVAULT','error','23514','This file exceeds the allowed size.',
    'fn_mfin_document_vault_limits() ceiling exceeded.','Upload a smaller file, or raise the configured limit.',false),
  ('MFIN-7002','MFIN','DOCVAULT','error','23514','This file type is not allowed.',
    'Extension/MIME not in the allowlist.','Convert to an accepted format and retry.',false),
  ('MFIN-8001','MFIN','AI','error','42501','This AI action is not available for your role.',
    'Agent tool discovery/recheck failed the interface privilege.','Ask an administrator for the underlying screen privilege.',false),
  ('MFIN-8002','MFIN','AI','warning','P0001','Too many AI requests — please wait a moment.',
    'Rate limit: 30 requests/minute/user.','Retry after a short wait.',true),
  ('MFIN-8003','MFIN','AI','warning','P0001','This AI run hit its processing limit.',
    'Cap: 12 model calls or 15 tool calls per run.','Narrow the question and run again.',true),
  ('MFIN-8005','MFIN','AI','info','P0002','The assistant found no supporting evidence for this question.',
    'Grounding returned zero references; answer withheld by design.','Rephrase, or check the underlying records directly.',false),
  ('MFIN-8006','MFIN','AI','error','23514','AI draft creation requires your explicit confirmation.',
    'Draft-create called without the confirmation token.','Review the draft card and confirm, or cancel.',false),
  ('MFIN-9001','MFIN','SYSTEM','critical','P0001','Something went wrong on our side. Nothing was saved.',
    'MFIN catch-all for unexpected exceptions.','Note the correlation id and investigate admin.app_error_log.',true),
  -- ---------- WFO ----------
  ('WFO-1004','WFO','AUTH','error','42501','The requester cannot approve their own request.',
    'Maker-checker on leave/timesheet/lifecycle approvals.','A different authorized approver must decide.',false),
  ('WFO-3001','WFO','VALIDATION','error','23514','A rejection needs a reason.',
    'Trimmed-non-empty reason check failed.','Enter a short reason and retry.',false),
  ('WFO-9001','WFO','SYSTEM','critical','P0001','Something went wrong on our side. Nothing was saved.',
    'WFO catch-all for unexpected exceptions.','Note the correlation id and investigate admin.app_error_log.',true),
  -- ---------- DRUTHI ----------
  ('DRUTHI-9001','DRUTHI','SYSTEM','critical','P0001','Something went wrong on our side. Nothing was saved.',
    'DRUTHI catch-all for unexpected exceptions.','Note the correlation id and investigate admin.app_error_log.',true)
) as v(code, app_code, module, sev, sqlstate, msg, internal, fix, retry)
join app on app.application_code = v.app_code;

-- ============================================================================
-- PART 8 — Grants, postcheck, reload.
-- ============================================================================
revoke all on admin.app_error_code from public, anon, authenticated;
revoke all on admin.app_error_log from public, anon, authenticated;
revoke all on function admin.fn_app_raise(text, jsonb) from public, anon, authenticated;
revoke all on function admin.fn_admin_guard_app_error_code_prefix() from public, anon, authenticated;

-- fn_record_app_error_log is the one function in this file meant to be called
-- directly by the client (PART 5B) — authenticated gets EXECUTE; public/anon
-- do not.
revoke all on function admin.fn_record_app_error_log(uuid, text, jsonb) from public, anon;
grant execute on function admin.fn_record_app_error_log(uuid, text, jsonb) to authenticated;

do $$
declare v_count int; v_corr uuid := gen_random_uuid();
begin
  select count(*) into v_count from admin.app_error_code;
  if v_count <> 33 then
    raise exception 'Expected exactly 33 seed error codes, found %.', v_count;
  end if;

  -- Negative test: the prefix guard must reject a code filed under the wrong
  -- application. The exception is caught, so the transaction continues.
  begin
    insert into admin.app_error_code (error_code, application_id, module, user_message)
    select 'MFIN-0001', application_id, 'SYSTEM', 'wrong-app probe'
    from admin.application where application_code = 'WFO';
    raise exception 'Prefix guard FAILED: a MFIN- code was accepted under WFO.';
  exception
    when check_violation then null; -- expected: guard rejected it
  end;

  if exists (select 1 from admin.app_error_code where error_code = 'MFIN-0001') then
    raise exception 'Prefix guard probe row unexpectedly persisted.';
  end if;

  -- Positive proof, inside THIS postcheck's own transaction (not a separate
  -- request — this just confirms the function is callable and writes what it
  -- claims; it does not and cannot prove cross-transaction survival here,
  -- since that requires two genuinely separate top-level calls, which the
  -- PGlite regression test exercises instead).
  perform admin.fn_record_app_error_log(v_corr, 'ROOT-9001', '{"probe":true}'::jsonb);
  if not exists (select 1 from admin.app_error_log where correlation_id = v_corr) then
    raise exception 'fn_record_app_error_log postcheck FAILED: no row written for a registered code.';
  end if;
  -- Clean up the probe row so the file's own VERIFY ("expect 0 log rows") still holds.
  delete from admin.app_error_log where correlation_id = v_corr;
end $$;

notify pgrst, 'reload schema';

commit;

-- ============================================================================
-- VERIFY (read-only, run separately after applying)
-- ============================================================================
-- select a.application_code, e.module, count(*)
--   from admin.app_error_code e join admin.application a using (application_id)
--  group by 1, 2 order by 1, 2;
-- select count(*) as log_rows from admin.app_error_log;            -- expect 0
-- select polname from pg_policy where polrelid = 'admin.app_error_code'::regclass;  -- expect none
-- select has_table_privilege('authenticated','admin.app_error_code','select');      -- expect f
-- select has_function_privilege('authenticated','admin.fn_app_raise(text,jsonb)','execute'); -- expect f
-- select has_function_privilege('authenticated','admin.fn_record_app_error_log(uuid,text,jsonb)','execute'); -- expect t (this one IS client-callable, by design)
