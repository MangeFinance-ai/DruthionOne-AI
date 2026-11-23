-- Druthion One / MFin v2 Sprint 7.5, migration B — the SWITCH: the posting trigger skips HELD invoices; a new create function holds.
-- Forward-only. Rollback: supabase/rollbacks/20261109111000_mfin_ar_invoice_held_create_rollback.sql
--
-- ⚠️ NOT APPLIED ANYWHERE. Written in the repository only. APPLY ORDER IS A, C, D, B: B IS LAST. Until B is applied nothing can be
--    held (only fn_mfin_create_ar_invoice_held sets the hold), so A, C and D are inert on their own; B is the migration that turns
--    the feature on. It REFUSES to run before C (the posting routine) and D (the allocation trigger that posts a held invoice
--    at its first payment): a held invoice without D would accept a payment without ever reaching the ledger.
--
-- OWNER RULE (final): an invoice created in the builder stays editable until its FIRST PAYMENT is recorded; recording the payment
-- posts it to the ledger and locks it (migration D). After that the only corrections are a credit note or a void.
--
-- OWNER AUTHORIZATION (Sprint 7.5): this migration replaces ONE existing function, mfin.fn_mfin_post_on_commit(), and nothing else
-- that exists. The new body is the 20260930231000 body with one early exit added.
--
-- (a) fn_mfin_post_on_commit. It is the function behind all four deferred constraint triggers (AR invoice, AP bill, receipt,
--     payment), told apart by tg_argv[0]. The early exit applies ONLY to 'AR_INVOICE' and ONLY when the invoice's CURRENT row has
--     posting_hold = true. It reads the TABLE, not NEW: NEW is the row as inserted, and the hold is set by an UPDATE later in the
--     same transaction (fn_mfin_create_ar_invoice_held), so NEW.posting_hold would always read false. At COMMIT the deferred
--     trigger runs after that update, so the table read sees the hold. A row whose hold is false (every existing caller) posts
--     exactly as before. The precondition block refuses to run if the live function body is not the one this migration was
--     written against (md5 of the stored body), so a hand-edited live function is never silently overwritten. THE MD5 IS TAKEN
--     AFTER REMOVING CARRIAGE RETURNS: production stores the functions of the 2026-09-30 MFIN batch (20260930231000 included) with
--     CRLF line endings while this repository keeps LF (docs/mfin-v2/SPRINT75-MAP.md, finding 16; supabase/ats-adoption/
--     live-snapshots/C16_DRIFT.md), so the LF md5 a417056f687655ae49e26d590be638ac and the CRLF md5 abe939cc93a668c3afe514cc8aca4baf
--     are the same body. Both are accepted; anything else is refused with the md5 it found.
--
-- (b) fn_mfin_create_ar_invoice_held(p_header, p_lines). The same arguments as fn_mfin_create_ar_invoice. It calls it (so
--     authority, validation, numbering and requestId idempotency are the existing ones), then sets posting_hold = true on the
--     created invoice in the same transaction, ONLY while that invoice is a DRAFT with no journal entry: an idempotent replay of
--     an invoice that has since been posted returns its id and touches nothing. Granted to authenticated only.
--     ONE CHECK IS KEPT THAT TODAY'S SAVE MAKES: a period that is not OPEN refuses the save. Today the posting at commit inserts the
--     invoice's journal entry and the journal period guard (20261013190000) refuses one in a closed, soft-closed, locked or not yet
--     open period, so such an invoice cannot be saved at all. A held invoice skips that posting, so without this check the save would
--     succeed and the refusal would come at the first payment, when the customer's money has arrived. The question is asked at save
--     with fn_mfin_open_period_for (migration C: the period of the invoice's book that contains its date must have status_code OPEN; it refuses in plain words)
--     AND on the period the invoice itself names (accounting_period_id), which is the first thing the journal guard tests: both must be
--     OPEN. It is asked ONLY for the invoice this call just held: a replay of the same requestId finds the hold already set and returns
--     the invoice.
--
-- WHAT IS NOT CHANGED: fn_mfin_create_ar_invoice, fn_mfin_post_document, the repair functions (the repair would post a held
-- invoice if someone ran it: GAPS G43), the void path, the triggers themselves (they keep calling fn_mfin_post_on_commit by name,
-- so no trigger is dropped or recreated).

begin;

do $pre$
declare v_src text;
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'ar_invoice' and column_name = 'posting_hold') then
    raise exception 'Migration A (mfin.ar_invoice.posting_hold) must be applied first.';
  end if;
  if to_regprocedure('mfin.fn_mfin_post_held_invoice(uuid)') is null then
    raise exception 'Migration C (mfin.fn_mfin_post_held_invoice) must be applied first: apply A, C, D, then B.';
  end if;
  if to_regprocedure('mfin.fn_mfin_post_held_before_allocation()') is null
     or not exists (select 1 from pg_trigger where tgname = 'trg_mfin_0_post_held_before_allocation' and tgrelid = 'mfin.receipt_allocation'::regclass and tgenabled = 'O') then
    raise exception 'Migration D (the allocation trigger that posts a held invoice at its first payment) must be applied first: apply A, C, D, then B. Held invoices without it would accept a payment without reaching the ledger.';
  end if;
  select p.prosrc into v_src from pg_proc p where p.oid = to_regprocedure('mfin.fn_mfin_post_on_commit()');
  if v_src is null then
    raise exception 'mfin.fn_mfin_post_on_commit() does not exist: 20260930231000_mfin_gl_posting.sql is not applied.';
  end if;
  -- Re-running this migration finds its own body: that is fine. Line endings do not count: a live body saved with CRLF is the same
  -- body (md5 abe939cc93a668c3afe514cc8aca4baf), so carriage returns are removed before the LF md5 is compared.
  if md5(replace(v_src, chr(13), '')) <> 'a417056f687655ae49e26d590be638ac' and v_src not like '%posting_hold%' then
    raise exception 'mfin.fn_mfin_post_on_commit() is not the 20260930231000 body (md5 % as stored, % without carriage returns; expected a417056f687655ae49e26d590be638ac or its CRLF form abe939cc93a668c3afe514cc8aca4baf). Refusing to replace an unknown body.',
      md5(v_src), md5(replace(v_src, chr(13), ''));
  end if;
  if to_regprocedure('mfin.fn_mfin_create_ar_invoice(jsonb,jsonb)') is null then
    raise exception 'mfin.fn_mfin_create_ar_invoice(jsonb,jsonb) does not exist.';
  end if;
  if to_regprocedure('mfin.fn_mfin_open_period_for(uuid,date)') is null then
    raise exception 'Migration C (mfin.fn_mfin_open_period_for, the open-period lookup) must be applied first: apply A, C, D, then B.';
  end if;
end $pre$;

create or replace function mfin.fn_mfin_post_on_commit()
returns trigger
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
begin
  -- ⚠️ NEW is the row as INSERTED. The RPC updates totals afterwards, so the
  --    engine re-reads the committed-to-be row by id instead of trusting NEW.
  -- HELD (Sprint 7.5): a customer invoice saved as a draft is not posted here. The hold is set by an UPDATE after the insert in
  -- the same transaction, so the CURRENT row is read, never NEW. Only AR invoices can be held; every other kind falls through.
  if tg_argv[0] = 'AR_INVOICE'
     and exists (select 1 from mfin.ar_invoice i where i.id = new.id and i.posting_hold) then
    return null;
  end if;
  perform mfin.fn_mfin_post_document(tg_argv[0], new.id);
  return null;
end $$;

create or replace function mfin.fn_mfin_create_ar_invoice_held(p_header jsonb, p_lines jsonb)
returns uuid
language plpgsql
volatile
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_id uuid; v_book uuid; v_date date; v_period uuid; v_name text; v_code text;
begin
  v_id := mfin.fn_mfin_create_ar_invoice(p_header, p_lines);
  -- Only a draft that nothing has posted, and only the FIRST time: a replay of the same requestId finds the hold already set (and an invoice
  -- posted since is not a draft), so it is returned untouched.
  update mfin.ar_invoice
     set posting_hold = true
   where id = v_id
     and organization_id = admin.fn_caller_organization_id()
     and status_code = 'DRAFT'
     and posted_journal_entry_id is null
     and posting_hold is not true
  returning accounting_book_id, invoice_date, accounting_period_id into v_book, v_date, v_period;
  if found then
    -- The open-period checks today's save makes (see the header). They roll the whole call back: no invoice, no number, no request claim is kept.
    -- (1) the period that contains the date: raises, in plain words, when none covers it or the one that does has a status_code other than OPEN
    --     (soft-closed, not open yet, closed, locked). A direct lookup (migration C), so it does not depend on the live resolver's name;
    perform mfin.fn_mfin_open_period_for(v_book, v_date);
    -- (2) the period the invoice NAMES (the journal guard tests this one first; the screens always send the date's own, a direct caller might not).
    select ap.period_name, ap.status_code into v_name, v_code from mfin.accounting_period ap where ap.id = v_period;
    if v_code is distinct from 'OPEN' then
      raise exception 'The accounting period % is %. Choose a date in an open period.', coalesce(v_name, '(unknown)'),
        case v_code when 'FUTURE_OPEN' then 'not open yet' when 'SOFT_CLOSED' then 'soft closed' else lower(replace(coalesce(v_code, 'not found'), '_', ' ')) end
        using errcode = 'invalid_parameter_value';
    end if;
  end if;
  return v_id;
end $$;

revoke all on function mfin.fn_mfin_create_ar_invoice_held(jsonb, jsonb) from public, anon;
grant execute on function mfin.fn_mfin_create_ar_invoice_held(jsonb, jsonb) to authenticated;
comment on function mfin.fn_mfin_create_ar_invoice_held(jsonb, jsonb) is
  'MFin v2 Sprint 7.5: fn_mfin_create_ar_invoice, then posting_hold = true (still a DRAFT, no journal), after the same open-period check today''s save makes. The first payment recorded against it posts it (migration D).';

notify pgrst, 'reload schema';

commit;
