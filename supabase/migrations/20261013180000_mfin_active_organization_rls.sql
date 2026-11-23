-- MFin rows are visible and writable ONLY in the caller's ACTIVE organization, decided by the database.
--
-- DEPENDS ON 20260930280000 (admin.fn_caller_organization_id) and every mfin RLS migration through 20261007210000.
-- NOT APPLIED to any database. Rehearse on a Supabase branch first, run the isolation probe before and after, then apply to live.
-- ROLLBACK: supabase/rollbacks/20261013180000_mfin_active_organization_rls_rollback.sql
--
-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- WHY THIS EXISTS
-- ═══════════════════════════════════════════════════════════════════════════════════════════
--   Every mfin read/write policy admits a row when the caller holds the right interface privilege in ANY organization they belong to:
--   `organization_id = ANY (mfin.fn_mfin_privileged_orgs(codes, privilege))`, and `fn_mfin_privileged_orgs` unions every organization
--   the caller has an active role in (020260930237000 made it an array on purpose, for the Organization Hub's cross-tenant provider
--   screens — see that file's own header). A user privileged in four organizations therefore reads and writes all four at once through
--   PostgREST, whichever organization is "active" (`admin.fn_caller_organization_id()`). The screens filter to the active organization —
--   `mfin-master-data.gateway.ts`'s own header says so — but that is the UI hiding data, not the database withholding it: a direct API
--   request for organization B's customers while organization A is active succeeds.
--
--   This is the EXACT bug `20260930290000_wfo_active_organization_rls.sql` closed for schema `wfo`, by the same mechanism, for the same
--   reason, with the same wording in its own header. That migration's comment says "admin.* and mfin.* tables are deliberately NOT
--   changed" — true of what 290000 did, not a claim that mfin has no such hole. This file is the mfin (and two mfin-governed admin
--   table) half of the same fix, four weeks later.
--
-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- WHAT THIS FILE DOES
-- ═══════════════════════════════════════════════════════════════════════════════════════════
--   PART A — every row-security-enabled table in schema `mfin` that carries its OWN `organization_id` column gets a RESTRICTIVE policy
--     `mfin_active_organization_only`: `organization_id IS NULL OR organization_id = admin.fn_caller_organization_id()`. Discovered by a
--     loop, not enumerated — exactly 290000's mechanism, scoped to `mfin`. A RESTRICTIVE policy is ANDed with the existing permissive
--     ones, so it can only NARROW access: it never admits a row a permissive policy refused, and it touches no existing policy's text.
--
--   PART B — the thirteen `mfin` tables that have NO `organization_id` of their own and reach their organization through a parent (the
--     "parent" tenancy noted in `mfin-master-data.gateway.ts`'s own `Tenancy` type) get the same RESTRICTIVE policy, written out
--     literally per table because each one's path to an organization is a different join — exactly how `20260913100000` and
--     `20260913200000` wrote the `fn_mfin_org_of_*` helpers this part reuses, never duplicates:
--       account, service_item                 -> fn_mfin_org_of_chart_of_accounts(chart_of_accounts_id)
--       fiscal_year                           -> fn_mfin_org_of_fiscal_calendar(fiscal_calendar_id)
--       accounting_period                     -> fn_mfin_org_of_fiscal_year(fiscal_year_id)
--       tax_rate                              -> fn_mfin_org_of_tax_rate(tax_category_id, tax_jurisdiction_id)
--       ar_invoice_line                       -> fn_mfin_org_of_ar_invoice(ar_invoice_id)
--       ap_invoice_line                       -> fn_mfin_org_of_ap_invoice(ap_invoice_id)
--       payment_allocation                    -> fn_mfin_org_of_payment_allocation(payment_id, ap_invoice_id)
--       receipt_allocation                    -> fn_mfin_org_of_receipt_allocation(receipt_id, ar_invoice_id)
--       ar_credit_note_line, ap_credit_note_line, import_row, project_vendor
--                                              -> no helper exists for these four; their SELECT policies already join inline to the
--                                                 parent (`exists (select 1 from mfin.<parent> h where h.id = <fk> and ...)`), so the
--                                                 restrictive policy repeats the identical join rather than inventing a fifth helper.
--
--   PART C — exactly two `admin`-schema tables that are MFin-governed master data living outside the `mfin` schema (re-homed there,
--     per `20260930238000`'s own header), confirmed to carry the identical `fn_mfin_privileged_orgs` leak:
--       admin.organization_location  (MFIN_ADM_LOCATION)
--       admin.code_value             (MFIN_ADM_CODELIST / MFIN_MI_PAYMENT / MFIN_MO_PAYMENT; `admin.code_list` is deliberately global —
--                                     no `organization_id` — and is untouched, exactly as `20260930238000`'s header says it should be)
--     No other `admin` table is touched. In particular `admin.organization`, `admin.user_organization`, `admin.user_context` and the
--     Organization Hub / provider screens stay cross-organization on purpose — that is how the organization switcher and platform-root
--     administration keep working, and narrowing them is explicitly out of scope (`admin.fn_authorized_organizations` is a CONTROL-PLANE
--     read, not a business-data gate, by its own `comment on function`).
--
-- ⚠️ WHAT THIS DOES NOT COVER (recorded, not hidden):
--    * SECURITY DEFINER routines bypass row security by design. Every mfin write RPC (`fn_mfin_read_org`, `fn_mfin_write_org`,
--      `fn_mfin_import_run`, the posting/void/credit functions) already derives the organization itself from
--      `admin.fn_caller_organization_id()` and never accepts one from the caller — confirmed by reading each one, not assumed. This
--      migration closes the direct PostgREST path; it was never needed on the RPC path, which is why there is no new
--      `fn_mfin_assert_active_org` helper here: `fn_mfin_assert_tenant_fk` (20260914100000) already does the equivalent check for the
--      write paths that accept a related id from the caller, and duplicating it would be a second, weaker copy of a rule the RPCs own.
--    * `mfin.journal_entry_line` is NOT given the Part B treatment. It has zero permissive policies today (RLS enabled, confirmed by
--      `20260930235000` Finding F4 — "today RLS refuses"), so it is already fully closed and there is nothing to narrow. Unlike
--      `project_vendor` (confirmed `project_id -> project.id` by six cascade-delete migrations), no migration anywhere names
--      `journal_entry_line`'s join column, so writing its predicate here would be a guess on a ledger table. Confirm the column against
--      the live schema and add it in a follow-up migration; it is a no-op either way until it has a write policy.
--    * Tables with row security DISABLED, and tables with no `organization_id` column and no listed parent, are not touched.
--    * A platform administrator now reads mfin rows of ONE organization at a time — the active one — through PostgREST, matching the
--      WFO precedent. Cross-organization reporting needs its own reviewed function, same as WFO.
--    * Policy NAME is `mfin_active_organization_only`, deliberately NOT the bare `active_organization_only` `20260930290000` used: that
--      migration's own rollback has a global (not schema-scoped) post-condition — `if exists (select 1 from pg_policies where
--      policyname = 'active_organization_only')` — that would misfire against this migration's policies if both are ever live and WFO's
--      is rolled back first. A distinct name keeps the two migrations' rollbacks independent.

begin;

-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- PART 0: PREFLIGHT — resolve every function and column this migration depends on, by name, before touching a policy
-- ═══════════════════════════════════════════════════════════════════════════════════════════
do $$
begin
  if to_regprocedure('admin.fn_caller_organization_id()') is null then
    raise exception '20261013180000 requires admin.fn_caller_organization_id() (20260930230000 / 20260930280000).';
  end if;
  if to_regprocedure('mfin.fn_mfin_org_of_chart_of_accounts(uuid)') is null
     or to_regprocedure('mfin.fn_mfin_org_of_fiscal_calendar(uuid)') is null
     or to_regprocedure('mfin.fn_mfin_org_of_fiscal_year(uuid)') is null
     or to_regprocedure('mfin.fn_mfin_org_of_tax_rate(uuid,uuid)') is null
     or to_regprocedure('mfin.fn_mfin_org_of_ar_invoice(uuid)') is null
     or to_regprocedure('mfin.fn_mfin_org_of_ap_invoice(uuid)') is null
     or to_regprocedure('mfin.fn_mfin_org_of_payment_allocation(uuid,uuid)') is null
     or to_regprocedure('mfin.fn_mfin_org_of_receipt_allocation(uuid,uuid)') is null then
    raise exception '20261013180000 requires every fn_mfin_org_of_* helper from 20260913100000 / 20260913200000.';
  end if;
  if to_regclass('mfin.account') is null or to_regclass('mfin.service_item') is null
     or to_regclass('mfin.fiscal_year') is null or to_regclass('mfin.accounting_period') is null
     or to_regclass('mfin.tax_rate') is null
     or to_regclass('mfin.ar_invoice_line') is null or to_regclass('mfin.ap_invoice_line') is null
     or to_regclass('mfin.payment_allocation') is null or to_regclass('mfin.receipt_allocation') is null
     or to_regclass('mfin.ar_credit_note_line') is null or to_regclass('mfin.ap_credit_note_line') is null
     or to_regclass('mfin.import_row') is null or to_regclass('mfin.project_vendor') is null
     or to_regclass('admin.organization_location') is null or to_regclass('admin.code_value') is null then
    raise exception '20261013180000: one of the Part B/C tables is missing. Nothing was changed.';
  end if;
  -- The exact FK columns Part B's literal predicates name, checked by name so a renamed column fails loudly here rather than
  -- silently writing a policy that references a column that no longer exists.
  if not exists (select 1 from pg_attribute where attrelid = 'mfin.account'::regclass and attname = 'chart_of_accounts_id' and not attisdropped)
     or not exists (select 1 from pg_attribute where attrelid = 'mfin.service_item'::regclass and attname = 'chart_of_accounts_id' and not attisdropped)
     or not exists (select 1 from pg_attribute where attrelid = 'mfin.fiscal_year'::regclass and attname = 'fiscal_calendar_id' and not attisdropped)
     or not exists (select 1 from pg_attribute where attrelid = 'mfin.accounting_period'::regclass and attname = 'fiscal_year_id' and not attisdropped)
     or not exists (select 1 from pg_attribute where attrelid = 'mfin.tax_rate'::regclass and attname = 'tax_category_id' and not attisdropped)
     or not exists (select 1 from pg_attribute where attrelid = 'mfin.tax_rate'::regclass and attname = 'tax_jurisdiction_id' and not attisdropped)
     or not exists (select 1 from pg_attribute where attrelid = 'mfin.ar_invoice_line'::regclass and attname = 'ar_invoice_id' and not attisdropped)
     or not exists (select 1 from pg_attribute where attrelid = 'mfin.ap_invoice_line'::regclass and attname = 'ap_invoice_id' and not attisdropped)
     or not exists (select 1 from pg_attribute where attrelid = 'mfin.payment_allocation'::regclass and attname = 'payment_id' and not attisdropped)
     or not exists (select 1 from pg_attribute where attrelid = 'mfin.payment_allocation'::regclass and attname = 'ap_invoice_id' and not attisdropped)
     or not exists (select 1 from pg_attribute where attrelid = 'mfin.receipt_allocation'::regclass and attname = 'receipt_id' and not attisdropped)
     or not exists (select 1 from pg_attribute where attrelid = 'mfin.receipt_allocation'::regclass and attname = 'ar_invoice_id' and not attisdropped)
     or not exists (select 1 from pg_attribute where attrelid = 'mfin.ar_credit_note_line'::regclass and attname = 'ar_credit_note_id' and not attisdropped)
     or not exists (select 1 from pg_attribute where attrelid = 'mfin.ap_credit_note_line'::regclass and attname = 'ap_credit_note_id' and not attisdropped)
     or not exists (select 1 from pg_attribute where attrelid = 'mfin.import_row'::regclass and attname = 'import_job_id' and not attisdropped)
     or not exists (select 1 from pg_attribute where attrelid = 'mfin.project_vendor'::regclass and attname = 'project_id' and not attisdropped) then
    raise exception '20261013180000: a Part B foreign-key column has been renamed or removed. Nothing was changed.';
  end if;
  raise notice '20261013180000 PREFLIGHT PASSED.';
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- PART A: every row-secured mfin table with its OWN organization_id — discovered, not enumerated (same mechanism as 20260930290000)
-- ═══════════════════════════════════════════════════════════════════════════════════════════
do $$
declare
  r record;
  v_count integer := 0;
begin
  for r in
    select n.nspname as s, c.relname as t
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'mfin' and c.relkind in ('r', 'p') and c.relrowsecurity
      and exists (select 1 from pg_attribute a where a.attrelid = c.oid and a.attname = 'organization_id' and a.attnum > 0 and not a.attisdropped)
  loop
    execute format('drop policy if exists mfin_active_organization_only on %I.%I', r.s, r.t);
    execute format(
      'create policy mfin_active_organization_only on %I.%I as restrictive for all to authenticated
         using (organization_id is null or organization_id = (select admin.fn_caller_organization_id()))
         with check (organization_id is null or organization_id = (select admin.fn_caller_organization_id()))', r.s, r.t);
    v_count := v_count + 1;
  end loop;
  raise notice '20261013180000 PART A: mfin_active_organization_only applied to % direct mfin tables.', v_count;
  if v_count = 0 then
    raise exception 'No row-security-enabled mfin table with an organization_id was found; nothing was protected.';
  end if;
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- PART B: the thirteen mfin tables that reach their organization through a parent — written out literally, one per table
-- ═══════════════════════════════════════════════════════════════════════════════════════════
drop policy if exists mfin_active_organization_only on mfin.account;
create policy mfin_active_organization_only on mfin.account as restrictive for all to authenticated
  using (mfin.fn_mfin_org_of_chart_of_accounts(chart_of_accounts_id) = (select admin.fn_caller_organization_id()))
  with check (mfin.fn_mfin_org_of_chart_of_accounts(chart_of_accounts_id) = (select admin.fn_caller_organization_id()));

drop policy if exists mfin_active_organization_only on mfin.service_item;
create policy mfin_active_organization_only on mfin.service_item as restrictive for all to authenticated
  using (mfin.fn_mfin_org_of_chart_of_accounts(chart_of_accounts_id) = (select admin.fn_caller_organization_id()))
  with check (mfin.fn_mfin_org_of_chart_of_accounts(chart_of_accounts_id) = (select admin.fn_caller_organization_id()));

drop policy if exists mfin_active_organization_only on mfin.fiscal_year;
create policy mfin_active_organization_only on mfin.fiscal_year as restrictive for all to authenticated
  using (mfin.fn_mfin_org_of_fiscal_calendar(fiscal_calendar_id) = (select admin.fn_caller_organization_id()))
  with check (mfin.fn_mfin_org_of_fiscal_calendar(fiscal_calendar_id) = (select admin.fn_caller_organization_id()));

drop policy if exists mfin_active_organization_only on mfin.accounting_period;
create policy mfin_active_organization_only on mfin.accounting_period as restrictive for all to authenticated
  using (mfin.fn_mfin_org_of_fiscal_year(fiscal_year_id) = (select admin.fn_caller_organization_id()))
  with check (mfin.fn_mfin_org_of_fiscal_year(fiscal_year_id) = (select admin.fn_caller_organization_id()));

drop policy if exists mfin_active_organization_only on mfin.tax_rate;
create policy mfin_active_organization_only on mfin.tax_rate as restrictive for all to authenticated
  using (mfin.fn_mfin_org_of_tax_rate(tax_category_id, tax_jurisdiction_id) = (select admin.fn_caller_organization_id()))
  with check (mfin.fn_mfin_org_of_tax_rate(tax_category_id, tax_jurisdiction_id) = (select admin.fn_caller_organization_id()));

drop policy if exists mfin_active_organization_only on mfin.ar_invoice_line;
create policy mfin_active_organization_only on mfin.ar_invoice_line as restrictive for all to authenticated
  using (mfin.fn_mfin_org_of_ar_invoice(ar_invoice_id) = (select admin.fn_caller_organization_id()))
  with check (mfin.fn_mfin_org_of_ar_invoice(ar_invoice_id) = (select admin.fn_caller_organization_id()));

drop policy if exists mfin_active_organization_only on mfin.ap_invoice_line;
create policy mfin_active_organization_only on mfin.ap_invoice_line as restrictive for all to authenticated
  using (mfin.fn_mfin_org_of_ap_invoice(ap_invoice_id) = (select admin.fn_caller_organization_id()))
  with check (mfin.fn_mfin_org_of_ap_invoice(ap_invoice_id) = (select admin.fn_caller_organization_id()));

drop policy if exists mfin_active_organization_only on mfin.payment_allocation;
create policy mfin_active_organization_only on mfin.payment_allocation as restrictive for all to authenticated
  using (mfin.fn_mfin_org_of_payment_allocation(payment_id, ap_invoice_id) = (select admin.fn_caller_organization_id()))
  with check (mfin.fn_mfin_org_of_payment_allocation(payment_id, ap_invoice_id) = (select admin.fn_caller_organization_id()));

drop policy if exists mfin_active_organization_only on mfin.receipt_allocation;
create policy mfin_active_organization_only on mfin.receipt_allocation as restrictive for all to authenticated
  using (mfin.fn_mfin_org_of_receipt_allocation(receipt_id, ar_invoice_id) = (select admin.fn_caller_organization_id()))
  with check (mfin.fn_mfin_org_of_receipt_allocation(receipt_id, ar_invoice_id) = (select admin.fn_caller_organization_id()));

-- These four have no fn_mfin_org_of_* helper; their own SELECT policy already joins inline to the parent, so the restrictive
-- policy repeats the identical join rather than inventing a fifth helper for four tables.
drop policy if exists mfin_active_organization_only on mfin.ar_credit_note_line;
create policy mfin_active_organization_only on mfin.ar_credit_note_line as restrictive for all to authenticated
  using (exists (select 1 from mfin.ar_credit_note h where h.id = ar_credit_note_id and h.organization_id = (select admin.fn_caller_organization_id())))
  with check (exists (select 1 from mfin.ar_credit_note h where h.id = ar_credit_note_id and h.organization_id = (select admin.fn_caller_organization_id())));

drop policy if exists mfin_active_organization_only on mfin.ap_credit_note_line;
create policy mfin_active_organization_only on mfin.ap_credit_note_line as restrictive for all to authenticated
  using (exists (select 1 from mfin.ap_credit_note h where h.id = ap_credit_note_id and h.organization_id = (select admin.fn_caller_organization_id())))
  with check (exists (select 1 from mfin.ap_credit_note h where h.id = ap_credit_note_id and h.organization_id = (select admin.fn_caller_organization_id())));

drop policy if exists mfin_active_organization_only on mfin.import_row;
create policy mfin_active_organization_only on mfin.import_row as restrictive for all to authenticated
  using (exists (select 1 from mfin.import_job j where j.id = import_job_id and j.organization_id = (select admin.fn_caller_organization_id())))
  with check (exists (select 1 from mfin.import_job j where j.id = import_job_id and j.organization_id = (select admin.fn_caller_organization_id())));

drop policy if exists mfin_active_organization_only on mfin.project_vendor;
create policy mfin_active_organization_only on mfin.project_vendor as restrictive for all to authenticated
  using (exists (select 1 from mfin.project pr where pr.id = project_id and pr.organization_id = (select admin.fn_caller_organization_id())))
  with check (exists (select 1 from mfin.project pr where pr.id = project_id and pr.organization_id = (select admin.fn_caller_organization_id())));

-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- PART C: the two MFin-governed admin tables, named explicitly — not a schema-wide admin sweep (see header)
-- ═══════════════════════════════════════════════════════════════════════════════════════════
drop policy if exists mfin_active_organization_only on admin.organization_location;
create policy mfin_active_organization_only on admin.organization_location as restrictive for all to authenticated
  using (organization_id is null or organization_id = (select admin.fn_caller_organization_id()))
  with check (organization_id is null or organization_id = (select admin.fn_caller_organization_id()));

drop policy if exists mfin_active_organization_only on admin.code_value;
create policy mfin_active_organization_only on admin.code_value as restrictive for all to authenticated
  using (organization_id is null or organization_id = (select admin.fn_caller_organization_id()))
  with check (organization_id is null or organization_id = (select admin.fn_caller_organization_id()));

-- ═══════════════════════════════════════════════════════════════════════════════════════════
-- PART D: POST-CONDITIONS
-- ═══════════════════════════════════════════════════════════════════════════════════════════
do $$
declare v_missing text;
begin
  select string_agg(expected.rel, ', ') into v_missing
  from (values
    ('mfin.account'), ('mfin.service_item'), ('mfin.fiscal_year'), ('mfin.accounting_period'), ('mfin.tax_rate'),
    ('mfin.ar_invoice_line'), ('mfin.ap_invoice_line'), ('mfin.payment_allocation'), ('mfin.receipt_allocation'),
    ('mfin.ar_credit_note_line'), ('mfin.ap_credit_note_line'), ('mfin.import_row'), ('mfin.project_vendor'),
    ('admin.organization_location'), ('admin.code_value')
  ) as expected(rel)
  where not exists (
    select 1 from pg_policies p
    where p.schemaname || '.' || p.tablename = expected.rel
      and p.policyname = 'mfin_active_organization_only' and p.permissive = 'RESTRICTIVE');
  if v_missing is not null then
    raise exception 'Post-condition failed: no mfin_active_organization_only policy on %.', v_missing;
  end if;

  if not exists (
    select 1 from pg_policies p join pg_class c on c.relname = p.tablename
    join pg_namespace n on n.oid = c.relnamespace and n.nspname = p.schemaname
    where n.nspname = 'mfin' and p.policyname = 'mfin_active_organization_only' and p.permissive = 'RESTRICTIVE') then
    raise exception 'Post-condition failed: Part A''s discovery loop produced no policy.';
  end if;
end $$;

commit;
