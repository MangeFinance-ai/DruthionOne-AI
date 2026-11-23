-- Druthion ATS candidate identity freeze (schema `ats`). APPLIED live 2026-11-16 (project ftvphmlllttgtpmmgzvp); file name keeps _PROPOSED so the harness paths stay stable.
-- Follows 92_ats_rtr_revoke_quota_release_PROPOSED.sql (no dependency on 90-92; it needs only the core schema).
-- 73-79 are never edited. This file adds ONE trigger function and ONE trigger on ats.candidate. No table, column,
-- policy, grant or audit CHECK change; no audit row (see "No override" below).
--
-- THE RULE (owner decision, 2026-11-15 -- change it here if the owner changes it):
--   A candidate's four identity fields -- full_name, email_normalized, phone, linkedin_url -- can no longer be
--   changed once ANY submission of ANY of that candidate's applications
--       has sent_at set          (it was sent to a vendor at some point; still frozen if it is later REJECTED or
--                                 WITHDRAWN -- the vendor already holds that identity)
--    OR has status = 'READY'     (prepared, waiting to be sent).
--   Why READY too: 73's fn_prepare_submission copies candidate.full_name (with candidate_number, current_title,
--   work_authorization, skills, ...) into submission.payload_snapshot at prepare time, and 74's fn_send_submission
--   sends that snapshot. An edit between READY and send would send a stale name. (The owner's wording "has left
--   DRAFT/CANCELLED" cannot be used literally: submission has no CANCELLED status and fn_prepare_submission creates
--   READY directly, never DRAFT.)
--   NOT frozen: no submission at all; only DRAFT submissions; a READY submission that was withdrawn/rejected
--   WITHOUT ever being sent (sent_at is null, status no longer READY) -- its snapshot is dead, so the fields are
--   editable again.
--   Every other candidate column stays editable. Writing the same value back is not a change (IS DISTINCT FROM).
--   Refusal: SQLSTATE 55000, hint ATS_CANDIDATE_IDENTITY_FROZEN, plain-language message.
--
-- How: BEFORE UPDATE row trigger candidate_identity_freeze -> ats.tg_candidate_identity_freeze().
--   * SECURITY DEFINER on purpose: authenticated updates ats.candidate directly (core grant + candidate_update
--     policy), and the trigger must see the candidate's submissions even when the editing user cannot read
--     ats.submission (its read policy needs other interfaces). Tenancy is enforced in the query: only submissions
--     and applications of old.organization_id for old.id are looked at; another organization's rows are irrelevant.
--     search_path = ats, pg_temp; owner postgres; EXECUTE revoked from public, anon, authenticated (a trigger
--     function is not called directly; firing a trigger needs no EXECUTE).
--   * Trigger order: BEFORE triggers on one table fire in NAME order. candidate_identity_freeze sorts before the
--     core candidate_touch (tg_touch_row), so the freeze sees the row exactly as the caller wrote it and a refused
--     update does no further work. The order is not load-bearing for correctness: tg_touch_row changes only
--     updated_at, organization_id, created_at and revision, never an identity field, and this function reads the
--     organization and id from OLD. The VERIFY still pins the order.
--   * It reads submission + candidate_application without locking them. A submission prepared concurrently with a
--     candidate edit is covered from the other side: fn_prepare_submission reads the candidate AFTER locking the
--     application, so it snapshots whichever name is committed. (Not serialized against each other: a name edit
--     that commits between the prepare's candidate read and its commit can still leave a stale snapshot. Flagged.)
--
-- NO OVERRIDE PATH. The trigger applies to every role (authenticated, service_role, postgres). An exception
-- cannot be audited from a trigger on direct DML, so none is offered. A genuine correction after sending needs a
-- deliberate, separately approved change. In particular:
--   * ANONYMIZING a candidate (status ANONYMIZED normally scrubs name/email/phone) is REFUSED once a submission
--     is READY or was ever sent. Owner decision needed before any erasure/retention feature is built.
--   * There is no command today that withdraws a READY (never sent) submission: fn_log_submission_event refuses
--     READY. So a READY freeze can only end by sending (still frozen) -- or by a manual status change.
-- Rollback (rollbacks/93_...): drops the trigger and the function. Idempotent both ways.

begin;

-- 0 preflight --------------------------------------------------------------------------------------------
do $pre$
declare v_missing text;
begin
  if to_regclass('ats.candidate') is null or to_regclass('ats.candidate_application') is null or to_regclass('ats.submission') is null then
    raise exception 'ATS93_PRECONDITION: ats.candidate, ats.candidate_application or ats.submission is missing. Nothing was changed.'
      using errcode = '55000';
  end if;
  select string_agg(x.t || '.' || x.c, ', ') into v_missing
    from (values ('candidate','full_name'), ('candidate','email_normalized'), ('candidate','phone'), ('candidate','linkedin_url'),
                 ('candidate','organization_id'), ('candidate_application','candidate_id'), ('candidate_application','organization_id'),
                 ('submission','application_id'), ('submission','organization_id'), ('submission','sent_at'), ('submission','status')) x(t, c)
   where not exists (select 1 from pg_attribute a where a.attrelid = ('ats.' || x.t)::regclass and a.attname = x.c and a.attnum > 0 and not a.attisdropped);
  if v_missing is not null then
    raise exception 'ATS93_PRECONDITION: missing column(s) %. Nothing was changed.', v_missing using errcode = '55000';
  end if;
  -- The rule names the status literally; refuse if the submission status list no longer has it.
  if not exists (select 1 from pg_constraint where conrelid = 'ats.submission'::regclass and contype = 'c'
                    and pg_get_constraintdef(oid) like '%status = ANY%''READY''::text%') then
    raise exception 'ATS93_PRECONDITION: ats.submission.status no longer allows READY. Nothing was changed.' using errcode = '55000';
  end if;
end $pre$;

-- 1 trigger function ---------------------------------------------------------------------------------------
create or replace function ats.tg_candidate_identity_freeze()
returns trigger language plpgsql security definer set search_path = ats, pg_temp as $$
begin
  if (new.full_name is distinct from old.full_name
      or new.email_normalized is distinct from old.email_normalized
      or new.phone is distinct from old.phone
      or new.linkedin_url is distinct from old.linkedin_url)
     and exists (select 1
                   from ats.candidate_application a
                   join ats.submission s on s.organization_id = a.organization_id and s.application_id = a.id
                  where a.organization_id = old.organization_id and a.candidate_id = old.id
                    and (s.sent_at is not null or s.status = 'READY')) then
    raise exception 'This candidate has a submission that is ready to send or was already sent to a vendor, so the name, email, phone and LinkedIn link can no longer be changed.'
      using errcode = '55000', hint = 'ATS_CANDIDATE_IDENTITY_FROZEN';
  end if;
  return new;
end $$;

alter function ats.tg_candidate_identity_freeze() owner to postgres;
revoke all on function ats.tg_candidate_identity_freeze() from public, anon, authenticated;

-- 2 trigger ------------------------------------------------------------------------------------------------
-- Name chosen to sort BEFORE candidate_touch (see header). Plain BEFORE UPDATE (not UPDATE OF ...): a column list
-- would miss an identity field changed by another BEFORE trigger.
drop trigger if exists candidate_identity_freeze on ats.candidate;
create trigger candidate_identity_freeze before update on ats.candidate
  for each row execute function ats.tg_candidate_identity_freeze();

commit;
