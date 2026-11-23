-- Druthion One / MFin Build Playbook P7A — Bank Reconciliation database layer.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_p7a_01_bank_reconciliation_PROPOSED_rollback.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- P7A's prompt: tables, constraints, triggers, security and the canonical GL
-- view for bank reconciliation. "Verify first" items confirmed read-only
-- against production before writing a line of DDL:
--   - mfin.bank_statement has no source_file_sha256/import_job_id column.
--   - No mfin.bank_reconciliation* object exists.
--   - account 1010 (Operating Bank Account): reconciliation_required = true,
--     control_account = false.
--   - mfin.import_job exists (id uuid, organization_id bigint) — the new FK
--     target for bank_statement.import_job_id.
--   - mfin.fn_mfin_assert_tenant_fk(organization_id, entity, id) and
--     mfin.fn_mfin_assert_entity_alignment(legal_entity_id, entity, id) and
--     mfin.fn_mfin_privileged_orgs(interface_codes[], privilege) all exist
--     and are reused here rather than re-implemented.
--   - There is NO synthetic test org yet ("Meridian" or similar) — fixture
--     creation was explicitly deferred in P2's report pending roles/grants,
--     and still hasn't happened. The "synthetic org has one PRIMARY book"
--     verify-first item cannot be satisfied because the org does not exist.
--     This file does not depend on that org existing (it only reads
--     existing structural facts — accounts, functions, columns), but no
--     test in this file can be *run* until a fixture org exists. Flagged
--     for the owner, not silently skipped.
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
--
-- ============================================================================
-- A DEVIATION FROM THE PROMPT, FLAGGED EXPLICITLY
-- ============================================================================
-- Step 6 of the prompt gates the new SELECT policy behind
-- fn_mfin_privileged_orgs(ARRAY['MFIN_ACC_BANK_RECON'], 'READ') as though
-- that interface already exists. It does not: mfin_p2_05's own comment says
-- "Bank Reconciliation (MFIN_ACC_BANK_RECON) — created in P7D." Gating RLS
-- on an interface nobody can yet hold a grant for would make every new
-- table unreadable by everyone until P7D, which would block P7B/P7C's own
-- development and testing. So this file registers MFIN_ACC_BANK_RECON now
-- (Part 6), using the exact OWNER/ACCOUNTANT/CONTROLLER/AUDITOR grant row
-- from file 03 (Role Journeys, section 2: "Bank Reconciliation
-- (MFIN_ACC_BANK_RECON) | R C U DL | R C U DL | R A DL | R DL"), plus
-- MFIN_ADMIN/FINAD FULL_ACCESS matching every other interface in this
-- program. P7D should NOT re-register this interface — it only needs to
-- build the screen against what's already live from this file.
--
-- ============================================================================
-- A SECOND DEVIATION, ALSO FLAGGED EXPLICITLY
-- ============================================================================
-- Read mfin.fn_mfin_assert_tenant_fk's actual body before trusting the
-- prompt's "reuse" instruction literally: it is a closed `case p_entity`
-- with branches for 'legal entity', 'customer', 'vendor', 'accounting book',
-- 'payment term', 'project', 'accounting period', 'account' — and an
-- explicit fail-closed `else raise exception 'Internal: no tenant rule
-- defined for entity kind %.'`. There is no branch for a bank statement
-- line or a journal entry line. Calling it with those labels, as a literal
-- reading of "reuse this" would do, would make every insert into
-- bank_reconciliation_match fail outright — not a security gap, but a
-- function that cannot be used.
--
-- Fixed the only honest way: PART 0 below adds two new branches to
-- fn_mfin_assert_tenant_fk ('bank statement line', 'journal entry line'),
-- with `create or replace function` carrying the ENTIRE existing body
-- forward verbatim (every prior branch, every comment, the fail-closed
-- else) plus the two additions. Nothing already live is removed or
-- reworded. fn_mfin_assert_entity_alignment is NOT touched — the inline
-- accounting_book_id match PART 7's triggers already do is strictly more
-- specific than that function's entity-level check would be (a book
-- implies its legal entity; matching the book is the stronger guarantee),
-- so adding a redundant, looser branch there would add risk without adding
-- protection.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 0  Extend mfin.fn_mfin_assert_tenant_fk (additive; see above).
--   PART 1  Preflight.
--   PART 2  ALTER mfin.bank_statement: + source_file_sha256, import_job_id;
--           UNIQUE (bank_account_id, source_file_sha256) WHERE NOT NULL.
--   PART 3  mfin.bank_reconciliation.
--   PART 4  mfin.bank_reconciliation_match.
--   PART 5  mfin.bank_reconciliation_adjustment.
--   PART 6  mfin.bank_reconciliation_event (insert-only).
--   PART 7  Tenant/entity/book alignment triggers (reusing
--           fn_mfin_assert_tenant_fk / fn_mfin_assert_entity_alignment).
--   PART 8  Immutability triggers — APPROVED reconciliations, CONFIRMED
--           matches, APPROVED adjustments, events; bank_statement and
--           bank_statement_line become read-only once referenced by an
--           APPROVED reconciliation.
--   PART 9  mfin.v_bank_gl_line (security_invoker, no grant to
--           authenticated — security-definer functions only).
--   PART 10 mfin.fn_mfin_bank_gl_balance — fixes G3.
--   PART 11 RLS (restrictive org + password guard; permissive SELECT gated
--           by fn_mfin_privileged_orgs) and the G4 policy-role normalization
--           on bank_statement/bank_statement_line (public -> authenticated).
--   PART 12 Register MFIN_ACC_BANK_RECON and its grants.
--   PART 13 Closing assertions.
--
-- Schema: mfin, admin. Transactional.

begin;

-- ============================================================================
-- PART 0 — Extend fn_mfin_assert_tenant_fk (additive). See the deviation
-- note above. Preflight re-checks the current body still has exactly the
-- branches we expect to carry forward, so this never silently drops one.
-- ============================================================================
do $$
begin
  if not exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'mfin' and p.proname = 'fn_mfin_assert_tenant_fk'
      and pg_get_functiondef(p.oid) like '%''legal entity''%'
      and pg_get_functiondef(p.oid) like '%''accounting period''%'
      and pg_get_functiondef(p.oid) like '%''account'' then%'
  ) then
    raise exception 'mfin.fn_mfin_assert_tenant_fk does not have the expected existing branches. Re-verify its body before applying this file — PART 0 is written to extend it, not replace its logic.';
  end if;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_assert_tenant_fk' and pg_get_functiondef(p.oid) like '%''bank statement line''%') then
    raise exception 'fn_mfin_assert_tenant_fk already has a bank statement line branch. Nothing was changed.';
  end if;
end $$;

create or replace function mfin.fn_mfin_assert_tenant_fk(p_organization_id bigint, p_entity text, p_id uuid)
returns void
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_owner bigint;
begin
  if p_id is null then
    raise exception '% is required.', p_entity using errcode = 'null_value_not_allowed';
  end if;

  case p_entity
    when 'legal entity'     then select organization_id into v_owner from mfin.legal_entity      where id = p_id;
    when 'customer'         then select organization_id into v_owner from mfin.customer          where id = p_id;
    when 'vendor'           then select organization_id into v_owner from mfin.vendor            where id = p_id;
    when 'accounting book'  then select organization_id into v_owner from mfin.accounting_book   where id = p_id;
    when 'payment term'     then select organization_id into v_owner from mfin.payment_term      where id = p_id;
    when 'project'          then select organization_id into v_owner from mfin.project           where id = p_id;
    -- PARENT-owned: resolved through Stage 1's own resolvers rather than a
    -- re-derived join, so there is one definition of each ownership path.
    when 'accounting period' then
      select mfin.fn_mfin_org_of_fiscal_year(ap.fiscal_year_id) into v_owner
      from mfin.accounting_period ap where ap.id = p_id;
    when 'account' then
      select mfin.fn_mfin_org_of_chart_of_accounts(a.chart_of_accounts_id) into v_owner
      from mfin.account a where a.id = p_id;
    -- Added for P7A (mfin_p7a_01). Same "resolve the one owning join" style
    -- as the two branches immediately above.
    when 'bank statement line' then
      select organization_id into v_owner from mfin.bank_statement_line where id = p_id;
    when 'journal entry line' then
      select je.organization_id into v_owner
      from mfin.journal_entry_line jel join mfin.journal_entry je on je.id = jel.journal_entry_id
      where jel.id = p_id;
    -- ⚠️ Fail closed on a kind nobody wrote a branch for. A silent pass here
    --    would be an unchecked foreign key wearing the look of a checked one.
    else raise exception 'Internal: no tenant rule defined for entity kind %.', p_entity;
  end case;

  if v_owner is null then
    raise exception 'The selected % does not exist.', p_entity using errcode = 'foreign_key_violation';
  end if;
  if v_owner <> p_organization_id then
    raise exception 'The selected % belongs to a different organization.', p_entity
      using errcode = 'insufficient_privilege';
  end if;
end $function$;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_application_id bigint;
begin
  select application_id into v_application_id from admin.application where application_code = 'MFIN' and status = true;
  if v_application_id is null then raise exception 'The MFIN application row is missing or inactive. Nothing was changed.'; end if;

  if exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'bank_statement' and column_name in ('source_file_sha256', 'import_job_id')) then
    raise exception 'mfin.bank_statement already has source_file_sha256 or import_job_id. Nothing was changed.';
  end if;
  if exists (select 1 from information_schema.tables where table_schema = 'mfin' and table_name like 'bank_reconciliation%') then
    raise exception 'A mfin.bank_reconciliation* object already exists. Nothing was changed.';
  end if;
  if exists (select 1 from information_schema.views where table_schema = 'mfin' and table_name = 'v_bank_gl_line') then
    raise exception 'mfin.v_bank_gl_line already exists. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.tables where table_schema = 'mfin' and table_name = 'import_job') then
    raise exception 'mfin.import_job not found. Re-verify before applying.';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_assert_tenant_fk') then
    raise exception 'mfin.fn_mfin_assert_tenant_fk not found. Re-verify before applying.';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_assert_entity_alignment') then
    raise exception 'mfin.fn_mfin_assert_entity_alignment not found. Re-verify before applying.';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_privileged_orgs') then
    raise exception 'mfin.fn_mfin_privileged_orgs not found. Re-verify before applying.';
  end if;
  if exists (select 1 from admin.application_interface where application_id = v_application_id and interface_code = 'MFIN_ACC_BANK_RECON') then
    raise exception 'MFIN_ACC_BANK_RECON already exists. Nothing was changed.';
  end if;

  -- Re-confirm account 1010's flags on every application of this file (cheap, and the
  -- whole eligibility model for bank GL lines rests on this being true).
  if not exists (
    select 1 from mfin.account where account_code = '1010' and reconciliation_required = true and control_account = false
  ) then
    raise exception 'Account 1010 no longer has reconciliation_required=true/control_account=false. Re-verify before applying.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — bank_statement: source file identity + import linkage.
-- ============================================================================
alter table mfin.bank_statement
  add column source_file_sha256 text,
  add column import_job_id uuid references mfin.import_job (id);

create unique index uq_mfin_bank_statement_account_file_hash
  on mfin.bank_statement (bank_account_id, source_file_sha256)
  where source_file_sha256 is not null;

comment on column mfin.bank_statement.source_file_sha256 is
  'SHA-256 of the imported statement file, for duplicate-import detection. Null for statements entered before this column existed, or created without a source file.';
comment on column mfin.bank_statement.import_job_id is
  'The import_job this statement came from, when it was imported rather than entered directly.';

-- mfin.bank_statement_line is explicitly NOT changed in this part, per the prompt.

-- ============================================================================
-- PART 3 — mfin.bank_reconciliation.
-- ============================================================================
create table mfin.bank_reconciliation (
  id                      uuid primary key default gen_random_uuid(),
  organization_id         bigint not null references admin.organization (organization_id),
  legal_entity_id         uuid not null,
  accounting_book_id      uuid not null references mfin.accounting_book (id),
  bank_account_id         uuid not null references mfin.bank_account (id),
  statement_id            uuid not null references mfin.bank_statement (id),
  period_start            date not null,
  period_end              date not null,
  status                  text not null default 'DRAFT' check (status in ('DRAFT', 'SUBMITTED', 'APPROVED')),
  statement_opening       numeric not null,
  statement_closing       numeric not null,
  gl_closing              numeric,
  unmatched_gl_total      numeric,
  unmatched_bank_total    numeric,
  difference              numeric,
  auto_confirm_level      text not null default 'HIGH_ONLY' check (auto_confirm_level in ('NONE', 'HIGH_ONLY', 'HIGH_AND_MEDIUM')),
  prior_reconciliation_id uuid references mfin.bank_reconciliation (id),
  corrects_reconciliation_id uuid references mfin.bank_reconciliation (id),
  prepared_by             uuid not null,
  submitted_by            uuid,
  submitted_at            timestamptz,
  approved_by             uuid,
  approved_at             timestamptz,
  rejected_by             uuid,
  rejected_at             timestamptz,
  rejection_note          text,
  version                 int not null default 1,
  snapshot                jsonb,
  snapshot_sha256         text,
  notes                   text,
  created_at              timestamptz not null default now(),
  created_by              uuid not null,
  updated_at              timestamptz not null default now(),
  updated_by              uuid,
  constraint chk_mfin_bank_reconciliation_period check (period_end >= period_start),
  constraint chk_mfin_bank_reconciliation_approver_distinct check (
    status <> 'APPROVED' or (approved_by is distinct from submitted_by and approved_by is distinct from prepared_by)
  ),
  constraint chk_mfin_bank_reconciliation_approved_requires_snapshot check (
    status <> 'APPROVED' or snapshot_sha256 is not null
  ),
  constraint chk_mfin_bank_reconciliation_rejected_requires_note check (
    rejected_by is null or coalesce(btrim(rejection_note), '') <> ''
  )
);

comment on table mfin.bank_reconciliation is
  'One reconciliation attempt for one bank_statement. A correction after approval is a new row (corrects_reconciliation_id), never a change to an approved one.';

create unique index uq_mfin_bank_reconciliation_statement_active
  on mfin.bank_reconciliation (statement_id)
  where status in ('DRAFT', 'SUBMITTED', 'APPROVED');

create unique index uq_mfin_bank_reconciliation_account_period_approved
  on mfin.bank_reconciliation (bank_account_id, period_end)
  where status = 'APPROVED';

create index idx_mfin_bank_reconciliation_org on mfin.bank_reconciliation (organization_id, bank_account_id, period_end desc);

-- ============================================================================
-- PART 4 — mfin.bank_reconciliation_match.
-- ============================================================================
create table mfin.bank_reconciliation_match (
  id                uuid primary key default gen_random_uuid(),
  organization_id   bigint not null references admin.organization (organization_id),
  reconciliation_id uuid not null references mfin.bank_reconciliation (id),
  statement_line_id uuid not null references mfin.bank_statement_line (id),
  gl_line_id        uuid references mfin.journal_entry_line (id),
  source_type       text check (source_type in ('RECEIPT', 'PAYMENT', 'JOURNAL')),
  source_id         uuid,
  method            text not null check (method in ('AUTO', 'MANUAL')),
  rule_code         text not null check (rule_code in ('R1', 'R2', 'R3', 'R4', 'MANUAL')),
  confidence        text not null check (confidence in ('HIGH', 'MEDIUM', 'LOW')),
  status            text not null default 'SUGGESTED' check (status in ('SUGGESTED', 'CONFIRMED', 'EXCEPTION', 'REJECTED')),
  disposition       text check (disposition in ('TIMING', 'ADJUSTMENT_JOURNAL', 'NSF_REVERSAL', 'UNIDENTIFIED', 'DUPLICATE', 'ERROR_AT_SOURCE')),
  exception_note    text,
  assigned_to       uuid,
  confirmed_by      uuid,
  confirmed_at      timestamptz,
  statement_amount  numeric not null,
  gl_amount         numeric,
  created_at        timestamptz not null default now(),
  created_by        uuid not null,
  updated_at        timestamptz not null default now(),
  updated_by        uuid,
  constraint chk_mfin_recon_match_confirmed_requires_gl check (
    status <> 'CONFIRMED' or (gl_line_id is not null and statement_amount = gl_amount)
  ),
  constraint chk_mfin_recon_match_exception_requires_disposition check (
    status <> 'EXCEPTION' or (disposition is not null and coalesce(btrim(exception_note), '') <> '')
  ),
  constraint chk_mfin_recon_match_disposition_only_on_exception check (
    disposition is null or status = 'EXCEPTION'
  )
);

comment on table mfin.bank_reconciliation_match is
  'Proposed or confirmed pairing of one bank_statement_line to one journal_entry_line (or, for an exception, to neither — just a recorded disposition). A line is matched at most once while CONFIRMED (both uniqueness constraints below).';

create unique index uq_mfin_recon_match_statement_line_confirmed
  on mfin.bank_reconciliation_match (statement_line_id)
  where status = 'CONFIRMED';

create unique index uq_mfin_recon_match_gl_line_confirmed
  on mfin.bank_reconciliation_match (gl_line_id)
  where status = 'CONFIRMED';

create index idx_mfin_recon_match_reconciliation on mfin.bank_reconciliation_match (reconciliation_id, status);

-- ============================================================================
-- PART 5 — mfin.bank_reconciliation_adjustment.
-- ============================================================================
create table mfin.bank_reconciliation_adjustment (
  id                uuid primary key default gen_random_uuid(),
  organization_id   bigint not null references admin.organization (organization_id),
  reconciliation_id uuid not null references mfin.bank_reconciliation (id),
  statement_line_id uuid references mfin.bank_statement_line (id),
  journal_entry_id  uuid not null references mfin.journal_entry (id),
  description       text not null,
  amount            numeric not null,
  status            text not null default 'PENDING' check (status in ('PENDING', 'APPROVED')),
  raised_by         uuid not null,
  approved_by       uuid,
  approved_at       timestamptz,
  created_at        timestamptz not null default now(),
  created_by        uuid not null,
  updated_at        timestamptz not null default now(),
  updated_by        uuid,
  constraint chk_mfin_recon_adjustment_description check (coalesce(btrim(description), '') <> ''),
  constraint chk_mfin_recon_adjustment_approved_requires_approver check (
    status <> 'APPROVED' or approved_by is not null
  )
);

comment on table mfin.bank_reconciliation_adjustment is
  'A fee/charge/interest/NSF journal raised while reconciling, linked back to the reconciliation and (usually) the statement line that caused it. The journal itself is a normal posted mfin.journal_entry — this table only records the link and the approval.';

create unique index uq_mfin_recon_adjustment_journal on mfin.bank_reconciliation_adjustment (journal_entry_id);
create index idx_mfin_recon_adjustment_reconciliation on mfin.bank_reconciliation_adjustment (reconciliation_id);

-- ============================================================================
-- PART 6 — mfin.bank_reconciliation_event. Insert-only.
-- ============================================================================
create table mfin.bank_reconciliation_event (
  id                uuid primary key default gen_random_uuid(),
  organization_id   bigint not null references admin.organization (organization_id),
  reconciliation_id uuid not null references mfin.bank_reconciliation (id),
  action            text not null,
  actor             uuid not null,
  at                timestamptz not null default now(),
  payload           jsonb not null default '{}'::jsonb,
  correlation_id    uuid,
  constraint chk_mfin_recon_event_action check (coalesce(btrim(action), '') <> '')
);

comment on table mfin.bank_reconciliation_event is
  'Append-only audit trail of everything that happened to a reconciliation (started, matched, confirmed, flagged, submitted, approved, rejected). payload must never contain a raw bank description or account number — only structured, already-redacted fields.';

create index idx_mfin_recon_event_reconciliation on mfin.bank_reconciliation_event (reconciliation_id, at);

-- ============================================================================
-- PART 7 — Tenant / entity / book alignment triggers.
-- ============================================================================
create or replace function mfin.fn_mfin_guard_recon_match_alignment()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_recon mfin.bank_reconciliation;
begin
  select * into v_recon from mfin.bank_reconciliation where id = new.reconciliation_id;
  if v_recon.id is null then
    raise exception 'Unknown reconciliation.' using errcode = 'foreign_key_violation';
  end if;
  new.organization_id := v_recon.organization_id;

  perform mfin.fn_mfin_assert_tenant_fk(v_recon.organization_id, 'bank statement line', new.statement_line_id);
  if not exists (
    select 1 from mfin.bank_statement_line bsl
    where bsl.id = new.statement_line_id and bsl.statement_id = v_recon.statement_id
  ) then
    raise exception 'That statement line does not belong to this reconciliation''s statement.' using errcode = '42501';
  end if;

  if new.gl_line_id is not null then
    perform mfin.fn_mfin_assert_tenant_fk(v_recon.organization_id, 'journal entry line', new.gl_line_id);
    if not exists (
      select 1 from mfin.journal_entry_line jel
      join mfin.journal_entry je on je.id = jel.journal_entry_id
      where jel.id = new.gl_line_id and je.organization_id = v_recon.organization_id and je.accounting_book_id = v_recon.accounting_book_id
    ) then
      raise exception 'That GL line does not belong to this reconciliation''s organization/book.' using errcode = '42501';
    end if;
  end if;

  return new;
end;
$function$;

create trigger trg_mfin_guard_recon_match_alignment
  before insert or update on mfin.bank_reconciliation_match
  for each row execute function mfin.fn_mfin_guard_recon_match_alignment();

create or replace function mfin.fn_mfin_guard_recon_adjustment_alignment()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_recon mfin.bank_reconciliation;
  v_je    mfin.journal_entry;
  v_gl    uuid;
  v_has_bank_line boolean;
begin
  select * into v_recon from mfin.bank_reconciliation where id = new.reconciliation_id;
  if v_recon.id is null then
    raise exception 'Unknown reconciliation.' using errcode = 'foreign_key_violation';
  end if;
  new.organization_id := v_recon.organization_id;

  select * into v_je from mfin.journal_entry where id = new.journal_entry_id;
  if v_je.id is null then
    raise exception 'Unknown journal entry.' using errcode = 'foreign_key_violation';
  end if;
  if v_je.status_code is distinct from 'POSTED' then
    raise exception 'The adjustment journal must be posted.' using errcode = '42501';
  end if;
  if v_je.organization_id <> v_recon.organization_id or v_je.accounting_book_id <> v_recon.accounting_book_id then
    raise exception 'The adjustment journal must be in the same organization/book as the reconciliation.' using errcode = '42501';
  end if;

  select gl_account_id into v_gl from mfin.bank_account where id = v_recon.bank_account_id;
  select exists (
    select 1 from mfin.journal_entry_line jel where jel.journal_entry_id = v_je.id and jel.account_id = v_gl
  ) into v_has_bank_line;
  if not v_has_bank_line then
    raise exception 'The adjustment journal must have at least one line on the bank account''s GL account.' using errcode = '42501';
  end if;

  if new.statement_line_id is not null then
    perform mfin.fn_mfin_assert_tenant_fk(v_recon.organization_id, 'bank statement line', new.statement_line_id);
    if not exists (
      select 1 from mfin.bank_statement_line bsl
      where bsl.id = new.statement_line_id and bsl.statement_id = v_recon.statement_id
    ) then
      raise exception 'That statement line does not belong to this reconciliation''s statement.' using errcode = '42501';
    end if;
  end if;

  return new;
end;
$function$;

create trigger trg_mfin_guard_recon_adjustment_alignment
  before insert or update on mfin.bank_reconciliation_adjustment
  for each row execute function mfin.fn_mfin_guard_recon_adjustment_alignment();

create or replace function mfin.fn_mfin_guard_recon_event_org()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_org bigint;
begin
  select organization_id into v_org from mfin.bank_reconciliation where id = new.reconciliation_id;
  if v_org is null then raise exception 'Unknown reconciliation.' using errcode = 'foreign_key_violation'; end if;
  new.organization_id := v_org;
  return new;
end;
$function$;

create trigger trg_mfin_guard_recon_event_org
  before insert on mfin.bank_reconciliation_event
  for each row execute function mfin.fn_mfin_guard_recon_event_org();

-- ============================================================================
-- PART 8 — Immutability triggers.
-- ============================================================================
create or replace function mfin.fn_mfin_guard_bank_reconciliation_immutable()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
begin
  if old.status = 'APPROVED' then
    raise exception 'An approved reconciliation cannot be changed or deleted. Correct it with a new reconciliation (corrects_reconciliation_id).' using errcode = 'integrity_constraint_violation';
  end if;
  return coalesce(new, old);
end;
$function$;

create trigger trg_mfin_guard_bank_reconciliation_immutable
  before update or delete on mfin.bank_reconciliation
  for each row execute function mfin.fn_mfin_guard_bank_reconciliation_immutable();

create or replace function mfin.fn_mfin_guard_recon_match_immutable()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
begin
  if old.status = 'CONFIRMED' then
    raise exception 'A confirmed match cannot be changed or deleted. Reject it and create a new match instead.' using errcode = 'integrity_constraint_violation';
  end if;
  return coalesce(new, old);
end;
$function$;

create trigger trg_mfin_guard_recon_match_immutable
  before update or delete on mfin.bank_reconciliation_match
  for each row execute function mfin.fn_mfin_guard_recon_match_immutable();

create or replace function mfin.fn_mfin_guard_recon_adjustment_immutable()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
begin
  if old.status = 'APPROVED' then
    raise exception 'An approved adjustment cannot be changed or deleted.' using errcode = 'integrity_constraint_violation';
  end if;
  return coalesce(new, old);
end;
$function$;

create trigger trg_mfin_guard_recon_adjustment_immutable
  before update or delete on mfin.bank_reconciliation_adjustment
  for each row execute function mfin.fn_mfin_guard_recon_adjustment_immutable();

create or replace function mfin.fn_mfin_guard_recon_event_immutable()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
begin
  if tg_op = 'DELETE' then
    raise exception 'A reconciliation event cannot be deleted.' using errcode = 'integrity_constraint_violation';
  else
    raise exception 'A reconciliation event cannot be changed.' using errcode = 'integrity_constraint_violation';
  end if;
end;
$function$;

create trigger trg_mfin_guard_recon_event_immutable
  before update or delete on mfin.bank_reconciliation_event
  for each row execute function mfin.fn_mfin_guard_recon_event_immutable();

-- bank_statement / bank_statement_line become read-only once referenced by an APPROVED reconciliation.
create or replace function mfin.fn_mfin_guard_bank_statement_locked()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_statement_id uuid;
begin
  v_statement_id := case when tg_table_name = 'bank_statement' then old.id else old.statement_id end;
  if exists (select 1 from mfin.bank_reconciliation br where br.statement_id = v_statement_id and br.status = 'APPROVED') then
    raise exception 'This statement is locked — it has an approved reconciliation.' using errcode = 'integrity_constraint_violation';
  end if;
  return coalesce(new, old);
end;
$function$;

create trigger trg_mfin_guard_bank_statement_locked
  before update or delete on mfin.bank_statement
  for each row execute function mfin.fn_mfin_guard_bank_statement_locked();

create trigger trg_mfin_guard_bank_statement_line_locked
  before update or delete on mfin.bank_statement_line
  for each row execute function mfin.fn_mfin_guard_bank_statement_locked();

-- ============================================================================
-- PART 9 — mfin.v_bank_gl_line. security_invoker; no grant to authenticated.
-- ============================================================================
-- Filters exactly as mfin.fn_mfin_bank_book_balance does today
-- (je.status_code = 'POSTED', no line-status filter) so the two agree on
-- identical input — that agreement is PART 10's own test.
create view mfin.v_bank_gl_line
with (security_invoker = true)
as
select
  jel.id as journal_entry_line_id,
  je.id as journal_entry_id,
  je.organization_id,
  je.accounting_book_id,
  ba.id as bank_account_id,
  je.journal_number,
  je.journal_date as posting_date,
  (jel.debit_amount - jel.credit_amount) as signed_amount,
  je.source_document_type,
  je.source_document_id,
  coalesce(r.receipt_number, p.payment_number) as document_number,
  coalesce(r.reference_number, p.reference_number) as reference,
  (je.reversal_journal_entry_id is not null or exists (
     select 1 from mfin.journal_entry je2 where je2.reversal_journal_entry_id = je.id
   )) as is_reversal
from mfin.journal_entry_line jel
join mfin.journal_entry je on je.id = jel.journal_entry_id
join mfin.bank_account ba on ba.gl_account_id = jel.account_id and ba.organization_id = je.organization_id and ba.owner_type = 'ORGANIZATION'
left join mfin.receipt r on je.source_document_type = 'AR_RECEIPT' and r.id = je.source_document_id
left join mfin.payment p on je.source_document_type = 'AP_PAYMENT' and p.id = je.source_document_id
where je.status_code = 'POSTED';

comment on view mfin.v_bank_gl_line is
  'One row per posted journal_entry_line on an organization bank account''s GL account. Not granted to authenticated — read only through security-definer functions (fn_mfin_bank_gl_balance, and P7B''s matching engine).';

-- ============================================================================
-- PART 10 — fn_mfin_bank_gl_balance. Fixes G3.
-- ============================================================================
create or replace function mfin.fn_mfin_bank_gl_balance(p_bank_account_id uuid, p_book_id uuid, p_as_of date default current_date)
returns numeric
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_org bigint; v_bal numeric;
begin
  v_org := mfin.fn_mfin_write_org('MFIN_ADM_BANK_ACCOUNT', 'READ');

  if not exists (select 1 from mfin.bank_account where id = p_bank_account_id and organization_id = v_org and owner_type = 'ORGANIZATION') then
    raise exception 'Only a company bank account has a GL balance.';
  end if;

  select coalesce(sum(v.signed_amount), 0) into v_bal
  from mfin.v_bank_gl_line v
  where v.bank_account_id = p_bank_account_id
    and v.accounting_book_id = p_book_id
    and v.organization_id = v_org
    and v.posting_date <= p_as_of;

  return v_bal;
end;
$function$;

comment on function mfin.fn_mfin_bank_gl_balance is
  'Fixes G3. Same balance as fn_mfin_bank_book_balance (identical filters: status_code=POSTED, journal_date<=as_of), but sourced from v_bank_gl_line and scoped to one accounting book. fn_mfin_bank_book_balance is left untouched; a test asserts the two agree on the fixture once one exists.';

revoke all on function mfin.fn_mfin_bank_gl_balance(uuid, uuid, date) from public, anon;
grant execute on function mfin.fn_mfin_bank_gl_balance(uuid, uuid, date) to authenticated;

-- ============================================================================
-- PART 11 — RLS, and the G4 policy-role normalization.
-- ============================================================================
alter table mfin.bank_reconciliation enable row level security;
alter table mfin.bank_reconciliation_match enable row level security;
alter table mfin.bank_reconciliation_adjustment enable row level security;
alter table mfin.bank_reconciliation_event enable row level security;

create policy mfin_bank_reconciliation_active_organization_only on mfin.bank_reconciliation
  as restrictive for all to authenticated using (organization_id = admin.fn_caller_organization_id());
create policy mfin_bank_reconciliation_must_change_password_guard on mfin.bank_reconciliation
  as restrictive for all to authenticated using (not admin.fn_session_must_change_password());
create policy mfin_bank_reconciliation_select on mfin.bank_reconciliation
  as permissive for select to authenticated using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ACC_BANK_RECON'], 'READ')));

create policy mfin_bank_reconciliation_match_active_organization_only on mfin.bank_reconciliation_match
  as restrictive for all to authenticated using (organization_id = admin.fn_caller_organization_id());
create policy mfin_bank_reconciliation_match_must_change_password_guard on mfin.bank_reconciliation_match
  as restrictive for all to authenticated using (not admin.fn_session_must_change_password());
create policy mfin_bank_reconciliation_match_select on mfin.bank_reconciliation_match
  as permissive for select to authenticated using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ACC_BANK_RECON'], 'READ')));

create policy mfin_bank_reconciliation_adjustment_active_organization_only on mfin.bank_reconciliation_adjustment
  as restrictive for all to authenticated using (organization_id = admin.fn_caller_organization_id());
create policy mfin_bank_reconciliation_adjustment_must_change_password_guard on mfin.bank_reconciliation_adjustment
  as restrictive for all to authenticated using (not admin.fn_session_must_change_password());
create policy mfin_bank_reconciliation_adjustment_select on mfin.bank_reconciliation_adjustment
  as permissive for select to authenticated using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ACC_BANK_RECON'], 'READ')));

create policy mfin_bank_reconciliation_event_active_organization_only on mfin.bank_reconciliation_event
  as restrictive for all to authenticated using (organization_id = admin.fn_caller_organization_id());
create policy mfin_bank_reconciliation_event_must_change_password_guard on mfin.bank_reconciliation_event
  as restrictive for all to authenticated using (not admin.fn_session_must_change_password());
create policy mfin_bank_reconciliation_event_select on mfin.bank_reconciliation_event
  as permissive for select to authenticated using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ACC_BANK_RECON'], 'READ')));

revoke all on mfin.bank_reconciliation, mfin.bank_reconciliation_match, mfin.bank_reconciliation_adjustment, mfin.bank_reconciliation_event from public, anon;
grant select on mfin.bank_reconciliation, mfin.bank_reconciliation_match, mfin.bank_reconciliation_adjustment, mfin.bank_reconciliation_event to authenticated;

-- G4: bank_statement/bank_statement_line policies currently target {public} (confirmed
-- read-only: pg_policy.polroles is the all-zero/"public" marker on all three policies on
-- both tables). Every other org-scoped table in this program targets {authenticated}.
-- Normalized here by copying each policy's own USING expression VERBATIM (read straight
-- from pg_get_expr(polqual, polrelid) against the live catalog, not re-derived) and
-- changing only the role list — including mfin_bank_statement_select's real privilege
-- gate (organization_id = ANY(fn_mfin_privileged_orgs('MFIN_ACC_BANK_STATEMENT','READ'))),
-- which is NOT "using (true)". An earlier draft of this file got that wrong — it would
-- have replaced a privilege-gated SELECT with an unconditional one, widening access. That
-- was caught before this file was finalized, never applied.
drop policy if exists mfin_active_organization_only on mfin.bank_statement;
create policy mfin_active_organization_only on mfin.bank_statement
  as restrictive for all to authenticated using (organization_id is null or organization_id = admin.fn_caller_organization_id());
drop policy if exists must_change_password_guard on mfin.bank_statement;
create policy must_change_password_guard on mfin.bank_statement
  as restrictive for all to authenticated using (admin.fn_session_must_change_password() is not true);
drop policy if exists mfin_bank_statement_select on mfin.bank_statement;
create policy mfin_bank_statement_select on mfin.bank_statement
  as permissive for select to authenticated using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ACC_BANK_STATEMENT'], 'READ')));

drop policy if exists mfin_active_organization_only on mfin.bank_statement_line;
create policy mfin_active_organization_only on mfin.bank_statement_line
  as restrictive for all to authenticated using (organization_id is null or organization_id = admin.fn_caller_organization_id());
drop policy if exists must_change_password_guard on mfin.bank_statement_line;
create policy must_change_password_guard on mfin.bank_statement_line
  as restrictive for all to authenticated using (admin.fn_session_must_change_password() is not true);
drop policy if exists mfin_bank_statement_line_select on mfin.bank_statement_line;
create policy mfin_bank_statement_line_select on mfin.bank_statement_line
  as permissive for select to authenticated using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ACC_BANK_STATEMENT'], 'READ')));

-- ============================================================================
-- PART 12 — Register MFIN_ACC_BANK_RECON (see the deviation note above).
-- ============================================================================
do $$
declare v_application_id bigint; v_module_id bigint;
begin
  select application_id into v_application_id from admin.application where application_code = 'MFIN' and status = true;
  select module_id into v_module_id from admin.application_module
  where application_id = v_application_id and module_code = 'MFIN_ACCOUNTING' and status = true;
  if v_module_id is null then raise exception 'MFIN has no active MFIN_ACCOUNTING module. Nothing was changed.'; end if;

  insert into admin.application_interface
    (application_id, module_id, parent_interface_id, interface_code, interface_name,
     interface_description, interface_type, route, component_key, is_navigable, display_order, status)
  values
    (v_application_id, v_module_id, null, 'MFIN_ACC_BANK_RECON', 'Bank Reconciliation',
     'Matches bank statement lines to posted GL activity, records exceptions and adjustments, and produces an approved reconciliation certificate for each period.',
     'PAGE', '/mfin/accounting/bank-reconciliation', 'mfin.accounting.bank-reconciliation', true, 50, true);
end $$;

insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r
join admin.application_interface ai on ai.interface_code = 'MFIN_ACC_BANK_RECON'
join admin.privilege p on (
     (r.role_code in ('MFIN_ADMIN', 'FINAD') and p.privilege_code = 'FULL_ACCESS')
  or (r.role_code in ('OWNER', 'ACCOUNTANT') and p.privilege_code in ('READ', 'CREATE', 'UPDATE', 'DOWNLOAD'))
  or (r.role_code = 'CONTROLLER' and p.privilege_code in ('READ', 'APPROVE', 'DOWNLOAD'))
  or (r.role_code = 'AUDITOR' and p.privilege_code in ('READ', 'DOWNLOAD'))
)
where r.role_code in ('MFIN_ADMIN', 'FINAD', 'OWNER', 'ACCOUNTANT', 'CONTROLLER', 'AUDITOR');

-- ============================================================================
-- PART 13 — Closing assertions.
-- ============================================================================
do $$
declare v_count int; v_grant_count int; v_cols int;
begin
  select count(*) into v_cols from information_schema.columns
  where table_schema = 'mfin' and table_name = 'bank_statement' and column_name in ('source_file_sha256', 'import_job_id');
  if v_cols <> 2 then raise exception 'bank_statement did not gain both new columns.'; end if;

  select count(*) into v_count from information_schema.tables
  where table_schema = 'mfin' and table_name in ('bank_reconciliation', 'bank_reconciliation_match', 'bank_reconciliation_adjustment', 'bank_reconciliation_event');
  if v_count <> 4 then raise exception 'Expected 4 new bank_reconciliation* tables, found %.', v_count; end if;

  if not exists (select 1 from information_schema.views where table_schema = 'mfin' and table_name = 'v_bank_gl_line') then
    raise exception 'mfin.v_bank_gl_line was not created.';
  end if;

  select count(*) into v_count from admin.application_interface where interface_code = 'MFIN_ACC_BANK_RECON' and status = true;
  if v_count <> 1 then raise exception 'Expected exactly one active MFIN_ACC_BANK_RECON interface, found %.', v_count; end if;

  select count(*) into v_grant_count from admin.role_interface_privilege rip
  join admin.application_interface ai on ai.interface_id = rip.interface_id
  where ai.interface_code = 'MFIN_ACC_BANK_RECON';

  raise notice 'P7A applied. 4 tables + 1 view + fn_mfin_bank_gl_balance created. MFIN_ACC_BANK_RECON registered with % grant row(s). bank_statement/bank_statement_line policies normalized to authenticated (G4). No synthetic org exists yet, so no reconciliation test could be run against real data in this pass.', v_grant_count;
end $$;

notify pgrst, 'reload schema';

commit;
