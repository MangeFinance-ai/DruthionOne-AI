-- Druthion One / MFin Build Playbook C14 — Import Center: staged, all-or-nothing imports.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c14_01_import_center_staged_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c14_01_import_center_staged_VERIFY.sql
-- Rolled-back test: supabase/ats-adoption/mfin_c14_01_import_center_staged_TEST.sql
--
-- ⚠️ SQL EDITOR: this file creates two tables and enables RLS on them itself. If the editor offers
--    "Run and enable RLS", either choice is fine; "Run without RLS" changes nothing here.
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. It posts no journal.
-- ⚠️ Roll this file back BEFORE C10b's and C10's rollbacks: theirs refuse while mfin.migration_grant_ledger
--    holds rows from a later file, and this file's IMPORT grants are ledgered under 'C14'.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- The live import (20260930234000 → 20260930236000 → 20260930239000) validates on the server but writes
-- each row in its own subtransaction, so a file can half-commit. It keeps no staged preview, no content
-- hash and no audit events. It also gates on CREATE, while P2_05 gave OWNER and ACCOUNTANT the IMPORT
-- privilege on Import instead (L14), so those two roles cannot import at all. C14 adds a second, staged
-- path next to it (owner decision 3, "option B"). mfin.fn_mfin_import_run is NOT changed and keeps working
-- until the screen switches.
--
-- ============================================================================
-- THE STAGED PATH (L19: dry run first, then commit; every import is a job with row-level results)
-- ============================================================================
--   fn_mfin_import_stage(payload)    validate every row exactly as the live import would, write NOTHING
--                                    but the staged job and its rows; IMPORT_STAGED.
--   fn_mfin_import_preview(payload)  one staged job and its rows (READ on MFIN_ADM_IMPORT).
--   fn_mfin_import_jobs(payload)     the staged jobs of the active organization (READ on MFIN_ADM_IMPORT).
--   fn_mfin_import_commit(payload)   re-validate every row against CURRENT data and write them in ONE
--                                    subtransaction: all rows or none. IMPORT_COMMITTED, or a refusal
--                                    that returns each row's error.
--   fn_mfin_import_discard(payload)  close a staged job unwritten; IMPORT_DISCARDED.
--
-- ONE VALIDATOR. The rows are validated and written by mfin.fn_mfin_import_stage_core, which this file
-- creates at apply time from the LIVE body of mfin.fn_mfin_import_run_core with exactly four text
-- substitutions, each required to occur exactly once (mfin.fn_mfin_import_center_core_patch is the one
-- list of them): 1-2 move the two privilege checks from CREATE to IMPORT (L14), 3 says so in the refusal
-- message, and 4 closes the open-ar duplicate gap (D13). Every other character is the live import's.
-- The VERIFY shows whether the copy still matches the live core.
--
-- ============================================================================
-- DECISIONS (owner decisions 1–8 of 2026-10-24, and what this file adds)
-- ============================================================================
--   D1  Privileges (L14). Stage, commit and discard need IMPORT on MFIN_ADM_IMPORT AND IMPORT on the
--       record type's own screen: customer MFIN_MI_CUSTOMER, vendor MFIN_MO_VENDOR, project
--       MFIN_ADM_PROJECT, account MFIN_ADM_COA, open-ar MFIN_MI_INVOICE, open-ap MFIN_MO_INVOICE.
--       Preview and the job list need READ on MFIN_ADM_IMPORT. FULL_ACCESS never includes IMPORT
--       (20260930280000 expands it to CREATE/READ/UPDATE/DELETE only), so PART 3 adds IMPORT on those
--       seven interfaces for OWNER, ACCOUNTANT, MFIN_ADMIN and FINAD where missing, ledgered as 'C14'.
--   D2  Open items also need CREATE on the invoice screen. An open-ar / open-ap row becomes a real
--       invoice / bill through mfin.fn_mfin_create_ar_invoice / _ap_invoice, which check CREATE on
--       MFIN_MI_INVOICE / MFIN_MO_INVOICE themselves (20261007210000). That check is the posting
--       function's own and is not bypassed; stage and commit check it up front, so the refusal is clear
--       instead of every row failing. All four roles above already hold that CREATE.
--   D3  No file storage, no bucket. The server hashes the canonical normalised rows (each value trimmed,
--       empty values dropped, exactly as the live import normalises them) with SHA-256: content_sha256.
--       The rows are hashed in a canonical order (sorted by their jsonb text), keeping repeated rows, so
--       the hash is that of the multiset of rows: a re-sorted file has the same content_sha256.
--       mfin.fn_mfin_import_center_content_hash is the one copy. The browser's own file hash is stored as
--       information only (file_sha256). Rows are still stored, validated and written in file order.
--   D4  Re-run guard: refused when a COMMITTED job of the same organization and import type has the same
--       content_sha256, at stage and again at commit; a partial unique index is the backstop. DISCARDED,
--       EXPIRED and FAILED jobs do not block. No override. Row order does not matter (D3). A file that
--       only partly overlaps a committed one has another hash; its overlapping rows are caught by the
--       validator's own already-in-the-tenant check (DUPLICATE_IN_TENANT), see D13.
--   D5  Expiry: a staged job expires 7 days after staging. That is checked when someone commits: the job
--       becomes EXPIRED and the commit is refused. A STAGED job past its expiry can still be discarded.
--   D6  Staged row data (the normalised row) lives only while the job is STAGED. Discard and expiry clear
--       it, as decided. This file also clears it on COMMITTED and FAILED. The row results (status,
--       issues, created record id) stay. The live import's own mfin.import_row keeps its payload as before.
--   D7  Commit re-validates every row against current data in one subtransaction. If any row is rejected
--       or fails, the subtransaction is rolled back (nothing written, not even the live import's history
--       row), the job becomes FAILED and the result lists every row: REJECTED / FAILED with their issues,
--       and NOT_COMMITTED for rows that were fine but were not written because others failed.
--   D8  Idempotency (L16). Committing an already-COMMITTED job returns its stored result with
--       alreadyCommitted = true and writes nothing. Staging takes an optional requestId: the same caller
--       sending the same requestId again gets the job it already staged (alreadyStaged = true).
--   D9  Refusals the user can act on return { outcome: 'REFUSED', refusal: { code, message } } instead of
--       raising, so their IMPORT_REFUSED audit row survives: DUPLICATE_CONTENT, EXPIRED,
--       VALIDATION_FAILED, NOT_STAGED, COMMITTED_CANNOT_BE_DISCARDED. Security refusals (not signed in,
--       no app user, no organization, password change pending, missing privilege) RAISE (28000 / 42501)
--       as everywhere else; an audit row written before raising would be rolled back with it, so they
--       are not audited.
--   D10 Advisory lock (L16): commit and stage take the live import's own per-organization lock
--       (hashtextextended('mfin.import:' || org, 0)), so the staged path, the old path and two commits
--       never interleave in one organization.
--   D11 Build-prompts rule 2: staging and preview create no journal. Staging runs the core in dry-run
--       mode, whose only write (the 3900 opening-equity account) is guarded by "not p_dry_run". Journals
--       are written only at commit, only for open-ar / open-ap, only through fn_mfin_post_document.
--   D12 admin.fn_delete_organization_cascade is not extended (as C10 D8): deleting an organization that
--       has staged jobs fails on the foreign key, i.e. closed.
--   D13 Open-ar duplicates (substitution 4: the ONE change to the copied core beyond the privilege lines).
--       The live core refuses an open-ar row whose reference already exists for that customer by
--       matching the invoice line text exactly: l.description = 'Opening balance — ' || reference. It
--       misses (a) another letter case, and (b) every invoice dated before the first accounting period,
--       whose line reads 'Opening balance — <reference> (dated <date>)'; both were shown on the real
--       import chain. Substitution 4 compares case-insensitively and also matches the "(dated " form.
--       Open-ap needs nothing: the live core already compares vendor_invoice_number case-insensitively
--       for the vendor. ⚠️ The old path (fn_mfin_import_run) keeps the gap; closing it there needs its own file.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight.
--   PART 2  Tables mfin.import_stage_job / mfin.import_stage_row; no-delete trigger; RLS; SELECT only.
--   PART 3  IMPORT grants for OWNER, ACCOUNTANT, MFIN_ADMIN, FINAD (additive, ledgered 'C14').
--   PART 4  Internal helpers, and mfin.fn_mfin_import_stage_core derived from the live core.
--   PART 5  The five RPCs.
--   PART 6  Closing assertions.
--
-- Schema: mfin, admin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_app bigint; v_missing text; v_src text; v_n int; k record;
begin
  select application_id into v_app from admin.application where application_code = 'MFIN' and status = true;
  if v_app is null then raise exception 'C14 preflight: the MFIN application row is missing or inactive. Nothing was changed.'; end if;

  -- Not already applied.
  if to_regclass('mfin.import_stage_job') is not null or to_regclass('mfin.import_stage_row') is not null then
    raise exception 'C14 preflight: mfin.import_stage_job / import_stage_row already exist. Nothing was changed.';
  end if;
  select string_agg(f, ', ') into v_missing
  from unnest(array['fn_mfin_import_stage', 'fn_mfin_import_preview', 'fn_mfin_import_jobs', 'fn_mfin_import_commit',
                    'fn_mfin_import_discard', 'fn_mfin_import_stage_core', 'fn_mfin_import_center_core_patch',
                    'fn_mfin_import_center_screen', 'fn_mfin_import_center_gate', 'fn_mfin_import_center_normalise',
                    'fn_mfin_import_center_job_json', 'fn_mfin_import_center_refuse', 'fn_mfin_import_center_content_hash',
                    'fn_mfin_guard_import_stage_no_delete']) f
  where exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = f);
  if v_missing is not null then raise exception 'C14 preflight: function(s) already exist: %. Nothing was changed.', v_missing; end if;

  -- What this file builds on: C10's ledger, P2_02's audit trail, P2_03's IMPORT privilege, the live import chain.
  if to_regclass('mfin.migration_grant_ledger') is null then raise exception 'C14 preflight: mfin.migration_grant_ledger (C10) not found. Nothing was changed.'; end if;
  if exists (select 1 from mfin.migration_grant_ledger where migration_code = 'C14') then raise exception 'C14 preflight: the ledger already has C14 rows. Nothing was changed.'; end if;
  if to_regclass('mfin.audit_event') is null or to_regclass('mfin.import_job') is null then
    raise exception 'C14 preflight: mfin.audit_event or mfin.import_job not found. Nothing was changed.';
  end if;
  select string_agg(x.s || '.' || x.f, ', ') into v_missing
  from (values ('mfin', 'fn_mfin_import_run'), ('mfin', 'fn_mfin_import_run_core'), ('mfin', 'fn_mfin_import_field_spec'),
               ('mfin', 'fn_mfin_write_org'), ('mfin', 'fn_mfin_read_org'), ('mfin', 'fn_mfin_has_privilege'),
               ('mfin', 'fn_mfin_privileged_orgs'), ('mfin', 'fn_mfin_assert_payload_keys'), ('mfin', 'fn_mfin_log_audit_event'),
               ('admin', 'fn_caller_organization_id'), ('admin', 'fn_session_must_change_password'),
               ('admin', 'fn_has_interface_privilege_in_org'), ('pg_catalog', 'sha256')) as x(s, f)
  where not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = x.s and p.proname = x.f);
  if v_missing is not null then raise exception 'C14 preflight: function(s) not found: %. Nothing was changed.', v_missing; end if;
  if to_regprocedure('mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)') is null then
    raise exception 'C14 preflight: mfin.fn_mfin_import_run_core(text, text, jsonb, boolean) not found. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.privilege where privilege_code::text = 'IMPORT') then
    raise exception 'C14 preflight: privilege IMPORT (P2_03) not found. Nothing was changed.';
  end if;

  -- The live core: each substitution's source text exactly once, and the lines D10 / D11 rely on.
  select p.prosrc into v_src from pg_proc p where p.oid = 'mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'::regprocedure;
  for k in select * from (values
      ('v_org := mfin.fn_mfin_write_org(''MFIN_ADM_IMPORT'', ''CREATE'');'),
      ('if not mfin.fn_mfin_has_privilege(v_org, array[v_screen], ''CREATE'') then'),
      ('raise exception ''You can import % records only if you can create them by hand in this organization.'', v_entity'),
      ('and l.description = ''Opening balance — '' || v_key))'),
      ('perform pg_advisory_xact_lock(hashtextextended(''mfin.import:'' || v_org, 0));'),
      ('if v_chart is not null and not p_dry_run then v_ob_acct := mfin.fn_mfin_ensure_opening_equity_account(v_le, v_actor); end if;'),
      ('if not p_dry_run then'),
      ('perform mfin.fn_mfin_post_document(''AR_INVOICE'', v_new);'),
      ('perform mfin.fn_mfin_post_document(''AP_INVOICE'', v_new);')) t(line) loop
    v_n := (length(v_src) - length(replace(v_src, k.line, ''))) / length(k.line);
    if v_n = 0 or (v_n <> 1 and k.line <> 'if not p_dry_run then') then
      raise exception 'C14 preflight (drift): fn_mfin_import_run_core contains "%" % time(s), expected once. Nothing was changed.', k.line, v_n;
    end if;
  end loop;
  if (select count(*) from mfin.fn_mfin_import_field_spec('open-ap')) = 0 then
    raise exception 'C14 preflight (drift): fn_mfin_import_field_spec knows no open-ap fields. Nothing was changed.';
  end if;

  -- Interfaces and roles.
  select string_agg(c.code || ' (' || c.n || ')', ', ') into v_missing
  from (select x.code, (select count(*) from admin.application_interface ai
                        where ai.application_id = v_app and ai.interface_code = x.code and ai.status = true) as n
        from unnest(array['MFIN_ADM_IMPORT', 'MFIN_MI_CUSTOMER', 'MFIN_MO_VENDOR', 'MFIN_ADM_PROJECT', 'MFIN_ADM_COA',
                          'MFIN_MI_INVOICE', 'MFIN_MO_INVOICE']) as x(code)) c
  where c.n <> 1;
  if v_missing is not null then raise exception 'C14 preflight: expected exactly one active MFIN interface for each of: %. Nothing was changed.', v_missing; end if;
  select string_agg(x.code, ', ') into v_missing
  from unnest(array['OWNER', 'ACCOUNTANT', 'MFIN_ADMIN', 'FINAD']) as x(code)
  where not exists (select 1 from admin.role r where r.role_code::text = x.code);
  if v_missing is not null then raise exception 'C14 preflight: role code(s) not found: %. Nothing was changed.', v_missing; end if;

  perform set_config('c14.journal_baseline',
    (select count(*) from mfin.journal_entry)::text || '/' || (select count(*) from mfin.journal_entry_line)::text, true);
end $$;

-- ============================================================================
-- PART 2 — Tables.
-- ============================================================================
create table mfin.import_stage_job (
  id               uuid primary key default gen_random_uuid(),
  organization_id  bigint not null references admin.organization (organization_id),
  import_type      text not null check (import_type in ('customer', 'vendor', 'project', 'account', 'open-ar', 'open-ap')),
  status           text not null default 'STAGED' check (status in ('STAGED', 'COMMITTED', 'DISCARDED', 'EXPIRED', 'FAILED')),
  file_name        text check (file_name is null or length(file_name) <= 255),
  file_sha256      text check (file_sha256 is null or file_sha256 ~ '^[0-9a-f]{64}$'),
  content_sha256   text not null check (content_sha256 ~ '^[0-9a-f]{64}$'),
  request_id       uuid,
  total_rows       integer not null check (total_rows between 1 and 5000),
  valid_rows       integer not null,
  rejected_rows    integer not null,
  staged_at        timestamptz not null default now(),
  staged_by        uuid not null,
  expires_at       timestamptz not null,
  committed_at     timestamptz,
  committed_by     uuid,
  import_job_id    uuid references mfin.import_job (id),
  commit_result    jsonb,
  closed_at        timestamptz,
  closed_by        uuid,
  close_reason     text,
  constraint chk_mfin_import_stage_job_state check (
    (status = 'STAGED' and committed_at is null and closed_at is null)
    or (status = 'COMMITTED' and committed_at is not null and committed_by is not null and import_job_id is not null and commit_result is not null)
    or (status in ('DISCARDED', 'EXPIRED', 'FAILED') and committed_at is null and closed_at is not null and btrim(coalesce(close_reason, '')) <> ''))
);
create unique index uq_mfin_import_stage_job_request on mfin.import_stage_job (organization_id, staged_by, request_id) where request_id is not null;
create unique index uq_mfin_import_stage_job_committed_content on mfin.import_stage_job (organization_id, import_type, content_sha256) where status = 'COMMITTED';
create index idx_mfin_import_stage_job_org_staged on mfin.import_stage_job (organization_id, staged_at desc);
create index idx_mfin_import_stage_job_import_job on mfin.import_stage_job (import_job_id);

create table mfin.import_stage_row (
  id             uuid primary key default gen_random_uuid(),
  job_id         uuid not null references mfin.import_stage_job (id),
  organization_id bigint not null references admin.organization (organization_id),
  row_number     integer not null,
  row_key        text,
  payload        jsonb,
  stage_status   text not null check (stage_status in ('VALID', 'REJECTED')),
  stage_issues   jsonb not null default '[]'::jsonb,
  commit_status  text check (commit_status in ('CREATED', 'REJECTED', 'FAILED', 'NOT_COMMITTED')),
  commit_issues  jsonb,
  record_id      uuid,
  constraint uq_mfin_import_stage_row unique (job_id, row_number)
);

comment on table mfin.import_stage_job is
  'C14: one staged import (Import Center). STAGED -> COMMITTED | DISCARDED | EXPIRED | FAILED. Written only by the fn_mfin_import_* RPCs. Never deleted.';
comment on table mfin.import_stage_row is
  'C14: the rows of a staged import with their stage and commit results. payload (the normalised row) is kept only while the job is STAGED. Never deleted.';

create or replace function mfin.fn_mfin_guard_import_stage_no_delete()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
begin
  raise exception 'Staged imports are never deleted; discard them with fn_mfin_import_discard.' using errcode = '42501';
end;
$function$;
revoke all on function mfin.fn_mfin_guard_import_stage_no_delete() from public, anon, authenticated;
create trigger trg_mfin_import_stage_job_no_delete before delete on mfin.import_stage_job
  for each row execute function mfin.fn_mfin_guard_import_stage_no_delete();
create trigger trg_mfin_import_stage_row_no_delete before delete on mfin.import_stage_row
  for each row execute function mfin.fn_mfin_guard_import_stage_no_delete();

alter table mfin.import_stage_job enable row level security;
alter table mfin.import_stage_row enable row level security;
create policy mfin_import_stage_job_active_organization_only on mfin.import_stage_job
  as restrictive for all to authenticated using (organization_id = admin.fn_caller_organization_id());
create policy mfin_import_stage_job_must_change_password_guard on mfin.import_stage_job
  as restrictive for all to authenticated using (admin.fn_session_must_change_password() is not true);
create policy mfin_import_stage_job_select on mfin.import_stage_job
  as permissive for select to authenticated using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ADM_IMPORT'], 'READ')));
create policy mfin_import_stage_row_active_organization_only on mfin.import_stage_row
  as restrictive for all to authenticated using (organization_id = admin.fn_caller_organization_id());
create policy mfin_import_stage_row_must_change_password_guard on mfin.import_stage_row
  as restrictive for all to authenticated using (admin.fn_session_must_change_password() is not true);
create policy mfin_import_stage_row_select on mfin.import_stage_row
  as permissive for select to authenticated using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ADM_IMPORT'], 'READ')));

revoke all on mfin.import_stage_job, mfin.import_stage_row from public, anon, authenticated;
grant select on mfin.import_stage_job, mfin.import_stage_row to authenticated;

-- ============================================================================
-- PART 3 — IMPORT for OWNER, ACCOUNTANT, MFIN_ADMIN, FINAD. Additive and ledgered (D1).
-- ============================================================================
with wanted as (
  select r.role_id, ai.interface_id, p.privilege_id
  from admin.role r
  cross join admin.privilege p
  join admin.application_interface ai on ai.status = true
   and ai.interface_code in ('MFIN_ADM_IMPORT', 'MFIN_MI_CUSTOMER', 'MFIN_MO_VENDOR', 'MFIN_ADM_PROJECT', 'MFIN_ADM_COA', 'MFIN_MI_INVOICE', 'MFIN_MO_INVOICE')
  join admin.application a on a.application_id = ai.application_id and a.application_code = 'MFIN' and a.status = true
  where r.role_code::text in ('OWNER', 'ACCOUNTANT', 'MFIN_ADMIN', 'FINAD') and p.privilege_code::text = 'IMPORT'
),
missing as (
  select w.* from wanted w
  where not exists (select 1 from admin.role_interface_privilege rip
                    where rip.role_id = w.role_id and rip.interface_id = w.interface_id and rip.privilege_id = w.privilege_id)
),
inserted as (
  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  select role_id, interface_id, privilege_id, 'ALLOW', true from missing
  returning role_id, interface_id, privilege_id
)
insert into mfin.migration_grant_ledger (migration_code, role_id, interface_id, privilege_id)
select 'C14', role_id, interface_id, privilege_id from inserted;

-- ============================================================================
-- PART 4 — Internal helpers (no client access) and the derived core.
-- ============================================================================

-- The one list of substitutions that turns the live core into the staged path's core.
create or replace function mfin.fn_mfin_import_center_core_patch()
returns table (ord int, old_text text, new_text text)
language sql
immutable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
  select * from (values
    (1, 'v_org := mfin.fn_mfin_write_org(''MFIN_ADM_IMPORT'', ''CREATE'');',
        'v_org := mfin.fn_mfin_write_org(''MFIN_ADM_IMPORT'', ''IMPORT'');'),
    (2, 'if not mfin.fn_mfin_has_privilege(v_org, array[v_screen], ''CREATE'') then',
        'if not mfin.fn_mfin_has_privilege(v_org, array[v_screen], ''IMPORT'') then'),
    (3, 'raise exception ''You can import % records only if you can create them by hand in this organization.'', v_entity',
        'raise exception ''You can import % records only with the IMPORT privilege on their own screen in this organization.'', v_entity'),
    -- D13: the open-ar already-in-the-tenant check, case-insensitive and also matching the "(dated <date>)" form.
    (4, 'and l.description = ''Opening balance — '' || v_key))',
        'and (upper(l.description) = upper(''Opening balance — '' || v_key) or upper(left(l.description, length(''Opening balance — '' || v_key) + 8)) = upper(''Opening balance — '' || v_key || '' (dated ''))))')
  ) as t(ord, old_text, new_text)
$function$;

-- The record type's own screen (D1).
create or replace function mfin.fn_mfin_import_center_screen(p_type text)
returns text
language sql
immutable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
  select case p_type when 'customer' then 'MFIN_MI_CUSTOMER' when 'vendor' then 'MFIN_MO_VENDOR'
                     when 'project' then 'MFIN_ADM_PROJECT' when 'account' then 'MFIN_ADM_COA'
                     when 'open-ar' then 'MFIN_MI_INVOICE' when 'open-ap' then 'MFIN_MO_INVOICE' end
$function$;

-- Who may stage, commit or discard: IMPORT on Import and on the record type's screen (D1), plus CREATE on the
-- invoice screen for open items (D2). Returns the active organization. Raises on every failure.
create or replace function mfin.fn_mfin_import_center_gate(p_type text)
returns bigint
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_screen text := mfin.fn_mfin_import_center_screen(p_type); v_org bigint;
begin
  if v_screen is null then
    raise exception 'Unknown import type "%". Supported: customer, vendor, project, account, open-ar, open-ap.', p_type
      using errcode = 'invalid_parameter_value';
  end if;
  -- Authenticated, active app user, active organization, IMPORT on MFIN_ADM_IMPORT.
  v_org := mfin.fn_mfin_write_org('MFIN_ADM_IMPORT', 'IMPORT');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  if admin.fn_caller_organization_id() is distinct from v_org then
    raise exception 'The current session has no organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array[v_screen], 'IMPORT') then
    raise exception 'Importing % records needs the IMPORT privilege on % in this organization.', p_type, v_screen using errcode = '42501';
  end if;
  if p_type in ('open-ar', 'open-ap') and not admin.fn_has_interface_privilege_in_org(v_org, array[v_screen], 'CREATE') then
    raise exception 'Importing % also needs CREATE on %: each row becomes a real % through the same function as one entered by hand.',
      p_type, v_screen, case p_type when 'open-ar' then 'invoice' else 'bill' end using errcode = '42501';
  end if;
  return v_org;
end;
$function$;

-- The live import's normalisation (trim every value, drop empty ones), applied to the whole file, rows in order.
create or replace function mfin.fn_mfin_import_center_normalise(p_rows jsonb)
returns jsonb
language sql
immutable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
  select coalesce(jsonb_agg(n.r order by e.o), '[]'::jsonb)
  from jsonb_array_elements(p_rows) with ordinality as e(v, o)
  cross join lateral (select coalesce(jsonb_object_agg(key, btrim(value)) filter (where btrim(value) <> ''), '{}'::jsonb) as r
                      from jsonb_each_text(e.v)) n
$function$;

-- D3: SHA-256 of the normalised rows in canonical order (sorted by their jsonb text, repeats kept).
create or replace function mfin.fn_mfin_import_center_content_hash(p_norm jsonb)
returns text
language sql
immutable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
  select encode(sha256(convert_to(coalesce((select jsonb_agg(e order by e::text) from jsonb_array_elements(p_norm) e), '[]'::jsonb)::text, 'UTF8')), 'hex')
$function$;

create or replace function mfin.fn_mfin_import_center_job_json(p_job uuid)
returns jsonb
language sql
stable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
  select jsonb_build_object('jobId', j.id, 'organizationId', j.organization_id, 'importType', j.import_type, 'status', j.status,
           'fileName', j.file_name, 'fileSha256', j.file_sha256, 'contentSha256', j.content_sha256, 'requestId', j.request_id,
           'total', j.total_rows, 'valid', j.valid_rows, 'rejected', j.rejected_rows,
           'stagedAt', j.staged_at, 'stagedBy', j.staged_by, 'expiresAt', j.expires_at,
           'expired', j.status = 'STAGED' and now() > j.expires_at,
           'canCommit', j.status = 'STAGED' and now() <= j.expires_at and j.rejected_rows = 0,
           'committedAt', j.committed_at, 'committedBy', j.committed_by, 'importJobId', j.import_job_id,
           'closedAt', j.closed_at, 'closedBy', j.closed_by, 'closeReason', j.close_reason)
  from mfin.import_stage_job j where j.id = p_job
$function$;

-- A refusal the user can act on (D9): audited, returned, not raised.
create or replace function mfin.fn_mfin_import_center_refuse(p_job uuid, p_type text, p_code text, p_message text, p_detail jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
begin
  perform mfin.fn_mfin_log_audit_event('IMPORT_REFUSED', 'import_stage_job', p_job,
    jsonb_build_object('refusal', p_code, 'importType', p_type, 'message', p_message) || coalesce(p_detail, '{}'::jsonb));
  return jsonb_build_object('outcome', 'REFUSED', 'jobId', p_job, 'importType', p_type,
    'refusal', jsonb_build_object('code', p_code, 'message', p_message))
    || coalesce(mfin.fn_mfin_import_center_job_json(p_job), '{}'::jsonb) || coalesce(p_detail, '{}'::jsonb);
end;
$function$;

revoke all on function mfin.fn_mfin_import_center_core_patch() from public, anon, authenticated;
revoke all on function mfin.fn_mfin_import_center_screen(text) from public, anon, authenticated;
revoke all on function mfin.fn_mfin_import_center_gate(text) from public, anon, authenticated;
revoke all on function mfin.fn_mfin_import_center_normalise(jsonb) from public, anon, authenticated;
revoke all on function mfin.fn_mfin_import_center_content_hash(jsonb) from public, anon, authenticated;
revoke all on function mfin.fn_mfin_import_center_job_json(uuid) from public, anon, authenticated;
revoke all on function mfin.fn_mfin_import_center_refuse(uuid, text, text, text, jsonb) from public, anon, authenticated;

-- The staged path's core: the LIVE fn_mfin_import_run_core with the four substitutions above, each exactly once.
do $$
declare v_def text; v_n int; k record;
begin
  v_def := pg_get_functiondef('mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'::regprocedure);
  v_n := (length(v_def) - length(replace(v_def, 'FUNCTION mfin.fn_mfin_import_run_core(', ''))) / length('FUNCTION mfin.fn_mfin_import_run_core(');
  if v_n <> 1 then raise exception 'C14: the core''s definition names itself % times, expected once.', v_n; end if;
  v_def := replace(v_def, 'FUNCTION mfin.fn_mfin_import_run_core(', 'FUNCTION mfin.fn_mfin_import_stage_core(');
  for k in select * from mfin.fn_mfin_import_center_core_patch() order by ord loop
    v_n := (length(v_def) - length(replace(v_def, k.old_text, ''))) / length(k.old_text);
    if v_n <> 1 then raise exception 'C14: substitution % found % time(s), expected once.', k.ord, v_n; end if;
    v_def := replace(v_def, k.old_text, k.new_text);
  end loop;
  execute v_def;
end $$;
revoke all on function mfin.fn_mfin_import_stage_core(text, text, jsonb, boolean) from public, anon, authenticated;
comment on function mfin.fn_mfin_import_stage_core(text, text, jsonb, boolean) is
  'C14: the live fn_mfin_import_run_core with fn_mfin_import_center_core_patch() applied (IMPORT instead of CREATE; the open-ar duplicate check of D13). Internal; called only by fn_mfin_import_stage / fn_mfin_import_commit. Regenerate (with a new file) if the live core changes; the C14 VERIFY shows whether it still matches.';

-- ============================================================================
-- PART 5 — The RPCs.
-- ============================================================================
create or replace function mfin.fn_mfin_import_stage(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_type text;
  v_org bigint;
  v_actor uuid := auth.uid();
  v_rows jsonb;
  v_norm jsonb;
  v_hash text;
  v_file_hash text;
  v_file text;
  v_request uuid;
  v_job uuid;
  v_prev text;
  v_res jsonb;
  v_committed uuid;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['importType', 'fileName', 'fileSha256', 'rows', 'requestId'], 'The import');
  v_type := lower(btrim(coalesce(p_payload->>'importType', '')));
  v_org := mfin.fn_mfin_import_center_gate(v_type);

  v_rows := p_payload->'rows';
  if v_rows is null or jsonb_typeof(v_rows) <> 'array' then raise exception 'The rows must be a list.' using errcode = 'invalid_parameter_value'; end if;
  if jsonb_array_length(v_rows) = 0 then raise exception 'The file has no rows to import.' using errcode = 'invalid_parameter_value'; end if;
  if jsonb_array_length(v_rows) > 5000 then
    raise exception 'At most 5,000 rows can be imported at once; this file has %. Split it.', jsonb_array_length(v_rows) using errcode = 'invalid_parameter_value';
  end if;
  if exists (select 1 from jsonb_array_elements(v_rows) r where jsonb_typeof(r) <> 'object') then
    raise exception 'Every row must be an object of field → value.' using errcode = 'invalid_parameter_value';
  end if;
  v_file := nullif(btrim(coalesce(p_payload->>'fileName', '')), '');
  if length(v_file) > 255 then raise exception 'The file name is longer than 255 characters.' using errcode = '23514'; end if;
  v_file_hash := lower(nullif(btrim(coalesce(p_payload->>'fileSha256', '')), ''));
  if v_file_hash is not null and v_file_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'fileSha256 must be the file''s SHA-256 as 64 hexadecimal characters.' using errcode = '23514';
  end if;
  v_request := nullif(p_payload->>'requestId', '')::uuid;

  -- Same caller, same requestId: the job already staged (D8).
  if v_request is not null then
    select j.id into v_job from mfin.import_stage_job j
    where j.organization_id = v_org and j.staged_by = v_actor and j.request_id = v_request;
    if v_job is not null then
      return jsonb_build_object('outcome', 'STAGED', 'alreadyStaged', true) || mfin.fn_mfin_import_center_job_json(v_job);
    end if;
  end if;

  perform pg_advisory_xact_lock(hashtextextended('mfin.import:' || v_org, 0));   -- D10
  v_norm := mfin.fn_mfin_import_center_normalise(v_rows);
  v_hash := mfin.fn_mfin_import_center_content_hash(v_norm);                      -- D3

  select j.id into v_committed from mfin.import_stage_job j
  where j.organization_id = v_org and j.import_type = v_type and j.content_sha256 = v_hash and j.status = 'COMMITTED';
  if v_committed is not null then                                                    -- D4
    return mfin.fn_mfin_import_center_refuse(null, v_type, 'DUPLICATE_CONTENT',
      'This content was already imported (job ' || v_committed || '). Import creates records; it never imports the same file twice.',
      jsonb_build_object('contentSha256', v_hash, 'committedJobId', v_committed));
  end if;

  -- Validate exactly as the live import does, as a dry run: nothing is written (D11).
  v_prev := coalesce(current_setting('mfin.import_context', true), '');
  perform set_config('mfin.import_context', 'on', true);
  v_res := mfin.fn_mfin_import_stage_core(v_type, v_file, v_norm, true);
  perform set_config('mfin.import_context', v_prev, true);

  insert into mfin.import_stage_job (organization_id, import_type, file_name, file_sha256, content_sha256, request_id,
                                     total_rows, valid_rows, rejected_rows, staged_by, expires_at)
  values (v_org, v_type, v_file, v_file_hash, v_hash, v_request, (v_res->>'total')::int, (v_res->>'valid')::int,
          (v_res->>'rejected')::int, v_actor, now() + interval '7 days')
  returning id into v_job;
  insert into mfin.import_stage_row (job_id, organization_id, row_number, row_key, payload, stage_status, stage_issues)
  select v_job, v_org, (r->>'rowNumber')::int, r->>'key', v_norm->((r->>'rowNumber')::int - 1), r->>'status', coalesce(r->'issues', '[]'::jsonb)
  from jsonb_array_elements(v_res->'rows') r;

  perform mfin.fn_mfin_log_audit_event('IMPORT_STAGED', 'import_stage_job', v_job,
    jsonb_build_object('importType', v_type, 'fileName', v_file, 'contentSha256', v_hash,
                       'total', v_res->'total', 'valid', v_res->'valid', 'rejected', v_res->'rejected'));

  return jsonb_build_object('outcome', 'STAGED', 'alreadyStaged', false) || mfin.fn_mfin_import_center_job_json(v_job)
    || jsonb_build_object('rows', (select jsonb_agg(jsonb_build_object('rowNumber', (r->>'rowNumber')::int, 'key', r->>'key',
                                                                      'status', r->>'status', 'issues', r->'issues') order by (r->>'rowNumber')::int)
                                   from jsonb_array_elements(v_res->'rows') r));
end;
$function$;

create or replace function mfin.fn_mfin_import_preview(p_payload jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_org bigint; v_job uuid; v_page int; v_size int; v_status text; v_rows jsonb; v_total bigint;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['jobId', 'status', 'page', 'pageSize'], 'The preview request');
  -- Authenticated, active app user, active organization, READ on MFIN_ADM_IMPORT.
  v_org := mfin.fn_mfin_read_org('MFIN_ADM_IMPORT');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  v_job := nullif(p_payload->>'jobId', '')::uuid;
  if v_job is null then raise exception 'A job is required.' using errcode = 'null_value_not_allowed'; end if;
  if not exists (select 1 from mfin.import_stage_job j where j.id = v_job and j.organization_id = v_org) then
    raise exception 'That import does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  v_status := upper(nullif(btrim(coalesce(p_payload->>'status', '')), ''));
  if v_status is not null and v_status not in ('VALID', 'REJECTED') then
    raise exception 'status must be VALID or REJECTED.' using errcode = 'invalid_parameter_value';
  end if;
  v_page := greatest(coalesce((p_payload->>'page')::int, 1), 1);
  v_size := least(greatest(coalesce((p_payload->>'pageSize')::int, 100), 1), 500);

  select count(*) into v_total from mfin.import_stage_row r where r.job_id = v_job and (v_status is null or r.stage_status = v_status);
  select coalesce(jsonb_agg(jsonb_build_object('rowNumber', x.row_number, 'key', x.row_key, 'data', x.payload,
           'stageStatus', x.stage_status, 'stageIssues', x.stage_issues, 'commitStatus', x.commit_status,
           'commitIssues', x.commit_issues, 'recordId', x.record_id) order by x.row_number), '[]'::jsonb)
    into v_rows
  from (select * from mfin.import_stage_row r where r.job_id = v_job and (v_status is null or r.stage_status = v_status)
        order by r.row_number limit v_size offset (v_page - 1) * v_size) x;

  return mfin.fn_mfin_import_center_job_json(v_job)
    || jsonb_build_object('rows', v_rows, 'rowTotal', v_total, 'page', v_page, 'pageSize', v_size);
end;
$function$;

create or replace function mfin.fn_mfin_import_jobs(p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_org bigint; v_type text; v_status text; v_page int; v_size int; v_rows jsonb; v_total bigint;
begin
  perform mfin.fn_mfin_assert_payload_keys(coalesce(p_query, '{}'::jsonb), array['importType', 'status', 'page', 'pageSize'], 'The job query');
  -- Authenticated, active app user, active organization, READ on MFIN_ADM_IMPORT.
  v_org := mfin.fn_mfin_read_org('MFIN_ADM_IMPORT');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  v_type := lower(nullif(btrim(coalesce(p_query->>'importType', '')), ''));
  v_status := upper(nullif(btrim(coalesce(p_query->>'status', '')), ''));
  v_page := greatest(coalesce((p_query->>'page')::int, 1), 1);
  v_size := least(greatest(coalesce((p_query->>'pageSize')::int, 50), 1), 200);

  select count(*) into v_total from mfin.import_stage_job j
  where j.organization_id = v_org and (v_type is null or j.import_type = v_type) and (v_status is null or j.status = v_status);
  select coalesce(jsonb_agg(mfin.fn_mfin_import_center_job_json(x.id) order by x.staged_at desc, x.id), '[]'::jsonb) into v_rows
  from (select j.id, j.staged_at from mfin.import_stage_job j
        where j.organization_id = v_org and (v_type is null or j.import_type = v_type) and (v_status is null or j.status = v_status)
        order by j.staged_at desc, j.id limit v_size offset (v_page - 1) * v_size) x;
  return jsonb_build_object('rows', v_rows, 'total', v_total, 'page', v_page, 'pageSize', v_size);
end;
$function$;

create or replace function mfin.fn_mfin_import_commit(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_job uuid;
  v_type text;
  v_org bigint;
  v_actor uuid := auth.uid();
  j record;
  v_norm jsonb;
  v_prev text;
  v_res jsonb;
  v_failed boolean := false;
  v_committed uuid;
  v_out jsonb;
  v_bad int;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['jobId'], 'The commit request');
  v_job := nullif(p_payload->>'jobId', '')::uuid;
  if v_job is null then raise exception 'A job is required.' using errcode = 'null_value_not_allowed'; end if;
  -- The privilege depends on the job's type; reading the type first reveals nothing (the gate below refuses
  -- a job of another organization exactly like a missing one).
  select import_type into v_type from mfin.import_stage_job where id = v_job;
  v_org := mfin.fn_mfin_import_center_gate(coalesce(v_type, 'customer'));

  perform pg_advisory_xact_lock(hashtextextended('mfin.import:' || v_org, 0));   -- D10
  select * into j from mfin.import_stage_job where id = v_job for update;
  if j.id is null or j.organization_id <> v_org then
    raise exception 'That import does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;

  if j.status = 'COMMITTED' then                                                     -- D8
    return j.commit_result || jsonb_build_object('alreadyCommitted', true);
  end if;
  if j.status <> 'STAGED' then
    return mfin.fn_mfin_import_center_refuse(v_job, j.import_type, 'NOT_STAGED',
      format('This import is %s, so it cannot be committed. Stage the file again.', j.status));
  end if;
  if now() > j.expires_at then                                                       -- D5
    update mfin.import_stage_job set status = 'EXPIRED', closed_at = now(), closed_by = v_actor,
           close_reason = 'Expired: staged ' || to_char(j.staged_at at time zone 'UTC', 'YYYY-MM-DD HH24:MI "UTC"') || ', not committed within 7 days.'
     where id = v_job;
    update mfin.import_stage_row set payload = null where job_id = v_job;
    return mfin.fn_mfin_import_center_refuse(v_job, j.import_type, 'EXPIRED',
      'This import was staged more than 7 days ago and has expired. Stage the file again.');
  end if;
  select k.id into v_committed from mfin.import_stage_job k
  where k.organization_id = v_org and k.import_type = j.import_type and k.content_sha256 = j.content_sha256 and k.status = 'COMMITTED';
  if v_committed is not null then                                                    -- D4
    update mfin.import_stage_job set status = 'FAILED', closed_at = now(), closed_by = v_actor,
           close_reason = 'The same content was already committed by job ' || v_committed || '.'
     where id = v_job;
    update mfin.import_stage_row set payload = null where job_id = v_job;
    return mfin.fn_mfin_import_center_refuse(v_job, j.import_type, 'DUPLICATE_CONTENT',
      'This content was already imported (job ' || v_committed || '). Import creates records; it never imports the same file twice.',
      jsonb_build_object('committedJobId', v_committed));
  end if;

  select coalesce(jsonb_agg(r.payload order by r.row_number), '[]'::jsonb) into v_norm from mfin.import_stage_row r where r.job_id = v_job;
  if mfin.fn_mfin_import_center_content_hash(v_norm) <> j.content_sha256 then
    raise exception 'Internal: the staged rows of import % no longer match their content hash.', v_job;
  end if;

  -- Re-validate every row against current data and write them, all or none (D7).
  v_prev := coalesce(current_setting('mfin.import_context', true), '');
  begin
    perform set_config('mfin.import_context', 'on', true);
    v_res := mfin.fn_mfin_import_stage_core(j.import_type, j.file_name, v_norm, false);
    perform set_config('mfin.import_context', v_prev, true);
    if coalesce((v_res->>'rejected')::int, 0) + coalesce((v_res->>'failed')::int, 0) > 0
       or coalesce((v_res->>'created')::int, 0) <> j.total_rows then
      raise exception using errcode = 'P0001', message = 'c14-nothing-committed';
    end if;
  exception when raise_exception then
    if sqlerrm <> 'c14-nothing-committed' then raise; end if;
    v_failed := true;   -- every write of this attempt, including the live import's own history rows, is undone
  end;

  if v_failed then
    v_out := (select jsonb_agg(jsonb_build_object('rowNumber', (r->>'rowNumber')::int, 'key', r->>'key',
                 'status', case when r->>'status' = 'CREATED' then 'NOT_COMMITTED' else r->>'status' end,
                 'issues', case when r->>'status' = 'CREATED'
                                then jsonb_build_array(jsonb_build_object('code', 'NOT_COMMITTED', 'fieldKey', null,
                                       'message', 'This row is valid but was not written because other rows failed.'))
                                else r->'issues' end) order by (r->>'rowNumber')::int)
              from jsonb_array_elements(v_res->'rows') r);
    update mfin.import_stage_row s
       set commit_status = x->>'status', commit_issues = x->'issues', record_id = null, payload = null
      from jsonb_array_elements(v_out) x where s.job_id = v_job and s.row_number = (x->>'rowNumber')::int;
    v_bad := coalesce((v_res->>'rejected')::int, 0) + coalesce((v_res->>'failed')::int, 0);
    update mfin.import_stage_job set status = 'FAILED', closed_at = now(), closed_by = v_actor,
           close_reason = format('Commit re-validation failed: %s of %s row(s) rejected or failed; nothing was written.', v_bad, j.total_rows)
     where id = v_job;
    return mfin.fn_mfin_import_center_refuse(v_job, j.import_type, 'VALIDATION_FAILED',
      format('%s of %s row(s) failed when re-checked against current data. Nothing was imported.', v_bad, j.total_rows),
      jsonb_build_object('rows', v_out, 'rejected', (v_res->>'rejected')::int, 'failed', (v_res->>'failed')::int));
  end if;

  update mfin.import_stage_row s
     set commit_status = 'CREATED', commit_issues = '[]'::jsonb, record_id = (x->>'recordId')::uuid, payload = null
    from jsonb_array_elements(v_res->'rows') x where s.job_id = v_job and s.row_number = (x->>'rowNumber')::int;
  v_out := jsonb_build_object('outcome', 'COMMITTED', 'jobId', v_job, 'importType', j.import_type, 'status', 'COMMITTED',
             'importJobId', v_res->'jobId', 'total', j.total_rows, 'created', (v_res->>'created')::int,
             'rows', (select jsonb_agg(jsonb_build_object('rowNumber', (r->>'rowNumber')::int, 'key', r->>'key',
                                                          'status', 'CREATED', 'recordId', r->'recordId') order by (r->>'rowNumber')::int)
                      from jsonb_array_elements(v_res->'rows') r),
             'alreadyCommitted', false);
  update mfin.import_stage_job set status = 'COMMITTED', committed_at = now(), committed_by = v_actor,
         import_job_id = (v_res->>'jobId')::uuid, commit_result = v_out - 'alreadyCommitted'
   where id = v_job;
  perform mfin.fn_mfin_log_audit_event('IMPORT_COMMITTED', 'import_stage_job', v_job,
    jsonb_build_object('importType', j.import_type, 'contentSha256', j.content_sha256, 'created', (v_res->>'created')::int,
                       'importJobId', v_res->'jobId'));
  return v_out;
end;
$function$;

create or replace function mfin.fn_mfin_import_discard(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_job uuid; v_type text; v_org bigint; v_actor uuid := auth.uid(); v_reason text; j record;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['jobId', 'reason'], 'The discard request');
  v_job := nullif(p_payload->>'jobId', '')::uuid;
  if v_job is null then raise exception 'A job is required.' using errcode = 'null_value_not_allowed'; end if;
  v_reason := nullif(btrim(coalesce(p_payload->>'reason', '')), '');
  if length(v_reason) > 500 then raise exception 'The reason is longer than 500 characters.' using errcode = '23514'; end if;
  select import_type into v_type from mfin.import_stage_job where id = v_job;
  v_org := mfin.fn_mfin_import_center_gate(coalesce(v_type, 'customer'));

  select * into j from mfin.import_stage_job where id = v_job for update;
  if j.id is null or j.organization_id <> v_org then
    raise exception 'That import does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if j.status = 'DISCARDED' then
    return jsonb_build_object('outcome', 'DISCARDED', 'alreadyDiscarded', true) || mfin.fn_mfin_import_center_job_json(v_job);
  end if;
  if j.status = 'COMMITTED' then
    return mfin.fn_mfin_import_center_refuse(v_job, j.import_type, 'COMMITTED_CANNOT_BE_DISCARDED',
      'This import is committed; its records exist and are changed or removed on their own screens.');
  end if;
  if j.status <> 'STAGED' then
    return mfin.fn_mfin_import_center_refuse(v_job, j.import_type, 'NOT_STAGED',
      format('This import is already %s.', j.status));
  end if;

  update mfin.import_stage_job set status = 'DISCARDED', closed_at = now(), closed_by = v_actor,
         close_reason = coalesce(v_reason, 'Discarded.') where id = v_job;
  update mfin.import_stage_row set payload = null where job_id = v_job;
  perform mfin.fn_mfin_log_audit_event('IMPORT_DISCARDED', 'import_stage_job', v_job,
    jsonb_build_object('importType', j.import_type, 'contentSha256', j.content_sha256, 'reason', v_reason));
  return jsonb_build_object('outcome', 'DISCARDED', 'alreadyDiscarded', false) || mfin.fn_mfin_import_center_job_json(v_job);
end;
$function$;

comment on function mfin.fn_mfin_import_stage(jsonb) is
  'C14: validate an import file exactly as the live import does and stage it (IMPORT on MFIN_ADM_IMPORT and on the record type''s screen). Writes no business record and no journal. Refuses content already committed.';
comment on function mfin.fn_mfin_import_preview(jsonb) is 'C14: one staged import and its rows (READ on MFIN_ADM_IMPORT).';
comment on function mfin.fn_mfin_import_jobs(jsonb) is 'C14: the staged imports of the active organization (READ on MFIN_ADM_IMPORT).';
comment on function mfin.fn_mfin_import_commit(jsonb) is
  'C14: re-validate a staged import against current data and write every row, or none. Idempotent on a committed job. Refuses expired jobs and content already committed.';
comment on function mfin.fn_mfin_import_discard(jsonb) is 'C14: close a staged import unwritten and clear its row data.';

revoke all on function mfin.fn_mfin_import_stage(jsonb) from public, anon;
revoke all on function mfin.fn_mfin_import_preview(jsonb) from public, anon;
revoke all on function mfin.fn_mfin_import_jobs(jsonb) from public, anon;
revoke all on function mfin.fn_mfin_import_commit(jsonb) from public, anon;
revoke all on function mfin.fn_mfin_import_discard(jsonb) from public, anon;
grant execute on function mfin.fn_mfin_import_stage(jsonb) to authenticated;
grant execute on function mfin.fn_mfin_import_preview(jsonb) to authenticated;
grant execute on function mfin.fn_mfin_import_jobs(jsonb) to authenticated;
grant execute on function mfin.fn_mfin_import_commit(jsonb) to authenticated;
grant execute on function mfin.fn_mfin_import_discard(jsonb) to authenticated;

-- ============================================================================
-- PART 6 — Closing assertions (catalog and table reads only; nothing reads auth.uid()).
-- ============================================================================
do $$
declare v_bad text; v_count int; v_src text; v_expected text; k record;
begin
  if (select count(*) from mfin.journal_entry)::text || '/' || (select count(*) from mfin.journal_entry_line)::text
     <> current_setting('c14.journal_baseline') then
    raise exception 'Journal tables changed during C14.';
  end if;

  -- The derived core is exactly the live core with the three substitutions.
  select p.prosrc into v_expected from pg_proc p where p.oid = 'mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'::regprocedure;
  for k in select * from mfin.fn_mfin_import_center_core_patch() order by ord loop v_expected := replace(v_expected, k.old_text, k.new_text); end loop;
  select p.prosrc into v_src from pg_proc p where p.oid = 'mfin.fn_mfin_import_stage_core(text,text,jsonb,boolean)'::regprocedure;
  if v_src is distinct from v_expected or position('''CREATE''' in v_src) > 0 then
    raise exception 'fn_mfin_import_stage_core is not the live core with the C14 substitutions.';
  end if;

  -- Tables: RLS on, three policies each, SELECT only for authenticated, nothing for anon.
  select string_agg(t, ', ') into v_bad
  from unnest(array['import_stage_job', 'import_stage_row']) t
  where not (select c.relrowsecurity from pg_class c where c.oid = ('mfin.' || t)::regclass)
     or (select count(*) from pg_policies p where p.schemaname = 'mfin' and p.tablename = t) <> 3
     or not has_table_privilege('authenticated', 'mfin.' || t, 'select')
     or has_table_privilege('authenticated', 'mfin.' || t, 'insert') or has_table_privilege('authenticated', 'mfin.' || t, 'update')
     or has_table_privilege('authenticated', 'mfin.' || t, 'delete') or has_table_privilege('anon', 'mfin.' || t, 'select');
  if v_bad is not null then raise exception 'RLS / table privileges are wrong on: mfin.%.', v_bad; end if;

  -- Functions: SECURITY DEFINER, fixed search_path; the five RPCs for authenticated only, the rest for nobody.
  select string_agg(p.proname, ', ') into v_bad
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin'
    and (p.proname like 'fn_mfin_import_center_%' or p.proname in ('fn_mfin_import_stage', 'fn_mfin_import_preview', 'fn_mfin_import_jobs',
         'fn_mfin_import_commit', 'fn_mfin_import_discard', 'fn_mfin_import_stage_core', 'fn_mfin_guard_import_stage_no_delete'))
    and (not p.prosecdef or not exists (select 1 from unnest(p.proconfig) c where c like 'search_path=%')
         or has_function_privilege('anon', p.oid, 'execute')
         or has_function_privilege('authenticated', p.oid, 'execute')
              <> (p.proname in ('fn_mfin_import_stage', 'fn_mfin_import_preview', 'fn_mfin_import_jobs', 'fn_mfin_import_commit', 'fn_mfin_import_discard')));
  if v_bad is not null then raise exception 'Function attributes or execute grants are wrong on: %.', v_bad; end if;
  select count(*) into v_count from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin'
    and (p.proname like 'fn_mfin_import_center_%' or p.proname in ('fn_mfin_import_stage', 'fn_mfin_import_preview', 'fn_mfin_import_jobs',
         'fn_mfin_import_commit', 'fn_mfin_import_discard', 'fn_mfin_import_stage_core', 'fn_mfin_guard_import_stage_no_delete'));
  if v_count <> 14 then raise exception 'Expected 14 C14 functions, found %.', v_count; end if;

  -- The old path is untouched and still callable.
  if not has_function_privilege('authenticated', 'mfin.fn_mfin_import_run(text,text,jsonb,boolean)', 'execute') then
    raise exception 'fn_mfin_import_run is no longer executable by authenticated.';
  end if;

  -- Grants: every one of the four roles holds an active IMPORT on all seven interfaces; the ledger holds only IMPORT.
  select string_agg(r.role_code::text || '/' || ai.interface_code, ', ') into v_bad
  from admin.role r
  cross join admin.application_interface ai
  join admin.application a on a.application_id = ai.application_id and a.application_code = 'MFIN'
  where r.role_code::text in ('OWNER', 'ACCOUNTANT', 'MFIN_ADMIN', 'FINAD') and ai.status = true
    and ai.interface_code in ('MFIN_ADM_IMPORT', 'MFIN_MI_CUSTOMER', 'MFIN_MO_VENDOR', 'MFIN_ADM_PROJECT', 'MFIN_ADM_COA', 'MFIN_MI_INVOICE', 'MFIN_MO_INVOICE')
    and not exists (select 1 from admin.role_interface_privilege rip join admin.privilege p on p.privilege_id = rip.privilege_id
                    where rip.role_id = r.role_id and rip.interface_id = ai.interface_id and p.privilege_code::text = 'IMPORT'
                      and rip.effect = 'ALLOW' and rip.status = true);
  if v_bad is not null then raise exception 'IMPORT is missing or not an active ALLOW for: %.', v_bad; end if;
  if exists (select 1 from mfin.migration_grant_ledger g join admin.privilege p on p.privilege_id = g.privilege_id
             join admin.role r on r.role_id = g.role_id
             where g.migration_code = 'C14' and (p.privilege_code::text <> 'IMPORT' or r.role_code::text not in ('OWNER', 'ACCOUNTANT', 'MFIN_ADMIN', 'FINAD'))) then
    raise exception 'C14 ledgered a grant outside IMPORT for the four roles.';
  end if;

  select count(*) into v_count from mfin.migration_grant_ledger where migration_code = 'C14';
  raise notice 'C14 applied: staged import path (5 RPCs, 2 tables), fn_mfin_import_stage_core derived from the live core, % new IMPORT grant row(s); fn_mfin_import_run unchanged; no journal touched.', v_count;
end $$;

notify pgrst, 'reload schema';

commit;
