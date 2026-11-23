-- Druthion One / MFin v2 Sprint 7.5, migration A of four — mfin.ar_invoice.posting_hold.
-- Forward-only. Rollback: supabase/rollbacks/20261109101000_mfin_ar_invoice_posting_hold_rollback.sql
--
-- ⚠️ NOT APPLIED ANYWHERE. Written in the repository only. APPLY ORDER IS A, C, D, B (docs/mfin-v2/MERGE-CHECKLIST.md): B is last because it
--    is the switch that makes invoices held; A, C and D are inert until then.
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
--
-- WHAT. One boolean column on mfin.ar_invoice: posting_hold, not null, default false. Every existing row reads false and every
-- existing writer (builder today, recurring generation, imports) keeps inserting rows with the default, so NOTHING changes for
-- them. A true value means: "saved as a draft; do not post this invoice when it is saved; it stays editable until its first
-- payment is recorded, which posts it". Only fn_mfin_create_ar_invoice_held (migration B) sets it; only
-- fn_mfin_post_held_invoice (migration C, called by the first payment's allocation trigger in D, or by fn_mfin_post_ar_invoice) clears it.
--
-- WHY A COLUMN. The posting trigger (20260930231000, deferred) fires at COMMIT and re-reads the row by id. A column is the one
-- thing the trigger function can read at that moment (migration B), and the one thing the allocation guards can read (D).

begin;

alter table mfin.ar_invoice add column if not exists posting_hold boolean not null default false;
comment on column mfin.ar_invoice.posting_hold is
  'true = saved as a draft and NOT posted when saved (editable until posted). Default false = posted automatically, as before. Set only by fn_mfin_create_ar_invoice_held, cleared only by fn_mfin_post_held_invoice (the first payment, or fn_mfin_post_ar_invoice).';

notify pgrst, 'reload schema';

commit;
