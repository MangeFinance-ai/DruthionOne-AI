-- Rollback for 20261108120000_mfin_ar_invoice_row_version.sql.
-- Restores fn_mfin_update_ar_invoice from 20260914100000 (without the version lines), then drops row_version. TWO CORRECTIONS ARE KEPT,
-- because the text as it stood in 20260914100000 cannot run on a UUID-native database: v_posted is uuid (posted_journal_entry_id is a
-- uuid; the old bigint declaration failed on every posted invoice) and the session test is admin.fn_session_account_usable() (the old
-- mfin.fn_mfin_is_active_app_user() is dropped by 20261007220000). Everything else is the 20260914100000 text. See GAPS G50.
begin;

create or replace function mfin.fn_mfin_update_ar_invoice(
  p_invoice_id uuid, p_patch jsonb
)
returns uuid
language plpgsql
volatile
security definer
set search_path = mfin, pg_temp
as $$
declare v_org bigint; v_posted uuid; v_term uuid; v_due date;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_patch,
    array['dueDate','paymentTermId'], 'The invoice patch');

  if auth.uid() is null then raise exception 'Not authenticated.'; end if;
  if not admin.fn_session_account_usable() then
    raise exception 'No active app user for the current session.';
  end if;

  -- ⚠️ The organization is re-resolved FROM THE INVOICE, never from the caller
  --    and never from the payload. Trusting a caller-supplied organization is
  --    precisely the shape of the fn_save_role_grants defect.
  select organization_id, posted_journal_entry_id into v_org, v_posted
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
         updated_at      = now(),
         updated_by      = auth.uid()
   where id = p_invoice_id;

  return p_invoice_id;
end $$;

-- Grants are NOT touched: CREATE OR REPLACE keeps the function's existing ACL.

alter table mfin.ar_invoice drop column if exists row_version;

notify pgrst, 'reload schema';
commit;
