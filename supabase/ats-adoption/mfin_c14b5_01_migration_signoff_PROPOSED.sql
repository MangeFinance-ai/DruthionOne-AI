-- Druthion One / MFin Build Playbook C14b-5 — migration completion, sign-off, the go-live locks, and reopening.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c14b5_01_migration_signoff_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c14b5_01_migration_signoff_VERIFY.sql
-- Rolled-back test: supabase/ats-adoption/mfin_c14b5_01_migration_signoff_TEST.sql
--
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. No business record, no journal.
-- ⚠️ Applies after C14b-4. Adds triggers to mfin.journal_entry, mfin.ar_invoice and mfin.ap_invoice (the locks).
--
-- ============================================================================
-- WHAT (owner decisions 1 and 3; L19)
-- ============================================================================
--   fn_mfin_migration_complete(p)  Completion is always explicit (decision 1), on the live Compare (C14b-4):
--       - every check exactly 0.00 → any user with IMPORT on MFIN_ADM_IMPORT may complete; a note is optional;
--       - any difference → APPROVE on MFIN_ADM_IMPORT and a note are required, and the signer must not be a user who
--         committed an opening-tb, open-ar or open-ap import in that run.
--       The Compare at that moment is stored on the run (completion_compare) as the evidence. MIGRATION_COMPLETED.
--   fn_mfin_migration_reopen(p)    APPROVE on MFIN_ADM_IMPORT and a reason; the run goes back to IN_PROGRESS and the locks
--       lift (decision 3). MIGRATION_REOPENED. Refused while another run of the organization is IN_PROGRESS.
--   The locks (decision 3), for a book whose run is COMPLETED, enforced by triggers so EVERY path is covered (the staged
--   path, the old fn_mfin_import_run, any direct call):
--       - no new opening-balance journal (journal_entry with source_document_type OPENING_BALANCE) for that book;
--       - no reversal of that book's opening journal (setting journal_entry.reversal_journal_entry_id on it);
--       - no opening invoice or bill for that book (ar_invoice / ap_invoice inserted while mfin.import_context is on,
--         which only the import paths set).
--       No period is closed automatically (decision 3).
--   APPROVE on MFIN_ADM_IMPORT for CONTROLLER, FINAD and MFIN_ADMIN where missing (decision 1; additive, ledger 'C14b5').
--   The OWNER keeps R I DL on Import (decision 1): an OWNER can complete a zero-difference run, not sign off differences.
--
-- ============================================================================
-- DECISIONS (flagged)
-- ============================================================================
--   D1  Completion with differences needs APPROVE, not IMPORT: a CONTROLLER holds R DL on Import, no IMPORT, and must be
--       able to sign. Completion without differences needs IMPORT (decision 1). Both need READ on Import, an active app
--       user, the active organization, no password change pending.
--   D2  "Committed in that run" = committed_by of the run's COMMITTED staged jobs of type opening-tb, open-ar, open-ap.
--       Imports made outside the run (or through the old path) do not make their author a committer.
--   D3  The note (with differences) and the reason (reopen) are trimmed, non-empty, at most 2,000 characters.
--   D4  Complete and reopen take expectedVersion (stale → 40001). Completing a COMPLETED run, or reopening an IN_PROGRESS one,
--       is refused (23514) rather than ignored: both are deliberate acts.
--   D5  The lock triggers are named trg_mfin_0_… so they fire before any other trigger on those tables, and refuse with
--       errcode 23514 and a sentence naming the book and how to unlock it.
--   D6  Reopening clears the completion fields on the run; the completed state, its note and its Compare stay in the
--       MIGRATION_COMPLETED audit row, and reopened_* / reopen_count record the reopening.
--
-- Schema: mfin, admin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_missing text;
begin
  if to_regclass('mfin.migration_run') is null then raise exception 'C14b-5 preflight: C14b-4 is not applied. Nothing was changed.'; end if;
  if to_regprocedure('mfin.fn_mfin_migration_complete(jsonb)') is not null then raise exception 'C14b-5 preflight: already applied. Nothing was changed.'; end if;
  if (select pg_get_constraintdef(oid) from pg_constraint where conname = 'migration_run_status_check') is distinct from 'CHECK ((status = ''IN_PROGRESS''::text))' then
    raise exception 'C14b-5 preflight (drift): migration_run_status_check is not C14b-4''s. Nothing was changed.';
  end if;
  select string_agg(x.s || '.' || x.f, ', ') into v_missing
  from (values ('mfin', 'fn_mfin_import_context'), ('mfin', 'fn_mfin_migration_compare_core'), ('mfin', 'fn_mfin_migration_run_for'),
               ('mfin', 'fn_mfin_read_org'), ('admin', 'fn_has_interface_privilege_in_org')) as x(s, f)
  where not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = x.s and p.proname = x.f);
  if v_missing is not null then raise exception 'C14b-5 preflight: function(s) not found: %. Nothing was changed.', v_missing; end if;
  select string_agg(x.code, ', ') into v_missing from unnest(array['CONTROLLER', 'FINAD', 'MFIN_ADMIN']) as x(code)
  where not exists (select 1 from admin.role where role_code::text = x.code);
  if v_missing is not null or not exists (select 1 from admin.privilege where privilege_code::text = 'APPROVE') then
    raise exception 'C14b-5 preflight: role(s) % or privilege APPROVE not found. Nothing was changed.', coalesce(v_missing, '-');
  end if;
  if exists (select 1 from pg_trigger where not tgisinternal and tgname like 'trg_mfin_0_migration_lock%') then
    raise exception 'C14b-5 preflight: migration lock triggers already exist. Nothing was changed.';
  end if;
  perform set_config('c14b5.journal_baseline', (select count(*) from mfin.journal_entry)::text, true);
end $$;

-- ============================================================================
-- PART 2 — The run's completion state.
-- ============================================================================
alter table mfin.migration_run drop constraint migration_run_status_check;
alter table mfin.migration_run
  add constraint migration_run_status_check check (status in ('IN_PROGRESS', 'COMPLETED')),
  add column completed_at timestamptz,
  add column completed_by uuid,
  add column completion_note text check (completion_note is null or length(completion_note) <= 2000),
  add column completion_compare jsonb,
  add column signed_off_with_differences boolean,
  add column reopened_at timestamptz,
  add column reopened_by uuid,
  add column reopen_reason text check (reopen_reason is null or length(reopen_reason) <= 2000),
  add column reopen_count integer not null default 0,
  add constraint chk_mfin_migration_run_completed check (
    (status = 'COMPLETED') = (completed_at is not null and completed_by is not null and completion_compare is not null and signed_off_with_differences is not null));

-- ============================================================================
-- PART 3 — APPROVE on MFIN_ADM_IMPORT for CONTROLLER, FINAD, MFIN_ADMIN (additive, ledgered).
-- ============================================================================
with wanted as (
  select r.role_id, ai.interface_id, p.privilege_id
  from admin.role r cross join admin.privilege p
  join admin.application_interface ai on ai.status = true and ai.interface_code = 'MFIN_ADM_IMPORT'
  join admin.application a on a.application_id = ai.application_id and a.application_code = 'MFIN' and a.status = true
  where r.role_code::text in ('CONTROLLER', 'FINAD', 'MFIN_ADMIN') and p.privilege_code::text = 'APPROVE'),
missing as (select w.* from wanted w where not exists (select 1 from admin.role_interface_privilege rip
            where rip.role_id = w.role_id and rip.interface_id = w.interface_id and rip.privilege_id = w.privilege_id)),
inserted as (insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
             select role_id, interface_id, privilege_id, 'ALLOW', true from missing returning role_id, interface_id, privilege_id)
insert into mfin.migration_grant_ledger (migration_code, role_id, interface_id, privilege_id)
select 'C14b5', role_id, interface_id, privilege_id from inserted;

-- ============================================================================
-- PART 4 — The locks.
-- ============================================================================
create or replace function mfin.fn_mfin_migration_book_locked(p_book uuid)
returns boolean
language sql
stable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
  select exists (select 1 from mfin.migration_run r where r.accounting_book_id = p_book and r.status = 'COMPLETED')
$function$;
revoke all on function mfin.fn_mfin_migration_book_locked(uuid) from public, anon, authenticated;

create or replace function mfin.fn_mfin_guard_migration_lock()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
declare v_book uuid; v_what text;
begin
  if tg_table_name = 'journal_entry' then
    if tg_op = 'INSERT' and new.source_document_type = 'OPENING_BALANCE' then
      v_book := new.accounting_book_id; v_what := 'post opening balances';
    elsif tg_op = 'UPDATE' and old.source_document_type = 'OPENING_BALANCE'
          and new.reversal_journal_entry_id is distinct from old.reversal_journal_entry_id then
      v_book := old.accounting_book_id; v_what := 'reverse the opening journal';
    end if;
  elsif mfin.fn_mfin_import_context() then
    v_book := new.accounting_book_id;
    v_what := case tg_table_name when 'ar_invoice' then 'import opening invoices' else 'import opening bills' end;
  end if;
  if v_book is not null and mfin.fn_mfin_migration_book_locked(v_book) then
    raise exception 'The migration of this book is complete, so nobody can % for it. Reopen the migration run (APPROVE on Import, with a reason) first.', v_what
      using errcode = '23514';
  end if;
  return new;
end;
$function$;
revoke all on function mfin.fn_mfin_guard_migration_lock() from public, anon, authenticated;
create trigger trg_mfin_0_migration_lock_journal before insert or update of reversal_journal_entry_id on mfin.journal_entry
  for each row execute function mfin.fn_mfin_guard_migration_lock();
create trigger trg_mfin_0_migration_lock_ar_invoice before insert on mfin.ar_invoice
  for each row execute function mfin.fn_mfin_guard_migration_lock();
create trigger trg_mfin_0_migration_lock_ap_invoice before insert on mfin.ap_invoice
  for each row execute function mfin.fn_mfin_guard_migration_lock();

-- ============================================================================
-- PART 5 — Complete and reopen.
-- ============================================================================
create or replace function mfin.fn_mfin_migration_complete(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_org bigint; v_actor uuid := auth.uid(); v_run uuid; r record; v_cmp jsonb; v_zero boolean; v_note text;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['runId', 'expectedVersion', 'note'], 'The completion');
  -- Authenticated, active app user, active organization, READ on MFIN_ADM_IMPORT; the deciding privilege follows (D1).
  v_org := mfin.fn_mfin_read_org('MFIN_ADM_IMPORT');
  if admin.fn_session_must_change_password() is true then raise exception 'Password change is required before using this service.' using errcode = '42501'; end if;
  if admin.fn_caller_organization_id() is distinct from v_org then raise exception 'The current session has no organization.' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('mfin.migration_run:' || v_org, 0));
  v_run := mfin.fn_mfin_migration_run_for(nullif(p_payload->>'runId', '')::uuid, v_org, true);
  select * into r from mfin.migration_run where id = v_run;
  if r.status <> 'IN_PROGRESS' then raise exception 'This migration run is already %.', r.status using errcode = '23514'; end if;
  if nullif(p_payload->>'expectedVersion', '') is null or (p_payload->>'expectedVersion')::int <> r.version then
    raise exception 'This run was changed by someone else (version % now, % expected). Reload it.', r.version, coalesce(p_payload->>'expectedVersion', 'none') using errcode = '40001';
  end if;
  v_note := nullif(btrim(coalesce(p_payload->>'note', '')), '');
  if length(v_note) > 2000 then raise exception 'The note is longer than 2,000 characters.' using errcode = '23514'; end if;

  v_cmp := mfin.fn_mfin_migration_compare_core(r.id);
  v_zero := (v_cmp->>'allZero')::boolean;
  if v_zero then
    if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_ADM_IMPORT'], 'IMPORT') then
      raise exception 'Completing a migration needs IMPORT on MFIN_ADM_IMPORT.' using errcode = '42501';
    end if;
  else
    if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_ADM_IMPORT'], 'APPROVE') then
      raise exception 'The Compare shows differences; completing it anyway needs APPROVE on MFIN_ADM_IMPORT.' using errcode = '42501';
    end if;
    if v_note is null then
      raise exception 'The Compare shows differences; say why they are accepted (a note is required).' using errcode = 'null_value_not_allowed';
    end if;
    if exists (select 1 from mfin.import_stage_job j where j.migration_run_id = r.id and j.status = 'COMMITTED'
               and j.import_type in ('opening-tb', 'open-ar', 'open-ap') and j.committed_by = v_actor) then
      raise exception 'You committed opening imports in this run, so you cannot sign off its differences; another approver must.' using errcode = '42501';
    end if;
  end if;

  update mfin.migration_run
     set status = 'COMPLETED', completed_at = now(), completed_by = v_actor, completion_note = v_note, completion_compare = v_cmp,
         signed_off_with_differences = not v_zero, version = version + 1, updated_at = now(), updated_by = v_actor
   where id = r.id;
  perform mfin.fn_mfin_log_audit_event('MIGRATION_COMPLETED', 'migration_run', r.id,
    jsonb_build_object('allZero', v_zero, 'signedOffWithDifferences', not v_zero, 'note', v_note, 'compare', v_cmp));
  return jsonb_build_object('outcome', 'COMPLETED', 'allZero', v_zero) || mfin.fn_mfin_migration_run_json(r.id);
end;
$function$;

create or replace function mfin.fn_mfin_migration_reopen(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_org bigint; v_actor uuid := auth.uid(); v_run uuid; r record; v_reason text;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['runId', 'expectedVersion', 'reason'], 'The reopen request');
  -- Authenticated, active app user, active organization, APPROVE on MFIN_ADM_IMPORT (decision 3).
  v_org := mfin.fn_mfin_write_org('MFIN_ADM_IMPORT', 'APPROVE');
  if admin.fn_session_must_change_password() is true then raise exception 'Password change is required before using this service.' using errcode = '42501'; end if;
  if admin.fn_caller_organization_id() is distinct from v_org then raise exception 'The current session has no organization.' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('mfin.migration_run:' || v_org, 0));
  v_run := mfin.fn_mfin_migration_run_for(nullif(p_payload->>'runId', '')::uuid, v_org, true);
  select * into r from mfin.migration_run where id = v_run;
  if r.status <> 'COMPLETED' then raise exception 'This migration run is %, not completed.', r.status using errcode = '23514'; end if;
  if nullif(p_payload->>'expectedVersion', '') is null or (p_payload->>'expectedVersion')::int <> r.version then
    raise exception 'This run was changed by someone else (version % now, % expected). Reload it.', r.version, coalesce(p_payload->>'expectedVersion', 'none') using errcode = '40001';
  end if;
  v_reason := nullif(btrim(coalesce(p_payload->>'reason', '')), '');
  if v_reason is null then raise exception 'A reason is required to reopen a completed migration.' using errcode = 'null_value_not_allowed'; end if;
  if length(v_reason) > 2000 then raise exception 'The reason is longer than 2,000 characters.' using errcode = '23514'; end if;
  if exists (select 1 from mfin.migration_run where organization_id = v_org and status = 'IN_PROGRESS') then
    raise exception 'Another migration run is in progress in this organization; complete it first.' using errcode = '23505';
  end if;
  update mfin.migration_run
     set status = 'IN_PROGRESS', completed_at = null, completed_by = null, completion_note = null, completion_compare = null, signed_off_with_differences = null,
         reopened_at = now(), reopened_by = v_actor, reopen_reason = v_reason, reopen_count = reopen_count + 1,
         version = version + 1, updated_at = now(), updated_by = v_actor
   where id = r.id;
  perform mfin.fn_mfin_log_audit_event('MIGRATION_REOPENED', 'migration_run', r.id,
    jsonb_build_object('reason', v_reason, 'previouslyCompletedBy', r.completed_by, 'previouslyCompletedAt', r.completed_at));
  return jsonb_build_object('outcome', 'REOPENED') || mfin.fn_mfin_migration_run_json(r.id);
end;
$function$;

comment on function mfin.fn_mfin_migration_complete(jsonb) is
  'C14b-5: complete a migration run on the live Compare: exactly 0.00 → IMPORT; differences → APPROVE, a note, and a signer who committed no opening import in the run. Locks the book. MIGRATION_COMPLETED.';
comment on function mfin.fn_mfin_migration_reopen(jsonb) is 'C14b-5: reopen a completed migration run (APPROVE, reason); lifts the locks. MIGRATION_REOPENED.';
revoke all on function mfin.fn_mfin_migration_complete(jsonb), mfin.fn_mfin_migration_reopen(jsonb) from public, anon;
grant execute on function mfin.fn_mfin_migration_complete(jsonb), mfin.fn_mfin_migration_reopen(jsonb) to authenticated;

-- ============================================================================
-- PART 6 — Closing assertions.
-- ============================================================================
do $$
declare v_bad text;
begin
  if (select count(*) from mfin.journal_entry)::text <> current_setting('c14b5.journal_baseline') then raise exception 'Journal tables changed during C14b-5.'; end if;
  if (select count(*) from pg_trigger where not tgisinternal and tgname like 'trg_mfin_0_migration_lock%') <> 3 then raise exception 'Expected the three lock triggers.'; end if;
  select string_agg(p.proname, ', ') into v_bad
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin' and p.proname in ('fn_mfin_migration_complete', 'fn_mfin_migration_reopen', 'fn_mfin_migration_book_locked', 'fn_mfin_guard_migration_lock')
    and (not p.prosecdef or not exists (select 1 from unnest(p.proconfig) c where c like 'search_path=%') or has_function_privilege('anon', p.oid, 'execute')
         or has_function_privilege('authenticated', p.oid, 'execute') <> (p.proname in ('fn_mfin_migration_complete', 'fn_mfin_migration_reopen')));
  if v_bad is not null then raise exception 'Function attributes or execute grants are wrong on: %.', v_bad; end if;
  select string_agg(r.role_code::text, ', ') into v_bad
  from admin.role r cross join admin.application_interface ai
  where r.role_code::text in ('CONTROLLER', 'FINAD', 'MFIN_ADMIN') and ai.interface_code = 'MFIN_ADM_IMPORT' and ai.status
    and not exists (select 1 from admin.role_interface_privilege rip join admin.privilege p on p.privilege_id = rip.privilege_id
                    where rip.role_id = r.role_id and rip.interface_id = ai.interface_id and p.privilege_code::text = 'APPROVE' and rip.status and rip.effect = 'ALLOW');
  if v_bad is not null then raise exception 'APPROVE on MFIN_ADM_IMPORT is missing for: %.', v_bad; end if;
  if exists (select 1 from mfin.migration_grant_ledger g join admin.role r on r.role_id = g.role_id where g.migration_code = 'C14b5' and r.role_code::text = 'OWNER') then
    raise exception 'C14b-5 granted something to OWNER.';
  end if;
  raise notice 'C14b-5 applied: completion and sign-off, reopen, three lock triggers, % new APPROVE grant(s) on MFIN_ADM_IMPORT.',
    (select count(*) from mfin.migration_grant_ledger where migration_code = 'C14b5');
end $$;

notify pgrst, 'reload schema';

commit;
