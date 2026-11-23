-- Druthion One / MFin Build Playbook P6 — journal batch review (append-only sign-off).
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_p6_01_posting_batch_review_PROPOSED_rollback.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- P6's prompt: a review/sign-off layer over the system-created posting_batch
-- rows, with NO change to posting_batch or any journal. Confirmed read-only
-- against production: posting_batch has exactly the shape the prompt
-- describes (one row per book/day/module, status_code POSTED); no review
-- table exists; fn_mfin_list_posting_batches/fn_mfin_get_posting_batch are
-- read-only and untouched by this file.
--
-- Maker-checker rule, exactly as specified: the reviewer must hold APPROVE on
-- MFIN_ACC_BATCH, and must NOT be the creator of every journal in the batch.
-- Learned from mfin_p2_04 (G2): grants alone don't guarantee immutability, so
-- posting_batch_review also gets a trigger blocking UPDATE/DELETE outright,
-- not just a lack of grants.
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight — refuses if mfin.posting_batch_review or
--           v_posting_batch_totals already exist.
--   PART 2  mfin.posting_batch_review — append-only. batch_id, organization_id,
--           outcome (REVIEWED/FLAGGED), note (required when FLAGGED),
--           reviewed_by, reviewed_at, rule_applied (records exactly which
--           maker-checker rule was checked, for audit — "reviewer_not_sole_creator"
--           today; a future rule gets its own name, not a reused one).
--   PART 3  Immutability trigger — blocks every UPDATE/DELETE unconditionally
--           (there is no legitimate exception, unlike journal_entry's
--           reversal-linking case).
--   PART 4  mfin.fn_mfin_review_posting_batch(p_batch_id, p_outcome, p_note) —
--           privilege-checked via fn_mfin_write_org on MFIN_ACC_BATCH/APPROVE,
--           then blocks if the caller is the created_by of every ACTIVE
--           journal_entry row in the batch, else inserts the review row.
--   PART 5  v_posting_batch_totals — journal count, total debit, total
--           credit, difference, the batch's accounting period status, and
--           the latest review outcome (if any) per batch.
--   PART 6  Grants and closing assertions.
--
-- Schema: mfin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
begin
  if exists (select 1 from information_schema.tables where table_schema = 'mfin' and table_name = 'posting_batch_review') then
    raise exception 'mfin.posting_batch_review already exists. Nothing was changed.';
  end if;
  if exists (select 1 from information_schema.views where table_schema = 'mfin' and table_name = 'v_posting_batch_totals') then
    raise exception 'mfin.v_posting_batch_totals already exists. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — The table.
-- ============================================================================
create table mfin.posting_batch_review (
  id              uuid primary key default gen_random_uuid(),
  batch_id        uuid not null references mfin.posting_batch (id),
  organization_id bigint not null,
  outcome         text not null check (outcome in ('REVIEWED', 'FLAGGED')),
  note            text,
  rule_applied    text not null,
  reviewed_by     uuid not null,
  reviewed_at     timestamptz not null default now(),
  constraint chk_posting_batch_review_flagged_note check (outcome <> 'FLAGGED' or coalesce(btrim(note), '') <> '')
);

comment on table mfin.posting_batch_review is
  'Append-only sign-off on a posting_batch. Never updated or deleted — a correction is a new review row, same as a journal correction is a new reversal journal. Written only via fn_mfin_review_posting_batch.';

create index idx_mfin_posting_batch_review_batch on mfin.posting_batch_review (batch_id, reviewed_at desc);
create index idx_mfin_posting_batch_review_org on mfin.posting_batch_review (organization_id, reviewed_at desc);

-- ============================================================================
-- PART 3 — Immutability trigger. No exception — unlike journal_entry.
-- ============================================================================
create or replace function mfin.fn_mfin_guard_posting_batch_review_immutable()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
begin
  if tg_op = 'DELETE' then
    raise exception 'A batch review cannot be deleted. Record a new review instead.' using errcode = 'integrity_constraint_violation';
  else
    raise exception 'A batch review cannot be changed. Record a new review instead.' using errcode = 'integrity_constraint_violation';
  end if;
end;
$function$;

create trigger trg_mfin_guard_posting_batch_review_immutable
  before update or delete on mfin.posting_batch_review
  for each row execute function mfin.fn_mfin_guard_posting_batch_review_immutable();

-- ============================================================================
-- PART 4 — The write function.
-- ============================================================================
create or replace function mfin.fn_mfin_review_posting_batch(
  p_batch_id uuid,
  p_outcome  text,
  p_note     text default null
)
returns uuid
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint; v_actor uuid := auth.uid(); v_batch_org bigint;
  v_total_journals int; v_journals_not_by_actor int; v_id uuid;
begin
  v_org := mfin.fn_mfin_write_org('MFIN_ACC_BATCH', 'APPROVE');

  select pb.organization_id into v_batch_org from mfin.posting_batch pb where pb.id = p_batch_id;
  if v_batch_org is null then raise exception 'Unknown posting batch.' using errcode = 'foreign_key_violation'; end if;
  if v_batch_org <> v_org then raise exception 'That batch does not belong to the current organization.' using errcode = '42501'; end if;

  if upper(coalesce(p_outcome, '')) not in ('REVIEWED', 'FLAGGED') then
    raise exception 'Outcome must be REVIEWED or FLAGGED.' using errcode = 'invalid_parameter_value';
  end if;
  if upper(p_outcome) = 'FLAGGED' and coalesce(btrim(p_note), '') = '' then
    raise exception 'Flagging a batch needs a note explaining why.' using errcode = 'null_value_not_allowed';
  end if;

  select count(*) into v_total_journals from mfin.journal_entry je where je.posting_batch_id = p_batch_id and je.status = 'ACTIVE';
  select count(*) into v_journals_not_by_actor
  from mfin.journal_entry je where je.posting_batch_id = p_batch_id and je.status = 'ACTIVE' and je.created_by is distinct from v_actor;

  if v_total_journals > 0 and v_journals_not_by_actor = 0 then
    raise exception 'You created every journal in this batch. Someone else must review it.' using errcode = '42501';
  end if;

  insert into mfin.posting_batch_review (batch_id, organization_id, outcome, note, rule_applied, reviewed_by)
  values (p_batch_id, v_org, upper(p_outcome), p_note, 'reviewer_not_sole_creator', v_actor)
  returning id into v_id;

  return v_id;
end;
$function$;

comment on function mfin.fn_mfin_review_posting_batch is
  'Records a REVIEWED/FLAGGED sign-off on a posting_batch. Blocks if the caller created every journal in the batch (rule: reviewer_not_sole_creator). Never alters posting_batch or any journal.';

-- ============================================================================
-- PART 5 — The totals view.
-- ============================================================================
create view mfin.v_posting_batch_totals as
select
  pb.id as batch_id,
  pb.organization_id,
  pb.accounting_book_id,
  pb.batch_number,
  pb.batch_date,
  pb.source_module_code,
  pb.status_code,
  count(distinct je.id) as journal_count,
  coalesce(sum(jel.debit_amount), 0) as total_debit,
  coalesce(sum(jel.credit_amount), 0) as total_credit,
  coalesce(sum(jel.debit_amount), 0) - coalesce(sum(jel.credit_amount), 0) as difference,
  (select ap.status_code from mfin.journal_entry je2
     join mfin.accounting_period ap on ap.id = je2.accounting_period_id
    where je2.posting_batch_id = pb.id and je2.status = 'ACTIVE'
    order by je2.journal_date limit 1) as period_status,
  (select r.outcome from mfin.posting_batch_review r
    where r.batch_id = pb.id order by r.reviewed_at desc limit 1) as latest_review_outcome,
  (select r.reviewed_at from mfin.posting_batch_review r
    where r.batch_id = pb.id order by r.reviewed_at desc limit 1) as latest_review_at
from mfin.posting_batch pb
left join mfin.journal_entry je on je.posting_batch_id = pb.id and je.status = 'ACTIVE'
left join mfin.journal_entry_line jel on jel.journal_entry_id = je.id and jel.status = 'ACTIVE'
group by pb.id, pb.organization_id, pb.accounting_book_id, pb.batch_number, pb.batch_date, pb.source_module_code, pb.status_code;

comment on view mfin.v_posting_batch_totals is
  'One row per posting_batch: journal count, total debit/credit, difference (must be 0.00), the batch''s accounting period status, and its latest review outcome if any.';

-- ============================================================================
-- PART 6 — Grants and closing assertions.
-- ============================================================================
alter table mfin.posting_batch_review enable row level security;

create policy mfin_posting_batch_review_active_organization_only on mfin.posting_batch_review
  as restrictive for all to authenticated
  using (organization_id = admin.fn_caller_organization_id());

create policy mfin_posting_batch_review_must_change_password_guard on mfin.posting_batch_review
  as restrictive for all to authenticated
  using (not admin.fn_session_must_change_password());

create policy mfin_posting_batch_review_select on mfin.posting_batch_review
  as permissive for select to authenticated using (true);

revoke all on mfin.posting_batch_review from public, anon;
grant select on mfin.posting_batch_review to authenticated;
grant select on mfin.v_posting_batch_totals to authenticated;

revoke all on function mfin.fn_mfin_review_posting_batch(uuid, text, text) from public, anon;
grant execute on function mfin.fn_mfin_review_posting_batch(uuid, text, text) to authenticated;

do $$
declare v_diff numeric;
begin
  select coalesce(sum(abs(difference)), 0) into v_diff from mfin.v_posting_batch_totals;
  if v_diff <> 0 then
    raise notice 'v_posting_batch_totals shows a non-zero difference summed across batches (%). This is informational only — it reflects existing data, not something this migration caused — but worth the owner checking.', v_diff;
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
