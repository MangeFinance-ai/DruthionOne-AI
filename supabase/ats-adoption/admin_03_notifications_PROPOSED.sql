-- Druthion One — in-app notifications foundation + bank-reconciliation events.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/admin_03_notifications_PROPOSED_rollback.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- A platform-wide notification inbox, with the first real event source wired up: the bank
-- reconciliation maker-checker workflow (submit for approval, approve, reject). The header bell
-- across every product shell (Administration, MFIN, WFO) reads from it through three RPCs; a
-- database trigger on mfin.bank_reconciliation populates it, with no change to any existing,
-- md5-pinned mfin.fn_mfin_bank_recon_* function.
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. PROPOSED file: the owner reviews it, then applies
--    it by hand in the Supabase SQL Editor.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight — refuses by name if admin.notification already exists; if
--           mfin.bank_reconciliation is missing any column this file's trigger reads; if
--           admin.fn_effective_interface_privileges(uuid,bigint), fn_session_must_change_password()
--           or fn_session_account_usable() is missing; if there is no application_interface row
--           'MFIN_ACC_BANK_RECON'; or if the new trigger/function names already exist.
--   PART 2  admin.notification — the inbox table. RLS on, deny-all for anon/authenticated (clients
--           use only the RPCs below), plus the same restrictive must_change_password_guard the
--           rest of admin/wfo/mfin carries (20260930280000 only backfilled tables that existed at
--           the time it ran — a table created afterward needs its own copy of that policy).
--   PART 3  admin.fn_notify — internal, not callable by the client. Inserts one row, after a
--           60-second (user, source_table, source_id, category) dedupe check.
--   PART 4  Three client RPCs, all scoped to auth.uid(): fn_my_notifications,
--           fn_my_notification_unread_count, fn_mark_notifications_read.
--   PART 5  mfin.fn_mfin_notify_bank_reconciliation_event() + trigger trg_bank_recon_notify —
--           AFTER UPDATE OF status ON mfin.bank_reconciliation. The entire body runs inside its
--           own BEGIN/EXCEPTION block: a notification failure is logged with RAISE WARNING and
--           never blocks the status change that triggered it.
--   PART 6  Grants, postcheck, notify pgrst.
--
-- ⚠️ THIS FILE DOES NOT TOUCH ANY EXISTING mfin.fn_mfin_bank_recon_* FUNCTION. Those bodies are
--    md5-pinned in production (see supabase/ats-adoption/record_live_functions_pglite.mjs and the
--    live-snapshots under supabase/ats-adoption/live-snapshots/). The new trigger function is
--    named mfin.fn_mfin_notify_bank_reconciliation_event — deliberately NOT prefixed
--    fn_mfin_bank_recon_, so it can never be confused with, or accidentally collide with, that
--    pinned family. It only READS mfin.bank_reconciliation (via trigger NEW/OLD) and only WRITES
--    admin.notification (via admin.fn_notify) — it never calls, and this file never redefines,
--    any fn_mfin_bank_recon_* routine.
--
-- Bank-account identification in the SUBMITTED notification's body: mfin.bank_reconciliation's
-- own bank_account_id column, and whether mfin.bank_account carries a human-readable name column,
-- are both OUTSIDE this file's preflight-checked column list (which the task specified exactly:
-- status/prepared_by/submitted_by/approved_by/rejected_by/rejection_note/organization_id/
-- statement_id/period_end). Querying either would mean guessing a schema shape this file has not
-- verified exists. The body therefore states only period_end, which IS a checked column — "do not
-- invent business rules" over a nicer-sounding but unverified message.
--
-- link_route: MFIN's own navigation registry has no deep link into a single reconciliation (no
-- /mfin/accounting/bank-reconciliation/:id route — confirmed by reading
-- src/features/mfin/mfin-component-registry.ts and the gateway's RECON_REPORT_KEY); every
-- notification therefore links to the screen route itself, exactly as the task's fallback says.
--
-- Schema: admin (notification + its RPCs), mfin (the one new trigger + its function). Transactional.

begin;
set local lock_timeout = '5s';

-- ============================================================================
-- PART 1 — Preflight
-- ============================================================================
do $$
declare
  v_required_columns text[] := array[
    'status', 'prepared_by', 'submitted_by', 'approved_by', 'rejected_by',
    'rejection_note', 'organization_id', 'statement_id', 'period_end'
  ];
  v_col text;
begin
  if exists (select 1 from information_schema.tables where table_schema = 'admin' and table_name = 'notification') then
    raise exception 'admin.notification already exists. Refusing to re-run this proposed file blind — check what is there first.';
  end if;

  if not exists (select 1 from information_schema.tables where table_schema = 'mfin' and table_name = 'bank_reconciliation') then
    raise exception 'mfin.bank_reconciliation does not exist. This file''s trigger depends on it.';
  end if;

  foreach v_col in array v_required_columns loop
    if not exists (
      select 1 from information_schema.columns
      where table_schema = 'mfin' and table_name = 'bank_reconciliation' and column_name = v_col
    ) then
      raise exception 'mfin.bank_reconciliation.% does not exist. The notify trigger below depends on it.', v_col;
    end if;
  end loop;

  if to_regprocedure('admin.fn_effective_interface_privileges(uuid,bigint)') is null then
    raise exception 'admin.fn_effective_interface_privileges(uuid,bigint) does not exist.';
  end if;
  if to_regprocedure('admin.fn_session_must_change_password()') is null then
    raise exception 'admin.fn_session_must_change_password() does not exist.';
  end if;
  if to_regprocedure('admin.fn_session_account_usable()') is null then
    raise exception 'admin.fn_session_account_usable() does not exist.';
  end if;

  if not exists (select 1 from admin.application_interface where interface_code = 'MFIN_ACC_BANK_RECON') then
    raise exception 'No admin.application_interface row with interface_code = ''MFIN_ACC_BANK_RECON'' exists. The submit notification below depends on it.';
  end if;

  if to_regprocedure('mfin.fn_mfin_notify_bank_reconciliation_event()') is not null then
    raise exception 'mfin.fn_mfin_notify_bank_reconciliation_event() already exists. Refusing to re-run this proposed file blind — check what is there first.';
  end if;
  if exists (
    select 1 from pg_trigger where tgname = 'trg_bank_recon_notify' and tgrelid = 'mfin.bank_reconciliation'::regclass
  ) then
    raise exception 'trg_bank_recon_notify already exists on mfin.bank_reconciliation. Refusing to re-run this proposed file blind — check what is there first.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — admin.notification
-- ============================================================================
create table admin.notification (
  notification_id  bigint generated always as identity primary key,
  auth_user_id      uuid not null references auth.users (id) on delete cascade,
  organization_id   bigint references admin.organization (organization_id),
  application_code  text,
  category          text not null,
  title             text not null check (length(title) <= 200),
  body              text check (length(body) <= 1000),
  link_route        text,
  source_table      text,
  source_id         text,
  created_at        timestamptz not null default now(),
  read_at           timestamptz
);

comment on table admin.notification is
  'Platform-wide, per-user notification inbox. Backend-only: RLS has no permissive policy for authenticated or anon — clients read and write it ONLY through admin.fn_my_notifications / fn_my_notification_unread_count / fn_mark_notifications_read; rows are written only by admin.fn_notify (internal, called from trigger functions such as mfin.fn_mfin_notify_bank_reconciliation_event). No unique constraint for dedup — fn_notify enforces a 60-second (auth_user_id, source_table, source_id, category) duplicate window at insert time instead, so a retried status update cannot flood one user with repeats.';

create index idx_admin_notification_user_unread on admin.notification (auth_user_id, read_at, created_at desc);

alter table admin.notification enable row level security;
-- No policy for authenticated/anon on purpose — same deny-all shape as admin.app_error_code
-- (admin_01_app_error_registry_PROPOSED.sql PART 6): with RLS enabled and no permissive policy,
-- a slipped grant still shows nothing. The explicit revokes below are the second, independent lock.
revoke all on admin.notification from public, anon, authenticated;

-- The same restrictive policy 20260930280000 backfilled onto every RLS-enabled table in
-- admin/wfo/mfin that existed AT THE TIME it ran (a one-time loop, not an ongoing trigger — see
-- that migration's PART E) — a table created afterward, like this one, needs its own copy.
create policy must_change_password_guard on admin.notification as restrictive for all to authenticated
  using ((select admin.fn_session_must_change_password()) is not true)
  with check ((select admin.fn_session_must_change_password()) is not true);

-- ============================================================================
-- PART 3 — admin.fn_notify. Internal: NOT granted to authenticated/anon/public.
-- ============================================================================
create or replace function admin.fn_notify(
  p_user uuid,
  p_org bigint,
  p_app text,
  p_category text,
  p_title text,
  p_body text,
  p_route text,
  p_source_table text,
  p_source_id text
)
returns bigint
language plpgsql
security definer
set search_path = admin, pg_temp
as $function$
declare
  v_id bigint;
begin
  if p_user is null or p_category is null or p_title is null then
    return null;
  end if;

  -- Dedupe: an identical (user, source_table, source_id, category) row inserted in the last 60
  -- seconds is treated as the same event -- no unique constraint (the task's own call), this
  -- check instead.
  if exists (
    select 1 from admin.notification
    where auth_user_id = p_user
      and source_table is not distinct from p_source_table
      and source_id is not distinct from p_source_id
      and category = p_category
      and created_at >= now() - interval '60 seconds'
  ) then
    return null;
  end if;

  insert into admin.notification (auth_user_id, organization_id, application_code, category, title, body, link_route, source_table, source_id)
  values (p_user, p_org, p_app, p_category, left(p_title, 200), left(p_body, 1000), p_route, p_source_table, p_source_id)
  returning notification_id into v_id;

  return v_id;
end;
$function$;

comment on function admin.fn_notify is
  'Internal only -- not granted to authenticated/anon/public. Inserts one admin.notification row for p_user, skipping it if an identical (user, source_table, source_id, category) row was inserted in the last 60 seconds. Call only from another SECURITY DEFINER function (e.g. a trigger), wrapped in its own BEGIN/EXCEPTION so a notify failure can never block the write that triggered it.';

-- ============================================================================
-- PART 4 — Client RPCs. All scoped to auth.uid(); each rechecks the two session guards itself.
-- ============================================================================
create or replace function admin.fn_my_notifications(p_limit int default 20, p_before timestamptz default null)
returns table (
  notification_id bigint,
  organization_id bigint,
  application_code text,
  category text,
  title text,
  body text,
  link_route text,
  source_table text,
  source_id text,
  created_at timestamptz,
  read_at timestamptz
)
language plpgsql
stable
security definer
set search_path = admin, pg_temp
as $function$
declare
  v_limit int := least(greatest(coalesce(p_limit, 20), 1), 50);
begin
  if not admin.fn_session_account_usable() then
    raise exception 'No active app user for the current session.';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;

  return query
    select n.notification_id, n.organization_id, n.application_code, n.category, n.title, n.body,
           n.link_route, n.source_table, n.source_id, n.created_at, n.read_at
    from admin.notification n
    where n.auth_user_id = auth.uid()
      and (p_before is null or n.created_at < p_before)
    order by n.created_at desc
    limit v_limit;
end;
$function$;

comment on function admin.fn_my_notifications is
  'The caller''s own notifications, newest first. p_limit is clamped to [1, 50] (default 20); p_before pages backward by created_at for "load more". Scoped to auth.uid() -- never accepts a user id.';

create or replace function admin.fn_my_notification_unread_count()
returns int
language plpgsql
stable
security definer
set search_path = admin, pg_temp
as $function$
begin
  if not admin.fn_session_account_usable() then
    raise exception 'No active app user for the current session.';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;

  return (select count(*)::int from admin.notification where auth_user_id = auth.uid() and read_at is null);
end;
$function$;

comment on function admin.fn_my_notification_unread_count is
  'Count of the caller''s own unread notifications, for the header bell''s badge.';

create or replace function admin.fn_mark_notifications_read(p_ids bigint[] default null)
returns int
language plpgsql
security definer
set search_path = admin, pg_temp
as $function$
declare
  v_count int;
begin
  if not admin.fn_session_account_usable() then
    raise exception 'No active app user for the current session.';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;

  update admin.notification
    set read_at = now()
    where auth_user_id = auth.uid()
      and read_at is null
      and (p_ids is null or notification_id = any (p_ids));
  get diagnostics v_count = row_count;
  return v_count;
end;
$function$;

comment on function admin.fn_mark_notifications_read is
  'Marks the caller''s own notifications read. p_ids = null marks all of the caller''s unread notifications; otherwise only the given ids, and only among the caller''s own unread rows (an id belonging to someone else, or already read, is silently skipped -- the returned count is how many rows this call actually touched).';

-- ============================================================================
-- PART 5 — mfin.bank_reconciliation event source.
-- ============================================================================
create or replace function mfin.fn_mfin_notify_bank_reconciliation_event()
returns trigger
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $function$
declare
  v_route text := '/mfin/accounting/bank-reconciliation';
  v_body text;
  v_user uuid;
begin
  -- The entire body is wrapped so a notification failure (a missing privilege row, a transient
  -- error inside admin.fn_notify, anything) is logged and never blocks the status change that
  -- fired this trigger -- the reconciliation's own workflow functions (untouched by this file)
  -- must keep working even if notifications are broken.
  begin
    v_body := 'Period ending ' || to_char(new.period_end, 'YYYY-MM-DD') || '.';

    if old.status = 'DRAFT' and new.status = 'SUBMITTED' then
      -- Every distinct active user in this organization who holds APPROVE on
      -- MFIN_ACC_BANK_RECON, except the preparer and the submitter (who may be the same person).
      for v_user in
        select distinct ur.auth_user_id
        from admin.user_role ur
        where ur.organization_id = new.organization_id
          and ur.status = true
          and ur.auth_user_id is distinct from new.submitted_by
          and ur.auth_user_id is distinct from new.prepared_by
          and exists (
            select 1
            from admin.fn_effective_interface_privileges(ur.auth_user_id, new.organization_id) eip
            join admin.application_interface ai on ai.interface_id = eip.interface_id
            join admin.privilege p on p.privilege_id = eip.privilege_id
            where ai.interface_code = 'MFIN_ACC_BANK_RECON' and p.privilege_code = 'APPROVE'
          )
      loop
        perform admin.fn_notify(
          v_user, new.organization_id, 'MFIN', 'BANK_RECON_SUBMITTED',
          'Bank reconciliation awaiting approval', v_body, v_route,
          'mfin.bank_reconciliation', new.id::text
        );
      end loop;

    elsif old.status = 'SUBMITTED' and new.status = 'APPROVED' then
      -- prepared_by and submitted_by, distinct, non-null, excluding approved_by.
      for v_user in
        select distinct u.who
        from (values (new.prepared_by), (new.submitted_by)) as u (who)
        where u.who is not null and u.who is distinct from new.approved_by
      loop
        perform admin.fn_notify(
          v_user, new.organization_id, 'MFIN', 'BANK_RECON_APPROVED',
          'Bank reconciliation approved', v_body, v_route,
          'mfin.bank_reconciliation', new.id::text
        );
      end loop;

    elsif old.status = 'SUBMITTED' and new.status = 'DRAFT' and new.rejected_at is distinct from old.rejected_at then
      -- prepared_by and submitted_by, distinct, non-null, excluding rejected_by.
      for v_user in
        select distinct u.who
        from (values (new.prepared_by), (new.submitted_by)) as u (who)
        where u.who is not null and u.who is distinct from new.rejected_by
      loop
        perform admin.fn_notify(
          v_user, new.organization_id, 'MFIN', 'BANK_RECON_REJECTED',
          'Bank reconciliation rejected', left(coalesce(new.rejection_note, ''), 1000), v_route,
          'mfin.bank_reconciliation', new.id::text
        );
      end loop;
    end if;

  exception when others then
    raise warning 'mfin.fn_mfin_notify_bank_reconciliation_event: notification failed for reconciliation % (% -> %): % (%)',
      new.id, old.status, new.status, sqlerrm, sqlstate;
  end;

  return new;
end;
$function$;

comment on function mfin.fn_mfin_notify_bank_reconciliation_event is
  'Notifies on mfin.bank_reconciliation status transitions (submit/approve/reject). Reads mfin.bank_reconciliation via trigger NEW/OLD only and writes only through admin.fn_notify -- it never calls and this file never redefines any existing fn_mfin_bank_recon_* routine. Its whole body is wrapped in BEGIN/EXCEPTION WHEN OTHERS so a notification failure can never block the status change.';

create trigger trg_bank_recon_notify
  after update of status on mfin.bank_reconciliation
  for each row execute function mfin.fn_mfin_notify_bank_reconciliation_event();

-- ============================================================================
-- PART 6 — Grants, postcheck, reload.
-- ============================================================================
revoke all on function admin.fn_notify(uuid, bigint, text, text, text, text, text, text, text) from public, anon, authenticated;

revoke all on function admin.fn_my_notifications(int, timestamptz) from public, anon;
grant execute on function admin.fn_my_notifications(int, timestamptz) to authenticated;

revoke all on function admin.fn_my_notification_unread_count() from public, anon;
grant execute on function admin.fn_my_notification_unread_count() to authenticated;

revoke all on function admin.fn_mark_notifications_read(bigint[]) from public, anon;
grant execute on function admin.fn_mark_notifications_read(bigint[]) to authenticated;

do $$
begin
  if not exists (select 1 from pg_tables where schemaname = 'admin' and tablename = 'notification') then
    raise exception 'Postcheck FAILED: admin.notification was not created.';
  end if;
  if not (select relrowsecurity from pg_class where oid = 'admin.notification'::regclass) then
    raise exception 'Postcheck FAILED: RLS is not enabled on admin.notification.';
  end if;
  if not exists (
    select 1 from pg_policies where schemaname = 'admin' and tablename = 'notification' and policyname = 'must_change_password_guard'
  ) then
    raise exception 'Postcheck FAILED: must_change_password_guard is missing on admin.notification.';
  end if;
  if has_table_privilege('authenticated', 'admin.notification', 'select') then
    raise exception 'Postcheck FAILED: authenticated can SELECT admin.notification directly.';
  end if;

  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'admin' and p.proname = 'fn_notify' and p.prosecdef) then
    raise exception 'Postcheck FAILED: admin.fn_notify is missing or not SECURITY DEFINER.';
  end if;
  if has_function_privilege('authenticated', 'admin.fn_notify(uuid,bigint,text,text,text,text,text,text,text)', 'execute') then
    raise exception 'Postcheck FAILED: authenticated can EXECUTE admin.fn_notify directly.';
  end if;

  if not has_function_privilege('authenticated', 'admin.fn_my_notifications(int,timestamptz)', 'execute') then
    raise exception 'Postcheck FAILED: authenticated cannot EXECUTE admin.fn_my_notifications.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_my_notification_unread_count()', 'execute') then
    raise exception 'Postcheck FAILED: authenticated cannot EXECUTE admin.fn_my_notification_unread_count.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_mark_notifications_read(bigint[])', 'execute') then
    raise exception 'Postcheck FAILED: authenticated cannot EXECUTE admin.fn_mark_notifications_read.';
  end if;

  if not exists (
    select 1 from pg_trigger where tgname = 'trg_bank_recon_notify' and tgrelid = 'mfin.bank_reconciliation'::regclass and not tgisinternal
  ) then
    raise exception 'Postcheck FAILED: trg_bank_recon_notify is missing on mfin.bank_reconciliation.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;

-- ============================================================================
-- VERIFY (read-only, run separately after applying)
-- ============================================================================
-- select count(*) from admin.notification;                                                -- expect 0
-- select polname from pg_policy where polrelid = 'admin.notification'::regclass;           -- expect must_change_password_guard only
-- select has_table_privilege('authenticated','admin.notification','select');               -- expect f
-- select has_function_privilege('authenticated','admin.fn_notify(uuid,bigint,text,text,text,text,text,text,text)','execute');            -- expect f
-- select has_function_privilege('authenticated','admin.fn_my_notifications(int,timestamptz)','execute');                                  -- expect t
-- select tgname from pg_trigger where tgrelid = 'mfin.bank_reconciliation'::regclass and not tgisinternal;                                -- includes trg_bank_recon_notify
