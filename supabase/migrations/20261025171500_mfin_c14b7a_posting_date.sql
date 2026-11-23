-- Druthion One / MFin C14b-7a — a posting (GL) date on customer invoices and vendor bills, separate from the document date.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c14b7a_01_posting_date_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c14b7a_01_posting_date_VERIFY.sql
-- Rolled-back test: supabase/ats-adoption/mfin_c14b7a_01_posting_date_TEST.sql
--
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
-- ⚠️ Changes three LIVE functions, each rebuilt from its live definition at a pinned md5 (production values, owner 2026-10-25):
--      mfin.fn_mfin_post_document(text,uuid)          2a8bad7f0568892e189a1ec7ad8a18f6 (CRLF)
--      mfin.fn_mfin_close_period(jsonb)               78bdc1cffb6566198b51066d4f8a9fe0 (LF)
--      mfin.fn_mfin_run_report(text,jsonb)            a85654a7b47046f8ce1c38910409a644 (CRLF)
--
-- ============================================================================
-- WHAT (owner design, option a)
-- ============================================================================
--   mfin.ar_invoice.posting_date, mfin.ap_invoice.posting_date (date, NOT NULL): the date the document posts to the GL.
--   Existing rows are backfilled with posting_date = invoice_date (what they posted on). invoice_date and due_date keep
--   their meaning — the document's own dates — so ageing uses the real due date.
--   A trigger fills posting_date on insert: the invoice date, or — only inside the import context (mfin.import_context,
--   set by the import paths) — the date the importer passes in mfin.import_posting_date (C14b-7c). That setting is
--   transaction-local and CONSUMED by the trigger (cleared as it is read): one row, never a later one. An unposted document
--   whose posting date followed its invoice date keeps following it; a POSTED document's posting date cannot change.
--   check (posting_date >= invoice_date): a document never posts before it is dated.
--   The three functions read posting_date where they used invoice_date AS A GL DATE:
--     fn_mfin_post_document  the journal date of an AR_INVOICE / AP_INVOICE journal (2 substitutions);
--     fn_mfin_close_period   "every document dated in the period must have posted" counts by posting date (2);
--     fn_mfin_run_report     AR / AP ageing includes a document once it has posted by the as-of date (2); the buckets
--                            still age on due_date.
--   Nothing else changes. No other function reads invoice_date as a GL date (VERIFY lists every function still naming it).
--
-- DECISIONS (flagged)
--   D1  The posting date reaches the row through a trigger, not a new key in fn_mfin_create_ar/ap_invoice_core's payload:
--       the two create cores (and their payload contracts) stay untouched; the import paths set a transaction-local
--       setting that the trigger reads only in import context, so no other caller can set a posting date.
--   D2  Existing opening items imported before this file carry invoice_date = their GL date (the old clamp); their true
--       dates survive only in the line text "(dated …)". They are NOT rewritten: posting_date = invoice_date for them.
--   D3  fn_mfin_post_pending_for_organization orders unposted documents by invoice_date; it is not changed (order only).
--
-- Schema: mfin. Transactional.

begin;

-- ============================================================================
-- PART 0 — The rewrite helper: a live definition, md5-pinned, exact-count substitutions, executed as CREATE OR REPLACE
-- (same signature, owner, SECURITY DEFINER, search_path and grants).
-- ============================================================================
create or replace function pg_temp.c14b7_rewrite(p_fn regprocedure, p_md5 text, p_subs jsonb, p_label text)
returns text
language plpgsql
as $$
declare v_def text; v_src text; s jsonb; v_n int;
begin
  select prosrc into v_src from pg_proc where oid = p_fn;
  if md5(v_src) <> p_md5 then
    raise exception '% (drift): % body md5 is %, expected %. Nothing was changed.', p_label, p_fn, md5(v_src), p_md5;
  end if;
  v_def := pg_get_functiondef(p_fn);
  for s in select * from jsonb_array_elements(p_subs) loop
    v_n := (length(v_def) - length(replace(v_def, s->>'old', ''))) / length(s->>'old');
    if v_n <> (s->>'count')::int then
      raise exception '% (drift): in %, "%" occurs % time(s), expected %. Nothing was changed.', p_label, p_fn, s->>'old', v_n, s->>'count';
    end if;
    v_def := replace(v_def, s->>'old', s->>'new');
  end loop;
  execute v_def;
  select md5(prosrc) into v_src from pg_proc where oid = p_fn;
  return v_src;
end $$;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_bad text;
begin
  if exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name in ('ar_invoice', 'ap_invoice') and column_name = 'posting_date') then
    raise exception 'C14b-7a preflight: posting_date already exists (already applied?). Nothing was changed.';
  end if;
  if to_regprocedure('mfin.fn_mfin_import_context()') is null then raise exception 'C14b-7a preflight: mfin.fn_mfin_import_context() not found. Nothing was changed.'; end if;
  -- The backfill is one UPDATE of the new column: refuse if any trigger would fire on it (an UPDATE trigger with no
  -- column list), so nothing else can run or refuse during it. (In the repository there is none.)
  select string_agg(t.tgrelid::regclass || '.' || t.tgname, ', ') into v_bad
  from pg_trigger t where t.tgrelid in ('mfin.ar_invoice'::regclass, 'mfin.ap_invoice'::regclass) and not t.tgisinternal
    and (t.tgtype & 16) <> 0 and t.tgattr = ''::int2vector;
  if v_bad is not null then raise exception 'C14b-7a preflight: trigger(s) fire on every UPDATE of the invoice tables: %. Review them first. Nothing was changed.', v_bad; end if;
  perform set_config('c14b7a.journal_baseline', (select count(*) from mfin.journal_entry)::text, true);
end $$;

-- ============================================================================
-- PART 2 — The column, the backfill, the rule.
-- ============================================================================
alter table mfin.ar_invoice add column posting_date date;
alter table mfin.ap_invoice add column posting_date date;
update mfin.ar_invoice set posting_date = invoice_date where posting_date is null;
update mfin.ap_invoice set posting_date = invoice_date where posting_date is null;
alter table mfin.ar_invoice alter column posting_date set not null,
  add constraint chk_mfin_ar_invoice_posting_date check (posting_date >= invoice_date);
alter table mfin.ap_invoice alter column posting_date set not null,
  add constraint chk_mfin_ap_invoice_posting_date check (posting_date >= invoice_date);
comment on column mfin.ar_invoice.posting_date is 'C14b-7a: the GL date of the invoice''s journal (period checks, ageing inclusion). invoice_date / due_date are the document''s own dates.';
comment on column mfin.ap_invoice.posting_date is 'C14b-7a: the GL date of the bill''s journal (period checks, ageing inclusion). invoice_date / due_date are the document''s own dates.';

create or replace function mfin.fn_mfin_guard_posting_date()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
declare v_import date;
begin
  if tg_op = 'INSERT' then
    if new.posting_date is null then
      -- Only the import paths (inside mfin.import_context) may post a document on a date other than its own (C14b-7c):
      -- an opening item dated before MFin's first period, or one in a migration run, posts on that date.
      if mfin.fn_mfin_import_context() then v_import := nullif(current_setting('mfin.import_posting_date', true), '')::date; end if;
      -- ⚠️ CONSUMED: cleared as it is read, so it applies to exactly one row and can never reach a later invoice or bill
      --    in the same transaction (the importers also clear it after each create, C14b-7c).
      perform set_config('mfin.import_posting_date', '', true);
      new.posting_date := coalesce(v_import, new.invoice_date);
    end if;
    return new;
  end if;
  if old.posted_journal_entry_id is not null and new.posting_date is distinct from old.posting_date then
    raise exception 'This document has posted on %; its posting date cannot change.', old.posting_date using errcode = '23514';
  end if;
  -- An unposted document whose posting date followed its invoice date keeps following it.
  if new.invoice_date is distinct from old.invoice_date and new.posting_date is not distinct from old.posting_date
     and old.posting_date = old.invoice_date and old.posted_journal_entry_id is null then
    new.posting_date := new.invoice_date;
  end if;
  return new;
end;
$function$;
revoke all on function mfin.fn_mfin_guard_posting_date() from public, anon, authenticated;
create trigger trg_mfin_ar_invoice_posting_date before insert or update of invoice_date, posting_date on mfin.ar_invoice
  for each row execute function mfin.fn_mfin_guard_posting_date();
create trigger trg_mfin_ap_invoice_posting_date before insert or update of invoice_date, posting_date on mfin.ap_invoice
  for each row execute function mfin.fn_mfin_guard_posting_date();

-- ============================================================================
-- PART 3 — The three functions read the posting date.
-- ============================================================================
do $$
declare v text;
begin
  v := pg_temp.c14b7_rewrite('mfin.fn_mfin_post_document(text,uuid)'::regprocedure, '2a8bad7f0568892e189a1ec7ad8a18f6', jsonb_build_array(
    jsonb_build_object('old', 'select i.organization_id, i.legal_entity_id, i.accounting_book_id, i.accounting_period_id, i.invoice_date,',
                       'new', 'select i.organization_id, i.legal_entity_id, i.accounting_book_id, i.accounting_period_id, i.posting_date,', 'count', 2)), 'C14b-7a');
  if v <> 'e63335424cdb2bbd5fe5dc7dc5cc0ae9' then raise exception 'C14b-7a: fn_mfin_post_document came out as %, not the expected body.', v; end if;
  v := pg_temp.c14b7_rewrite('mfin.fn_mfin_close_period(jsonb)'::regprocedure, '78bdc1cffb6566198b51066d4f8a9fe0', jsonb_build_array(
    jsonb_build_object('old', 'and i.invoice_date between p.start_date and p.end_date)',
                       'new', 'and i.posting_date between p.start_date and p.end_date)', 'count', 2)), 'C14b-7a');
  if v <> '8977a41a4b899f4245f2a5153a146cc5' then raise exception 'C14b-7a: fn_mfin_close_period came out as %, not the expected body.', v; end if;
  v := pg_temp.c14b7_rewrite('mfin.fn_mfin_run_report(text,jsonb)'::regprocedure, 'a85654a7b47046f8ce1c38910409a644', jsonb_build_array(
    jsonb_build_object('old', 'and i.outstanding_txn_amount > 0 and i.invoice_date <= v_as_of',
                       'new', 'and i.outstanding_txn_amount > 0 and i.posting_date <= v_as_of', 'count', 2)), 'C14b-7a');
  if v <> 'c06d4622b0335be9f7fabf8a2393c756' then raise exception 'C14b-7a: fn_mfin_run_report came out as %, not the expected body.', v; end if;
end $$;

-- ============================================================================
-- PART 4 — Closing assertions.
-- ============================================================================
do $$
begin
  if (select count(*) from mfin.journal_entry)::text <> current_setting('c14b7a.journal_baseline') then raise exception 'Journal tables changed during C14b-7a.'; end if;
  if exists (select 1 from mfin.ar_invoice where posting_date is distinct from invoice_date)
     or exists (select 1 from mfin.ap_invoice where posting_date is distinct from invoice_date) then
    raise exception 'The backfill left a posting date different from its invoice date.';
  end if;
  if (select count(*) from pg_trigger where not tgisinternal and tgname in ('trg_mfin_ar_invoice_posting_date', 'trg_mfin_ap_invoice_posting_date')) <> 2 then
    raise exception 'Expected the two posting-date triggers.';
  end if;
  raise notice 'C14b-7a applied: posting_date on % invoice(s) and % bill(s), = invoice_date; post_document, close_period and run_report read it.',
    (select count(*) from mfin.ar_invoice), (select count(*) from mfin.ap_invoice);
end $$;

drop function pg_temp.c14b7_rewrite(regprocedure, text, jsonb, text);
notify pgrst, 'reload schema';

commit;
