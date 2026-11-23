-- Druthion One / MFin Build Playbook P2 — business audit trail.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_p2_02_audit_event_PROPOSED_rollback.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Distinct from mfin.operation_log (mfin_p2_01, which records a cataloged
-- ERROR). mfin.audit_event records a business-significant action that
-- succeeded — who did what, to which record, when — independent of whether
-- anything went wrong. Later phases write to it from inside their own
-- SECURITY DEFINER functions (e.g. P7B's reconciliation submit/approve,
-- P6's batch review sign-off). This migration only creates the table and the
-- logging function; no existing function is changed to call it yet — that is
-- each later phase's own job, reviewed in its own proposed file.
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight — refuses if mfin.audit_event already exists.
--   PART 2  mfin.audit_event — insert-only (no UPDATE/DELETE grant to anyone,
--           including the table owner's default role grants).
--   PART 3  mfin.fn_mfin_log_audit_event(...) — internal helper, not granted
--           to authenticated; other SECURITY DEFINER functions call it
--           directly once they adopt it.
--   PART 4  RLS: same two-restrictive-policy + permissive-select pattern as
--           mfin_p2_01.
--   PART 5  Grants and closing assertions.
--
-- Schema: mfin. Idempotent. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
begin
  if exists (select 1 from information_schema.tables where table_schema = 'mfin' and table_name = 'audit_event') then
    raise exception 'mfin.audit_event already exists. Refusing to re-run this proposed file blind — check what is there first.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — The table.
-- ============================================================================
create table mfin.audit_event (
  id              uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  event_type      text not null,
  entity_type     text not null,
  entity_id       uuid,
  actor           uuid,
  occurred_at     timestamptz not null default now(),
  detail          jsonb not null default '{}'::jsonb
);

comment on table mfin.audit_event is
  'Insert-only business audit trail: who did what, to which record, when. Written only via fn_mfin_log_audit_event from inside other SECURITY DEFINER functions.';

create index idx_mfin_audit_event_org_time on mfin.audit_event (organization_id, occurred_at desc);
create index idx_mfin_audit_event_entity on mfin.audit_event (entity_type, entity_id);

-- ============================================================================
-- PART 3 — Logging helper. Internal: not granted to authenticated.
-- ============================================================================
create or replace function mfin.fn_mfin_log_audit_event(
  p_event_type  text,
  p_entity_type text,
  p_entity_id   uuid,
  p_detail      jsonb default '{}'::jsonb
)
returns uuid
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_id uuid;
begin
  v_org := admin.fn_caller_organization_id();
  if v_org is null then
    raise exception 'Internal: fn_mfin_log_audit_event called with no caller organization.';
  end if;

  insert into mfin.audit_event (organization_id, event_type, entity_type, entity_id, actor, detail)
  values (v_org, p_event_type, p_entity_type, p_entity_id, auth.uid(), p_detail)
  returning id into v_id;

  return v_id;
end;
$function$;

comment on function mfin.fn_mfin_log_audit_event is
  'Writes one audit_event row for the calling organization. Call from inside other SECURITY DEFINER functions after a business action succeeds.';

-- ============================================================================
-- PART 4 — RLS.
-- ============================================================================
alter table mfin.audit_event enable row level security;

create policy mfin_audit_event_active_organization_only on mfin.audit_event
  as restrictive for all to authenticated
  using (organization_id = admin.fn_caller_organization_id());

create policy mfin_audit_event_must_change_password_guard on mfin.audit_event
  as restrictive for all to authenticated
  using (not admin.fn_session_must_change_password());

create policy mfin_audit_event_select on mfin.audit_event
  as permissive for select to authenticated using (true);

-- ============================================================================
-- PART 5 — Grants and closing assertions.
-- ============================================================================
revoke all on mfin.audit_event from public, anon;
grant select on mfin.audit_event to authenticated;

revoke all on function mfin.fn_mfin_log_audit_event(text, text, uuid, jsonb) from public, anon, authenticated;

do $$
declare v_count int;
begin
  select count(*) into v_count from mfin.audit_event;
  if v_count <> 0 then
    raise exception 'Expected an empty audit_event table immediately after creation, found % rows.', v_count;
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
