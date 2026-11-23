-- Druthion One / MFin Build Playbook P2 — shared business-error catalogue and error log.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_p2_01_error_catalogue_PROPOSED_rollback.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Playbook gap G8: "No shared business-error catalogue or correlation IDs."
-- Every later MFin phase (P3 onward, and especially the reconciliation engine
-- in P7B) needs a single place that maps a stable code to a plain-language
-- message and a corrective action, and a log that records which org hit which
-- code, when, with what context, under what correlation id — so a support
-- conversation can go "what does MFIN-GEN-002 mean" instead of pasting a raw
-- Postgres exception.
--
-- This migration is additive and creates nothing that competes with an
-- existing table. It does not touch any existing function.
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. The
--    owner reviews it, then applies it by hand in the Supabase SQL Editor
--    against whichever database (dev branch or production) they choose.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight — refuses if mfin.business_error or mfin.operation_log
--           already exist (so it is never silently re-applied over real data).
--   PART 2  mfin.business_error — the catalogue. code / area / message /
--           corrective_action / sqlstate_code / severity / status.
--   PART 3  mfin.operation_log — one row per time a cataloged error fires.
--           Org-scoped, insert-only (no UPDATE/DELETE grant to anyone).
--   PART 4  mfin.fn_mfin_raise(p_error_code, p_context) — looks up the code,
--           writes the log row with a fresh correlation id, then raises the
--           exception with that correlation id in DETAIL and the corrective
--           action in HINT. Internal helper: not granted to authenticated,
--           callable only from other SECURITY DEFINER functions.
--   PART 5  RLS: both tables restricted to the caller's own organization by
--           the same two-restrictive-policy pattern used elsewhere in mfin
--           (active organization + must-change-password guard), plus a
--           permissive SELECT. business_error itself is reference data,
--           readable by any authenticated session, no org scoping.
--   PART 6  Seed rows — three generic codes used immediately by other
--           SECURITY DEFINER functions once they adopt fn_mfin_raise.
--   PART 7  Grants and closing assertions.
--
-- Schema: mfin. Idempotent. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
begin
  if exists (select 1 from information_schema.tables where table_schema = 'mfin' and table_name = 'business_error') then
    raise exception 'mfin.business_error already exists. Refusing to re-run this proposed file blind — check what is there first.';
  end if;
  if exists (select 1 from information_schema.tables where table_schema = 'mfin' and table_name = 'operation_log') then
    raise exception 'mfin.operation_log already exists. Refusing to re-run this proposed file blind — check what is there first.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — The catalogue.
-- ============================================================================
create table mfin.business_error (
  error_code        text primary key,
  area              text not null,
  message           text not null,
  corrective_action text,
  sqlstate_code     char(5) not null default 'P0001',
  severity          text not null default 'ERROR' check (severity in ('ERROR', 'WARNING')),
  status            boolean not null default true,
  created_at        timestamptz not null default now(),
  updated_at        timestamptz not null default now(),
  created_by        uuid,
  updated_by        uuid
);

comment on table mfin.business_error is
  'Stable error codes shown to users and support, each with its own plain-language message and corrective action. Fix G8.';

-- ============================================================================
-- PART 3 — The log.
-- ============================================================================
create table mfin.operation_log (
  id              uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  correlation_id  uuid not null default gen_random_uuid(),
  error_code      text not null references mfin.business_error (error_code),
  context         jsonb not null default '{}'::jsonb,
  occurred_at     timestamptz not null default now(),
  actor           uuid
);

comment on table mfin.operation_log is
  'One row per time a cataloged business error fired. Insert-only via fn_mfin_raise; never updated or deleted.';

create index idx_mfin_operation_log_org_time on mfin.operation_log (organization_id, occurred_at desc);

-- ============================================================================
-- PART 4 — fn_mfin_raise. Internal: not granted to authenticated.
-- ============================================================================
create or replace function mfin.fn_mfin_raise(p_error_code text, p_context jsonb default '{}'::jsonb)
returns void
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_row mfin.business_error;
  v_org bigint;
  v_corr uuid := gen_random_uuid();
begin
  select * into v_row from mfin.business_error where error_code = p_error_code and status = true;
  if v_row.error_code is null then
    raise exception 'Internal: unknown or inactive business error code %.', p_error_code;
  end if;

  begin
    v_org := admin.fn_caller_organization_id();
  exception when others then
    v_org := null;
  end;

  insert into mfin.operation_log (organization_id, correlation_id, error_code, context, actor)
  values (coalesce(v_org, 0), v_corr, p_error_code, p_context, auth.uid());

  raise exception '%', v_row.message
    using
      errcode = v_row.sqlstate_code,
      detail  = 'correlation_id=' || v_corr::text,
      hint    = coalesce(v_row.corrective_action, '');
end;
$function$;

comment on function mfin.fn_mfin_raise is
  'Raises a cataloged business error: logs it to operation_log with a correlation id, then raises with that id in DETAIL and the corrective action in HINT. Call from inside other SECURITY DEFINER functions, not directly.';

-- ============================================================================
-- PART 5 — RLS.
-- ============================================================================
alter table mfin.business_error enable row level security;
alter table mfin.operation_log enable row level security;

create policy mfin_business_error_readable on mfin.business_error
  as permissive for select to authenticated using (true);

create policy mfin_operation_log_active_organization_only on mfin.operation_log
  as restrictive for all to authenticated
  using (organization_id = admin.fn_caller_organization_id());

create policy mfin_operation_log_must_change_password_guard on mfin.operation_log
  as restrictive for all to authenticated
  using (not admin.fn_session_must_change_password());

create policy mfin_operation_log_select on mfin.operation_log
  as permissive for select to authenticated using (true);

-- ============================================================================
-- PART 6 — Seed rows.
-- ============================================================================
insert into mfin.business_error (error_code, area, message, corrective_action, sqlstate_code, severity) values
  ('MFIN-GEN-001', 'GENERAL', 'Something went wrong on our side. Nothing was saved.',
    'Try again. If it keeps happening, note the correlation id shown and contact support.', 'P0001', 'ERROR'),
  ('MFIN-GEN-002', 'GENERAL', 'You do not have permission to do this in the current organization.',
    'Ask an administrator to grant the privilege for this screen, or switch to an organization where you have it.', '42501', 'ERROR'),
  ('MFIN-GEN-003', 'GENERAL', 'One of the values you entered is not valid.',
    'Check the highlighted field and try again.', '22023', 'ERROR');

-- ============================================================================
-- PART 7 — Grants and closing assertions.
-- ============================================================================
revoke all on mfin.business_error from public, anon;
revoke all on mfin.operation_log from public, anon;
grant select on mfin.business_error to authenticated;
grant select on mfin.operation_log to authenticated;

revoke all on function mfin.fn_mfin_raise(text, jsonb) from public, anon, authenticated;

do $$
declare v_count int;
begin
  select count(*) into v_count from mfin.business_error;
  if v_count <> 3 then
    raise exception 'Expected exactly 3 seed error codes, found %.', v_count;
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
