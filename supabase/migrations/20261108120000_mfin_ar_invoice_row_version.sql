-- Druthion One / MFin v2 Sprint 2, step 3 — OPTIMISTIC VERSIONING on a customer invoice: row_version + expectedVersion.
-- Forward-only. Rollback: supabase/rollbacks/20261108120000_mfin_ar_invoice_row_version_rollback.sql
--
-- ⚠️ NOT APPLIED ANYWHERE. Written in the repository only; no database was available to run it (G1).
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
--
-- WHAT STEP 0 FOUND (docs/mfin-v2/SPRINT2-MAP.md)
--   · client_request_id on create ALREADY EXISTS (requestId -> mfin.document_request, 20260930239000): nothing is added.
--   · row_version and expected_version on UPDATE do NOT exist: added here.
--
-- WHAT.
--   1. mfin.ar_invoice.row_version (integer, not null, default 1). Existing rows read 1. Every update through
--      fn_mfin_update_ar_invoice adds 1.
--   2. fn_mfin_update_ar_invoice accepts an OPTIONAL patch key expectedVersion. When present and not equal to the stored
--      row_version, the update is refused with errcode 40001 and the message "VERSION_CONFLICT: ..." (nothing is written).
--
-- WHY OPTIONAL. The patch keys today are dueDate and paymentTermId only, no screen calls it (G9), and the existing contract
-- tests (supabase/tests/invoice_write_contract_test.sql) call it without a version. It becomes REQUIRED when the Sprint 5
-- revision flow exists; making it required now would break those callers for no protection.
--
-- WHAT IS NOT CHANGED: who may update (MFIN_MI_INVOICE UPDATE), that a posted invoice cannot be edited, the tenant check on
-- the payment term. The body below is the 20260914100000 body with the version lines added AND ONE DECLARATION CORRECTED:
-- v_posted is now uuid. mfin.ar_invoice.posted_journal_entry_id is a uuid (fn_mfin_post_document stores a uuid there), and the
-- 20260914100000 body declared v_posted bigint, so for a POSTED invoice the SELECT INTO failed with 'invalid input syntax for type
-- bigint' instead of saying "This invoice has been posted and can no longer be edited." (found in Sprint 7.5 by running the body on a
-- toy schema; the live function has the same declaration). A SECOND CORRECTION: the session test is admin.fn_session_account_usable()
-- (what the UUID-native functions of 20261007210000 and the peek function of 20261108100000 use); the 20260914100000 body called
-- mfin.fn_mfin_is_active_app_user(), which 20261007220000 DROPS, so on a UUID-native database the old body fails on every call with
-- 'function mfin.fn_mfin_is_active_app_user() does not exist'. The rollback restores the old body with both corrections kept (GAPS G50).

begin;

alter table mfin.ar_invoice add column if not exists row_version integer not null default 1;
comment on column mfin.ar_invoice.row_version is 'Optimistic-concurrency counter: starts at 1, +1 on every fn_mfin_update_ar_invoice. Compared with the optional expectedVersion patch key.';

create or replace function mfin.fn_mfin_update_ar_invoice(
  p_invoice_id uuid, p_patch jsonb
)
returns uuid
language plpgsql
volatile
security definer
set search_path = mfin, pg_temp
as $$
declare v_org bigint; v_posted uuid; v_term uuid; v_due date; v_version integer; v_expected integer;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_patch,
    array['dueDate','paymentTermId','expectedVersion'], 'The invoice patch');

  if auth.uid() is null then raise exception 'Not authenticated.'; end if;
  if not admin.fn_session_account_usable() then
    raise exception 'No active app user for the current session.';
  end if;

  -- ⚠️ The organization is re-resolved FROM THE INVOICE, never from the caller
  --    and never from the payload.
  select organization_id, posted_journal_entry_id, row_version into v_org, v_posted, v_version
  from mfin.ar_invoice where id = p_invoice_id;
  if v_org is null then
    raise exception 'That customer invoice does not exist.' using errcode = 'no_data_found';
  end if;

  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MI_INVOICE'], 'UPDATE') then
    raise exception 'You do not have permission to change customer invoices in this organization.'
      using errcode = 'insufficient_privilege';
  end if;

  if v_posted is not null then
    raise exception 'This invoice has been posted and can no longer be edited.'
      using errcode = 'object_not_in_prerequisite_state';
  end if;

  -- Lock the row for the rest of the transaction, THEN compare: two editors cannot both pass the check.
  perform 1 from mfin.ar_invoice where id = p_invoice_id for update;
  select row_version into v_version from mfin.ar_invoice where id = p_invoice_id;
  if p_patch ? 'expectedVersion' then
    v_expected := nullif(p_patch->>'expectedVersion', '')::integer;
    if v_expected is distinct from v_version then
      raise exception 'VERSION_CONFLICT: this invoice was changed by someone else (you had version %, it is now %). Reload it and try again.',
        coalesce(v_expected::text, 'none'), v_version
        using errcode = '40001';
    end if;
  end if;

  if p_patch ? 'paymentTermId' then
    v_term := nullif(p_patch->>'paymentTermId','')::uuid;
    perform mfin.fn_mfin_assert_tenant_fk(v_org, 'payment term', v_term);
  end if;
  if p_patch ? 'dueDate' then
    v_due := nullif(p_patch->>'dueDate','')::date;
    if v_due is null then raise exception 'A due date cannot be cleared.'; end if;
  end if;

  update mfin.ar_invoice
     set due_date        = coalesce(v_due, due_date),
         payment_term_id = coalesce(v_term, payment_term_id),
         row_version     = row_version + 1,
         updated_at      = now(),
         updated_by      = auth.uid()
   where id = p_invoice_id;

  return p_invoice_id;
end $$;

-- Grants of an EXISTING function are NOT touched: CREATE OR REPLACE keeps its ACL. But if the function did not exist (a database that never had
-- 20260914100000: the owner's preflight P30 can read NULL), CREATE OR REPLACE has just CREATED it, with the default ACL, which is EXECUTE for PUBLIC
-- (anon included). Only in that case (no ACL stored at all) it is given the ACL the repository gives it everywhere else (GAPS G62).
do $acl$
begin
  if exists (select 1 from pg_proc where oid = to_regprocedure('mfin.fn_mfin_update_ar_invoice(uuid,jsonb)') and proacl is null) then
    revoke all on function mfin.fn_mfin_update_ar_invoice(uuid, jsonb) from public, anon;
    grant execute on function mfin.fn_mfin_update_ar_invoice(uuid, jsonb) to authenticated;
  end if;
end $acl$;

notify pgrst, 'reload schema';

commit;
