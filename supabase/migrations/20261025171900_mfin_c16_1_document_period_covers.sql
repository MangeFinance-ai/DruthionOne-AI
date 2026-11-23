-- Druthion One / MFin C16-1 — an invoice or bill must sit in an accounting period that covers its posting date.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c16_1_01_document_period_covers_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c16_1_01_document_period_covers_VERIFY.sql
-- Rolled-back test: supabase/ats-adoption/mfin_c16_1_01_document_period_covers_TEST.sql
-- md5 query (read-only, before applying): supabase/ats-adoption/mfin_c16_md5_QUERY.sql
--
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. It changes no existing function.
-- ⚠️ Applies after C14b-7a (the posting date). Pinned: mfin.fn_mfin_guard_posting_date() f989761d19982f2ad60268737af90307 (LF).
--
-- ============================================================================
-- THE GAP (C16_DRIFT D2, found in the C14b-7d review)
-- ============================================================================
-- fn_mfin_create_ar_invoice_core / _ap_ take accountingPeriodId from the payload and check only that the period has a
-- fiscal year — not that it is the BOOK's calendar, nor that it covers the document's date. fn_mfin_post_document then
-- posts in that period. The screens and the importers pass the right period; a direct caller could put a 2026-03 invoice
-- into the 2026-07 period (or another book's period), and the GL would carry it there.
--
-- ============================================================================
-- THE RULE
-- ============================================================================
-- A BEFORE INSERT / UPDATE trigger on mfin.ar_invoice and mfin.ap_invoice refuses (23514) a row whose accounting period
--   · does not exist (23503);
--   · belongs to a fiscal calendar other than its accounting book's;
--   · does not contain its posting_date (C14b-7a: the invoice date, or the import's posting date).
-- WHY A TRIGGER, NOT THE TWO CREATE CORES: every path that creates a document is covered at once — the create cores, the
-- importers (C14b-7c), and the production-only recurring-proposal functions (C16_DRIFT A3–A6), whose bodies this
-- repository does not hold. No existing function is rewritten, so nothing here depends on an md5 but the posting-date
-- guard it runs after.
-- ORDER: BEFORE triggers fire in name order. trg_mfin_a?_invoice_posting_PERIOD sorts after trg_mfin_a?_invoice_posting_DATE,
--   so posting_date is already filled when this checks it (the preflight asserts both names).
-- UPDATE: only when accounting_period_id, posting_date, invoice_date or accounting_book_id actually change. Existing rows
--   are not touched; any that already break the rule are counted here and listed by VERIFY query 2 — they are refused
--   only if one of those columns is later changed without fixing the period.
--
-- Schema: mfin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_md5 text; v_bad int;
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'ar_invoice' and column_name = 'posting_date')
     or not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'ap_invoice' and column_name = 'posting_date') then
    raise exception 'C16-1 preflight: posting_date is missing — apply C14b-7a first. Nothing was changed.';
  end if;
  select md5(prosrc) into v_md5 from pg_proc where oid = to_regprocedure('mfin.fn_mfin_guard_posting_date()');
  if v_md5 is distinct from 'f989761d19982f2ad60268737af90307' then
    raise exception 'C16-1 preflight (drift): mfin.fn_mfin_guard_posting_date() md5 is %, expected f989761d19982f2ad60268737af90307. Nothing was changed.', coalesce(v_md5, 'missing');
  end if;
  if (select count(*) from pg_trigger where not tgisinternal
      and ((tgrelid = 'mfin.ar_invoice'::regclass and tgname = 'trg_mfin_ar_invoice_posting_date')
        or (tgrelid = 'mfin.ap_invoice'::regclass and tgname = 'trg_mfin_ap_invoice_posting_date'))) <> 2 then
    raise exception 'C16-1 preflight (drift): the two C14b-7a posting-date triggers are not both present. Nothing was changed.';
  end if;
  if exists (select 1 from pg_trigger where not tgisinternal and tgname in ('trg_mfin_ar_invoice_posting_period', 'trg_mfin_ap_invoice_posting_period'))
     or to_regprocedure('mfin.fn_mfin_guard_document_period()') is not null then
    raise exception 'C16-1 preflight: already applied. Nothing was changed.';
  end if;
  select count(*) into v_bad from (
    select i.id from mfin.ar_invoice i left join mfin.accounting_period ap on ap.id = i.accounting_period_id
    where ap.id is null or i.posting_date not between ap.start_date and ap.end_date
    union all
    select i.id from mfin.ap_invoice i left join mfin.accounting_period ap on ap.id = i.accounting_period_id
    where ap.id is null or i.posting_date not between ap.start_date and ap.end_date) x;
  perform set_config('c16_1.existing_outside', v_bad::text, true);
end $$;

-- ============================================================================
-- PART 2 — The guard.
-- ============================================================================
create or replace function mfin.fn_mfin_guard_document_period()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_start date; v_end date; v_name text; v_calendar uuid; v_book_calendar uuid; v_noun text;
begin
  if tg_op = 'UPDATE'
     and new.accounting_period_id is not distinct from old.accounting_period_id
     and new.posting_date is not distinct from old.posting_date
     and new.invoice_date is not distinct from old.invoice_date
     and new.accounting_book_id is not distinct from old.accounting_book_id then
    return new;
  end if;
  v_noun := case when tg_table_name = 'ap_invoice' then 'bill' else 'invoice' end;
  select ap.start_date, ap.end_date, ap.period_name, fy.fiscal_calendar_id into v_start, v_end, v_name, v_calendar
  from mfin.accounting_period ap join mfin.fiscal_year fy on fy.id = ap.fiscal_year_id
  where ap.id = new.accounting_period_id;
  if v_start is null then
    raise exception 'The accounting period for this % does not exist.', v_noun using errcode = '23503';
  end if;
  select ab.fiscal_calendar_id into v_book_calendar from mfin.accounting_book ab where ab.id = new.accounting_book_id;
  if v_book_calendar is distinct from v_calendar then
    raise exception 'The accounting period % belongs to another book''s calendar. Choose a period of this %''s accounting book.', v_name, v_noun
      using errcode = '23514';
  end if;
  if new.posting_date is null or new.posting_date not between v_start and v_end then
    raise exception 'The accounting period % (% to %) does not cover this %''s posting date %. Choose the period that contains it.',
      v_name, v_start, v_end, v_noun, coalesce(new.posting_date::text, '(none)') using errcode = '23514';
  end if;
  return new;
end;
$function$;
revoke all on function mfin.fn_mfin_guard_document_period() from public, anon, authenticated;
comment on function mfin.fn_mfin_guard_document_period() is
  'C16-1: an invoice or bill must sit in a period of its own book''s calendar that contains its posting_date. Runs after trg_mfin_a?_invoice_posting_date (name order).';

create trigger trg_mfin_ar_invoice_posting_period
  before insert or update of accounting_period_id, posting_date, invoice_date, accounting_book_id on mfin.ar_invoice
  for each row execute function mfin.fn_mfin_guard_document_period();
create trigger trg_mfin_ap_invoice_posting_period
  before insert or update of accounting_period_id, posting_date, invoice_date, accounting_book_id on mfin.ap_invoice
  for each row execute function mfin.fn_mfin_guard_document_period();

-- ============================================================================
-- PART 3 — Postcheck.
-- ============================================================================
do $$
begin
  if (select count(*) from pg_trigger where not tgisinternal and tgname in ('trg_mfin_ar_invoice_posting_period', 'trg_mfin_ap_invoice_posting_period')) <> 2 then
    raise exception 'C16-1 postcheck: expected the two period triggers.';
  end if;
  -- Name order: the posting-date trigger must fire first.
  if 'trg_mfin_ar_invoice_posting_date' >= 'trg_mfin_ar_invoice_posting_period' collate "C" then
    raise exception 'C16-1 postcheck: trigger order is wrong.';
  end if;
  if has_function_privilege('authenticated', 'mfin.fn_mfin_guard_document_period()', 'execute') then
    raise exception 'C16-1 postcheck: the trigger function must not be executable by authenticated.';
  end if;
  raise notice 'C16-1 applied. Documents already outside their period (left as they are; VERIFY query 2 lists them): %.',
    current_setting('c16_1.existing_outside');
end $$;

notify pgrst, 'reload schema';

commit;
